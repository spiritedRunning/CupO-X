import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../utils/http_client.dart' as cupo_http;
import 'catvod_dart_fallback.dart';

/// Thrown when a CatVodNode / CatPawOpen Node.js server aggregate bundle
/// (`index.js` / `index.js.md5` requiring Node core modules like `fs`/`net`/`http`)
/// cannot be started because no host `node` runtime is available on this platform.
class CatPawNodeRuntimeUnavailableException implements Exception {
  const CatPawNodeRuntimeUnavailableException([
    this.message =
        '该源为 CatVodNode / CatPawOpen Node.js 聚合服务包（index.js），当前设备缺少原生 Node.js 运行时；请在桌面端直接导入，或在服务器/NAS 部署该服务后导入其 HTTP /config 地址。',
  ]);

  final String message;

  @override
  String toString() => message;
}

typedef CatPawBundleStoppedCallback = void Function(
  String cacheKey,
  int instanceId,
);

/// Manages persistent local CatVodNode / CatPawOpen `index.js` aggregate bundle
/// server processes (e.g. community `index.js.md5` + `index.js` + `index.config.js`
/// Fastify bundles), binding each bundle cleanly to an ephemeral loopback port
/// via injected `globalThis.catServerFactory` so multiple bundles never collide
/// on hardcoded ports (`8888` / `9988` / `9977`).
class CatPawBundleHost {
  CatPawBundleHost({
    cupo_http.HttpClient? httpClient,
    this.cacheRoot,
    this.startupTimeout = const Duration(seconds: 22),
    this.staleTempDirMaxAge = const Duration(hours: 2),
    this.nodeExecutableResolver,
  }) : _http = httpClient ?? cupo_http.HttpClient();

  /// Shared singleton used by default by [SubscriptionLoader] and
  /// [CatVodJsEngine] so importing a bundle and immediately browsing its sites
  /// reuses the exact same warm bundle server with zero double-booting.
  static final CatPawBundleHost shared = CatPawBundleHost();

  static const String kSiteApiFragmentPrefix = 'catpaw_api=';

  /// Dedicated prefix for ephemeral per-process runner working directories.
  /// Stale directory cleanup ONLY ever deletes directories with this prefix.
  static const String kTempDirPrefix = 'cupo_catpaw_';

  /// Active ephemeral temp directories across all [CatPawBundleHost] instances
  /// in the current Dart process, ensuring concurrent hosts never delete each
  /// other's live working directories.
  static final Set<String> _globalActiveTempDirs = <String>{};
  static int _tempDirSeq = 0;

  final cupo_http.HttpClient _http;
  final Directory? cacheRoot;
  final Duration startupTimeout;
  final Duration staleTempDirMaxAge;
  final Future<String?> Function()? nodeExecutableResolver;

  final Map<String, _RunningCatPawBundle> _running = {};
  final Map<String, _InflightCatPawBoot> _starting = {};
  final Map<String, int> _keyGeneration = {};
  final Map<String, List<void Function()>> _cancelHooks = {};
  final List<CatPawBundleStoppedCallback> _stoppedListeners = [];

  int _globalGeneration = 0;
  int _nextInstanceId = 0;
  bool _didStartupCleanup = false;

  // ---------------------------------------------------------------------------
  // Static URL & Format Detection Helpers
  // ---------------------------------------------------------------------------

  /// Returns `true` when [rawUrl] points to a `.js.md5` / `.mjs.md5` manifest
  /// (standard CatVodNode / CatPawOpen community distribution convention).
  static bool isJsMd5Url(String rawUrl) {
    final clean = rawUrl.trim().split('#').first.split('?').first.toLowerCase();
    return clean.endsWith('.js.md5') || clean.endsWith('.mjs.md5');
  }

  /// Strips the trailing `.md5` from a `*.js.md5` URL while preserving scheme,
  /// Basic Auth `userInfo`, host, port, and query parameters.
  static String stripMd5Suffix(String md5Url) {
    final trimmed = md5Url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null) {
      return trimmed.replaceFirst(RegExp(r'\.md5$', caseSensitive: false), '');
    }
    final newPath =
        uri.path.replaceFirst(RegExp(r'\.md5$', caseSensitive: false), '');
    return uri.replace(path: newPath).toString();
  }

  /// Derives the sibling `index.config.js` URL in the same directory as [jsUrl],
  /// preserving Basic Auth `userInfo` when present.
  static String siblingConfigJsUrl(String jsUrl) {
    final uri = Uri.tryParse(jsUrl.trim());
    if (uri == null) return '';
    final segs = List<String>.from(uri.pathSegments);
    if (segs.isEmpty) {
      segs.add('index.config.js');
    } else {
      segs[segs.length - 1] = 'index.config.js';
    }
    return uri
        .replace(pathSegments: segs, query: null, fragment: null)
        .toString();
  }

  /// Returns `true` when [rawUrl] uses a conventional aggregate bundle entry
  /// filename (`index.js`, `index.mjs`, `bundle.js`, `server.js`).
  static bool isLikelyBundleEntryFilename(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.pathSegments.isEmpty) return false;
    final last = uri.pathSegments.last.toLowerCase();
    return last == 'index.js' ||
        last == 'index.mjs' ||
        last == 'bundle.js' ||
        last == 'server.js';
  }

  /// Encodes a spider route inside a CatPawNode bundle into a portable
  /// `SiteConfig.apiUrl` (`<bundleJsUrl>#catpaw_api=<spiderPath>`).
  static String buildBundleSiteUrl(String bundleUrl, String spiderPath) {
    final base = bundleUrl.trim().split('#').first;
    final normalizedPath =
        spiderPath.startsWith('/') ? spiderPath.trim() : '/${spiderPath.trim()}';
    return '$base#$kSiteApiFragmentPrefix$normalizedPath';
  }

  /// Returns `true` when [apiUrl] addresses a spider hosted inside a CatPawNode
  /// aggregate bundle (`...#catpaw_api=/spider/...`).
  static bool isCatPawBundleSiteUrl(String apiUrl) =>
      apiUrl.contains('#$kSiteApiFragmentPrefix');

  /// Parses `<bundleJsUrl>#catpaw_api=<spiderPath>` into its components.
  static ({String bundleUrl, String spiderPath})? parseBundleSiteUrl(
    String apiUrl,
  ) {
    final marker = '#$kSiteApiFragmentPrefix';
    final idx = apiUrl.indexOf(marker);
    if (idx < 0) return null;
    final bundleUrl = apiUrl.substring(0, idx).trim();
    final spiderPath = apiUrl.substring(idx + marker.length).trim();
    if (bundleUrl.isEmpty || spiderPath.isEmpty) return null;
    return (
      bundleUrl: bundleUrl,
      spiderPath: spiderPath.startsWith('/') ? spiderPath : '/$spiderPath',
    );
  }

  /// Deterministic cache key for [bundleUrl] (credentials & fragment stripped).
  static String bundleCacheKey(String bundleUrl) => _bundleCacheKey(bundleUrl);

  /// Heuristic detecting whether [source] is a CatVodNode / CatPawOpen
  /// multi-site CJS server bundle (`module.exports = { start, stop }` / Fastify)
  /// rather than a single CatVodOpen spider script.
  static bool looksLikeCatPawNodeBundle(String source) {
    if (source.isEmpty) return false;
    if (source.contains('catServerFactory')) return true;
    final hasStartExport = source.contains('0&&(module.exports={start') ||
        source.contains('exports.start') ||
        source.contains("module['exports']") ||
        (source.contains('module.exports') &&
            (source.contains('start:') ||
                source.contains('start,') ||
                source.contains('function start')));
    if (!hasStartExport) return false;
    if (source.contains('/spider/') ||
        source.contains('/config') ||
        source.contains('fastify') ||
        source.contains('createServer') ||
        source.length > 200000) {
      return true;
    }
    return false;
  }

  // ---------------------------------------------------------------------------
  // Runtime Inspection & Listener APIs
  // ---------------------------------------------------------------------------

  /// Returns `true` when a usable local `node` executable can be located.
  Future<bool> hasNodeRuntime() async => (await _resolveNodeBin()) != null;

  /// Snapshot of cache keys currently running or starting on this host.
  Set<String> get activeBundleKeys => {
        ..._running.keys,
        ..._starting.keys,
      };

  /// Returns the unique [instanceId] of the currently alive process for
  /// [bundleUrl], or `null` when not running.
  int? getRunningInstanceId(String bundleUrl) {
    final running = _running[_bundleCacheKey(bundleUrl)];
    if (running == null || !running.isAlive) return null;
    return running.instanceId;
  }

  /// Ensures [bundleUrl] has a live Node process and returns its unique
  /// [instanceId].
  Future<int> ensureBundleInstanceId(String bundleUrl) async {
    final running = await _ensureBundleRunning(bundleUrl);
    return running.instanceId;
  }

  void addOnBundleStoppedListener(CatPawBundleStoppedCallback listener) {
    if (!_stoppedListeners.contains(listener)) {
      _stoppedListeners.add(listener);
    }
  }

  void removeOnBundleStoppedListener(CatPawBundleStoppedCallback listener) {
    _stoppedListeners.remove(listener);
  }

  void _notifyBundleStopped(String cacheKey, int instanceId) {
    for (final listener in List<CatPawBundleStoppedCallback>.from(_stoppedListeners)) {
      try {
        listener(cacheKey, instanceId);
      } catch (_) {}
    }
  }

  @visibleForTesting
  int? debugProcessPid(String bundleUrl) {
    final running = _running[_bundleCacheKey(bundleUrl)];
    if (running == null || !running.isAlive) return null;
    return running.process.pid;
  }

  @visibleForTesting
  int? debugInstanceId(String bundleUrl) => getRunningInstanceId(bundleUrl);

  @visibleForTesting
  String? debugTempDirPath(String bundleUrl) =>
      _running[_bundleCacheKey(bundleUrl)]?.tempDir.path;

  // ---------------------------------------------------------------------------
  // Bundle Lifecycle & Loopback HTTP RPC
  // ---------------------------------------------------------------------------

  /// Boots (or reuses) the CatPawNode bundle at [bundleUrl] and fetches its
  /// live `/config` JSON payload (containing `video.sites` and optional `lives`).
  Future<String> fetchConfigJson(
    String bundleUrl, {
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    final running = await _ensureBundleRunning(
      bundleUrl,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
      forceRefresh: forceRefresh,
    );
    if (!forceRefresh &&
        running.cachedConfigJson != null &&
        running.cachedConfigJson!.isNotEmpty) {
      return running.cachedConfigJson!;
    }
    final res = await _loopbackRequest(
      port: running.port,
      method: 'GET',
      path: '/config',
      timeout: const Duration(seconds: 15),
    );
    if (res.statusCode < 200 || res.statusCode >= 300 || res.body.isEmpty) {
      throw StateError(
        'CatPawNode /config failed (HTTP ${res.statusCode}): ${res.body.length > 160 ? res.body.substring(0, 160) : res.body}',
      );
    }
    running.cachedConfigJson = res.body;
    return res.body;
  }

  /// Invokes a CatPawNode spider endpoint (`POST <spiderPath>/<action>`) on the
  /// running loopback server for [bundleUrl].
  Future<dynamic> callSpider({
    required String bundleUrl,
    required String spiderPath,
    required String action,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    final running = await _ensureBundleRunning(bundleUrl);
    final cleanPrefix = spiderPath.endsWith('/')
        ? spiderPath.substring(0, spiderPath.length - 1)
        : spiderPath;
    final cleanAction = action.startsWith('/') ? action.substring(1) : action;
    final fullPath = '$cleanPrefix/$cleanAction';

    final ({int statusCode, String body}) res;
    try {
      res = await _loopbackRequest(
        port: running.port,
        method: 'POST',
        path: fullPath,
        jsonBody: body ?? const <String, dynamic>{},
        timeout: timeout,
      );
    } on SocketException {
      await _evictDeadBundleIfNeeded(bundleUrl, running);
      rethrow;
    } on HttpException {
      await _evictDeadBundleIfNeeded(bundleUrl, running);
      rethrow;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError(
        'CatPawNode $fullPath failed (HTTP ${res.statusCode}): ${res.body.length > 200 ? res.body.substring(0, 200) : res.body}',
      );
    }
    final trimmed = res.body.trim();
    if (trimmed.isEmpty) return const <String, dynamic>{};
    try {
      return jsonDecode(trimmed);
    } catch (_) {
      return trimmed;
    }
  }

  Future<void> _evictDeadBundleIfNeeded(
    String bundleUrl,
    _RunningCatPawBundle handle,
  ) async {
    final key = _bundleCacheKey(bundleUrl);
    if (_running[key] == handle && !handle.isAlive) {
      _running.remove(key);
      await handle.stop();
      _releaseAndDeleteTempDir(handle.tempDir);
      _notifyBundleStopped(key, handle.instanceId);
    }
  }

  /// Resolves relative `/proxy/...` or `js2p://_WEB_/...` playback URLs
  /// returned by a CatPawNode bundle to the active loopback server origin.
  String resolveLocalPlayUrl(String bundleUrl, String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final key = _bundleCacheKey(bundleUrl);
    final running = _running[key];
    if (running == null || !running.isAlive) return trimmed;
    final origin = 'http://127.0.0.1:${running.port}';
    if (trimmed.startsWith('js2p://_WEB_/')) {
      return '$origin/${trimmed.substring('js2p://_WEB_/'.length)}';
    }
    if (trimmed.startsWith('/')) {
      return '$origin$trimmed';
    }
    return trimmed;
  }

  /// Ensures the CatPawNode bundle at [bundleUrl] is cached locally and its
  /// persistent Node.js server process is listening on a loopback port.
  Future<_RunningCatPawBundle> _ensureBundleRunning(
    String bundleUrl, {
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    final key = _bundleCacheKey(bundleUrl);
    final cleanExpectedMd5 = (expectedMd5 ?? '').trim().toLowerCase();
    final incomingSha256 = prefetchedJsSource != null
        ? CatVodCrypto.sha256Hex(prefetchedJsSource)
        : '';

    final existing = _running[key];
    if (existing != null && existing.isAlive && !forceRefresh) {
      final md5Matches = cleanExpectedMd5.isEmpty ||
          existing.md5 == cleanExpectedMd5;
      final contentMatches = incomingSha256.isEmpty ||
          existing.contentSha256 == incomingSha256;
      if (md5Matches && contentMatches) {
        return existing;
      }
    }

    if (existing != null) {
      _running.remove(key);
      await existing.stop();
      await _releaseAndDeleteTempDir(existing.tempDir);
      _notifyBundleStopped(key, existing.instanceId);
    }

    final inflight = _starting[key];
    if (inflight != null) {
      final md5Matches = !forceRefresh &&
          (cleanExpectedMd5.isEmpty || inflight.expectedMd5 == cleanExpectedMd5);
      final contentMatches = !forceRefresh &&
          (incomingSha256.isEmpty || inflight.contentSha256 == incomingSha256);
      if (md5Matches && contentMatches) {
        return inflight.future;
      }
      // Cancel stale in-flight boot before starting with updated source/md5.
      await stopBundle(key);
    }

    final startGlobalGen = _globalGeneration;
    final startKeyGen = (_keyGeneration[key] ?? 0) + 1;
    _keyGeneration[key] = startKeyGen;

    bool isCancelled() =>
        _globalGeneration != startGlobalGen ||
        (_keyGeneration[key] ?? 0) != startKeyGen;

    final bootFuture = _bootBundle(
      bundleUrl,
      cacheKey: key,
      expectedMd5: cleanExpectedMd5,
      prefetchedJsSource: prefetchedJsSource,
      forceRefresh: forceRefresh,
      isCancelled: isCancelled,
    );
    final entry = _InflightCatPawBoot(
      future: bootFuture,
      expectedMd5: cleanExpectedMd5,
      contentSha256: incomingSha256,
    );
    _starting[key] = entry;
    try {
      final started = await bootFuture;
      if (isCancelled()) {
        await started.stop();
        await _releaseAndDeleteTempDir(started.tempDir);
        throw StateError('CatPawNode 启动已取消');
      }
      _running[key] = started;
      return started;
    } finally {
      if (identical(_starting[key], entry)) {
        _starting.remove(key);
      }
    }
  }

  /// Stops a running or in-flight starting bundle identified by either its
  /// [urlOrKey] (`bundleUrl` or cache key `bundle_...`) and cleans up its
  /// temporary working directory.
  Future<void> stopBundle(String urlOrKey) async {
    final key = (_running.containsKey(urlOrKey) ||
            _starting.containsKey(urlOrKey) ||
            _keyGeneration.containsKey(urlOrKey))
        ? urlOrKey
        : _bundleCacheKey(urlOrKey);

    _keyGeneration[key] = (_keyGeneration[key] ?? 0) + 1;
    final hooks = _cancelHooks.remove(key);
    if (hooks != null) {
      for (final fn in hooks) {
        try {
          fn();
        } catch (_) {}
      }
    }

    final inflight = _starting.remove(key);
    final running = _running.remove(key);
    if (running != null) {
      await running.stop();
      await _releaseAndDeleteTempDir(running.tempDir);
      _notifyBundleStopped(key, running.instanceId);
    }

    if (inflight != null) {
      try {
        final started = await inflight.future;
        await started.stop();
        await _releaseAndDeleteTempDir(started.tempDir);
        _notifyBundleStopped(key, started.instanceId);
      } catch (_) {
        // Expected when mid-boot cancellation aborts startup.
      }
    }
  }

  /// Backwards-compatible alias for [stopBundle].
  Future<void> disposeBundle(String bundleUrl) => stopBundle(bundleUrl);

  /// Stops every running AND in-flight starting bundle process managed by this
  /// host, deletes their ephemeral temp directories, and prunes any stale
  /// `cupo_catpaw_*` directories left by prior crashed runs.
  Future<void> disposeAll() async {
    _globalGeneration++;
    final allHooks = _cancelHooks.values.expand((e) => e).toList();
    _cancelHooks.clear();
    for (final fn in allHooks) {
      try {
        fn();
      } catch (_) {}
    }

    final runningEntries = _running.entries.toList();
    _running.clear();
    final inflightEntries = _starting.entries.toList();

    for (final entry in runningEntries) {
      entry.value.killNow();
    }
    for (final entry in runningEntries) {
      await entry.value.waitForExit();
      await _releaseAndDeleteTempDir(entry.value.tempDir);
      _notifyBundleStopped(entry.key, entry.value.instanceId);
    }

    for (final entry in inflightEntries) {
      try {
        final started = await entry.value.future;
        await started.stop();
        await _releaseAndDeleteTempDir(started.tempDir);
        _notifyBundleStopped(entry.key, started.instanceId);
      } catch (_) {
        // Expected when mid-boot cancellation aborts startup.
      }
    }

    await cleanupStaleTempDirs();
  }

  Future<void> dispose() => disposeAll();

  /// Safely deletes expired ephemeral directories matching [kTempDirPrefix]
  /// (`cupo_catpaw_*`) under [cacheRoot] (or `Directory.systemTemp`), strictly
  /// skipping unrelated directories and any currently active directories.
  Future<int> cleanupStaleTempDirs({Duration? maxAge}) async {
    final base = _tempBaseDir;
    if (!base.existsSync()) return 0;
    final effectiveMaxAge = maxAge ?? staleTempDirMaxAge;
    final cutoff = DateTime.now().subtract(effectiveMaxAge);
    var removedCount = 0;
    try {
      final entities = base.listSync(followLinks: false);
      for (final entity in entities) {
        if (entity is! Directory) continue;
        final name = _basename(entity.path);
        if (!name.startsWith(kTempDirPrefix)) continue;
        final norm = _normalizePath(entity.path);
        if (_globalActiveTempDirs.contains(norm)) continue;
        try {
          final stat = entity.statSync();
          if (effectiveMaxAge > Duration.zero && stat.modified.isAfter(cutoff)) {
            continue;
          }
          await entity.delete(recursive: true);
          removedCount++;
        } catch (_) {
          // Best-effort cleanup; ignore locked/in-use directories.
        }
      }
    } catch (_) {
      // Ignore permission errors listing system temp.
    }
    return removedCount;
  }

  // ---------------------------------------------------------------------------
  // Internal Download, Cache & Node Runner Implementation
  // ---------------------------------------------------------------------------

  Directory get _tempBaseDir => cacheRoot ?? Directory.systemTemp;

  static String _basename(String p) {
    final parts = p.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).toList();
    return parts.isEmpty ? '' : parts.last;
  }

  static String _normalizePath(String p) =>
      p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');

  Directory _allocateTempDir(String cacheKey) {
    final base = _tempBaseDir;
    if (!base.existsSync()) {
      base.createSync(recursive: true);
    }
    final dirName = '$kTempDirPrefix${cacheKey}_${pid}_${++_tempDirSeq}';
    final dir = Directory('${base.path}${Platform.pathSeparator}$dirName');
    _globalActiveTempDirs.add(_normalizePath(dir.path));
    return dir;
  }

  Future<void> _releaseAndDeleteTempDir(Directory dir) async {
    _globalActiveTempDirs.remove(_normalizePath(dir.path));
    try {
      if (dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {
      // Retry once briefly for Windows handle release latency.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      try {
        if (dir.existsSync()) {
          await dir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  static String _bundleCacheKey(String bundleUrl) {
    final clean = cupo_http.HttpClient.stripUserInfoForDisplay(
      bundleUrl.trim().split('#').first,
    );
    var hash = 0x811c9dc5;
    for (final b in utf8.encode(clean)) {
      hash ^= b;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'bundle_${hash.toRadixString(16).padLeft(8, '0')}_${clean.length}';
  }

  Future<Directory> _ensureCacheDir(String cacheKey) async {
    final base = Directory(
      '${_tempBaseDir.path}${Platform.pathSeparator}cupox_catpaw_cache',
    );
    final dir = Directory('${base.path}${Platform.pathSeparator}$cacheKey');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<({File jsFile, File? configFile, String md5, String contentSha256})>
      _prepareBundleFiles(
    String bundleUrl, {
    required String cacheKey,
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    final dir = await _ensureCacheDir(cacheKey);
    final jsFile = File('${dir.path}${Platform.pathSeparator}index.js');
    final cfgFile = File('${dir.path}${Platform.pathSeparator}index.config.js');
    final md5File = File('${dir.path}${Platform.pathSeparator}bundle.md5');
    final shaFile = File('${dir.path}${Platform.pathSeparator}bundle.sha256');

    final cleanExpectedMd5 = (expectedMd5 ?? '').trim().toLowerCase();
    final cachedMd5 =
        md5File.existsSync() ? md5File.readAsStringSync().trim().toLowerCase() : '';

    final canReuseCache = !forceRefresh &&
        prefetchedJsSource == null &&
        jsFile.existsSync() &&
        jsFile.lengthSync() > 0 &&
        (cleanExpectedMd5.isEmpty || cleanExpectedMd5 == cachedMd5);

    String contentSha256;
    if (!canReuseCache) {
      final jsText = prefetchedJsSource ??
          await _downloadLargeText(
            bundleUrl,
            timeout: const Duration(seconds: 60),
          );
      if (jsText.trim().isEmpty) {
        throw StateError('下载的聚合包 index.js 内容为空');
      }
      contentSha256 = CatVodCrypto.sha256Hex(jsText);
      await jsFile.writeAsString(jsText);
      await shaFile.writeAsString(contentSha256);

      // Best-effort fetch of sibling `index.config.js` (optional in some bundles).
      final cfgUrl = siblingConfigJsUrl(bundleUrl);
      if (cfgUrl.isNotEmpty) {
        try {
          final cfgText = await _http.getText(
            cfgUrl,
            receiveTimeout: const Duration(seconds: 10),
          );
          if (cfgText.trim().isNotEmpty &&
              !cfgText.trimLeft().toLowerCase().startsWith('<!doctype html') &&
              !cfgText.trimLeft().toLowerCase().startsWith('<html')) {
            await cfgFile.writeAsString(cfgText);
          }
        } catch (_) {
          // Optional sibling config; ignore 404/network errors cleanly.
        }
      }

      if (cleanExpectedMd5.isNotEmpty) {
        await md5File.writeAsString(cleanExpectedMd5);
      }
    } else {
      final cachedSha =
          shaFile.existsSync() ? shaFile.readAsStringSync().trim() : '';
      contentSha256 = cachedSha.isNotEmpty
          ? cachedSha
          : CatVodCrypto.sha256Hex(await jsFile.readAsString());
    }

    return (
      jsFile: jsFile,
      configFile:
          cfgFile.existsSync() && cfgFile.lengthSync() > 0 ? cfgFile : null,
      md5: cleanExpectedMd5.isNotEmpty ? cleanExpectedMd5 : cachedMd5,
      contentSha256: contentSha256,
    );
  }

  Future<String> _downloadLargeText(
    String url, {
    required Duration timeout,
  }) async {
    try {
      final text = await _http.getText(url, receiveTimeout: timeout);
      if (text.trim().isNotEmpty) return text;
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('401') || msg.contains('403')) rethrow;
      // Retry via DoH direct bypass for domestic hosts behind Clash TUN.
      return _http.getTextWithDohBypass(
        url,
        receiveTimeout: timeout,
        forceBypass: true,
      );
    }
    return '';
  }

  Future<String?> _resolveNodeBin() async {
    if (nodeExecutableResolver != null) {
      return nodeExecutableResolver!();
    }
    return findNodeExecutable();
  }

  Future<_RunningCatPawBundle> _bootBundle(
    String bundleUrl, {
    required String cacheKey,
    required bool Function() isCancelled,
    String? expectedMd5,
    String? prefetchedJsSource,
    bool forceRefresh = false,
  }) async {
    if (!_didStartupCleanup) {
      _didStartupCleanup = true;
      await cleanupStaleTempDirs();
    }

    if (isCancelled()) {
      throw StateError('CatPawNode 启动已取消');
    }

    final nodeBin = await _resolveNodeBin();
    if (nodeBin == null) {
      throw const CatPawNodeRuntimeUnavailableException();
    }

    final prepared = await _prepareBundleFiles(
      bundleUrl,
      cacheKey: cacheKey,
      expectedMd5: expectedMd5,
      prefetchedJsSource: prefetchedJsSource,
      forceRefresh: forceRefresh,
    );

    if (isCancelled()) {
      throw StateError('CatPawNode 启动已取消');
    }

    final tempDir = _allocateTempDir(cacheKey);
    final workDir = Directory('${tempDir.path}${Platform.pathSeparator}work');
    await workDir.create(recursive: true);

    final runnerFile = File(
      '${tempDir.path}${Platform.pathSeparator}cupo_catpaw_runner.js',
    );
    await runnerFile.writeAsString(_kCatPawNodeRunnerScript);

    if (isCancelled()) {
      await _releaseAndDeleteTempDir(tempDir);
      throw StateError('CatPawNode 启动已取消');
    }

    final proc = await Process.start(
      nodeBin,
      [
        runnerFile.path,
        prepared.jsFile.path,
        prepared.configFile?.path ?? '',
        workDir.path,
      ],
      workingDirectory: workDir.path,
      runInShell: false,
    );

    final readyCompleter = Completer<({int port, String? configJson})>();
    final stderrTail = <String>[];
    var alive = true;

    void cancelRunningProc() {
      alive = false;
      try {
        proc.stdin.close();
      } catch (_) {}
      try {
        proc.kill();
      } catch (_) {}
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(StateError('CatPawNode 启动已取消'));
      }
    }

    final hooks = _cancelHooks.putIfAbsent(keyOrFallback(cacheKey), () => []);
    hooks.add(cancelRunningProc);

    if (isCancelled()) {
      hooks.remove(cancelRunningProc);
      cancelRunningProc();
      try {
        await proc.exitCode.timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      await _releaseAndDeleteTempDir(tempDir);
      throw StateError('CatPawNode 启动已取消');
    }

    proc.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
      (line) {
        const prefix = '__CUPO_CATPAW_READY__';
        const errPrefix = '__CUPO_CATPAW_ERROR__';
        if (line.startsWith(prefix)) {
          try {
            final payload =
                jsonDecode(line.substring(prefix.length)) as Map<String, dynamic>;
            final port = (payload['port'] as num?)?.toInt() ?? 0;
            final cfg = payload['configJson'] as String?;
            if (port > 0 && !readyCompleter.isCompleted) {
              readyCompleter.complete((port: port, configJson: cfg));
            }
          } catch (e) {
            if (!readyCompleter.isCompleted) {
              readyCompleter.completeError(
                StateError('CatPawNode handshake decode error: $e'),
              );
            }
          }
        } else if (line.startsWith(errPrefix)) {
          final errMsg = line.substring(errPrefix.length).trim();
          if (!readyCompleter.isCompleted) {
            readyCompleter.completeError(
              StateError(
                'CatPawNode 启动失败: ${cupo_http.HttpClient.redactCredentialsInText(errMsg)}',
              ),
            );
          }
        }
      },
      onDone: () {
        alive = false;
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(
            StateError(
              'CatPawNode 进程提前退出: ${cupo_http.HttpClient.redactCredentialsInText(stderrTail.join(' | '))}',
            ),
          );
        }
      },
    );

    proc.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim().isEmpty) return;
      stderrTail.add(line.trim());
      if (stderrTail.length > 8) stderrTail.removeAt(0);
    });

    try {
      final ready = await readyCompleter.future.timeout(startupTimeout);
      hooks.remove(cancelRunningProc);
      if (isCancelled()) {
        cancelRunningProc();
        try {
          await proc.exitCode.timeout(const Duration(milliseconds: 500));
        } catch (_) {}
        await _releaseAndDeleteTempDir(tempDir);
        throw StateError('CatPawNode 启动已取消');
      }

      final instanceId = ++_nextInstanceId;
      final handle = _RunningCatPawBundle(
        instanceId: instanceId,
        bundleUrl: bundleUrl,
        port: ready.port,
        md5: prepared.md5,
        contentSha256: prepared.contentSha256,
        process: proc,
        tempDir: tempDir,
        isAliveGetter: () => alive,
        cachedConfigJson: ready.configJson,
      );
      unawaited(
        proc.exitCode.then((_) async {
          alive = false;
          if (_running[cacheKey] == handle) {
            _running.remove(cacheKey);
            await _releaseAndDeleteTempDir(tempDir);
            _notifyBundleStopped(cacheKey, instanceId);
          }
        }),
      );
      return handle;
    } catch (e) {
      hooks.remove(cancelRunningProc);
      debugPrint(
        '[CatPawBundleHost] boot failed for '
        '${cupo_http.HttpClient.maskUserInfoForDisplay(bundleUrl)}: '
        '${cupo_http.HttpClient.redactCredentialsInText('$e')}',
      );
      try {
        proc.stdin.close();
      } catch (_) {}
      try {
        proc.kill();
      } catch (_) {}
      try {
        await proc.exitCode.timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      await _releaseAndDeleteTempDir(tempDir);
      rethrow;
    }
  }

  static String keyOrFallback(String cacheKey) => cacheKey;

  static Future<({int statusCode, String body})> _loopbackRequest({
    required int port,
    required String method,
    required String path,
    Map<String, dynamic>? jsonBody,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 6);
    try {
      final uri = Uri(scheme: 'http', host: '127.0.0.1', port: port, path: path);
      final req = await client.openUrl(method, uri).timeout(timeout);
      if (jsonBody != null) {
        final bytes = utf8.encode(jsonEncode(jsonBody));
        req.headers.contentType = ContentType.json;
        req.headers.contentLength = bytes.length;
        req.add(bytes);
      }
      final resp = await req.close().timeout(timeout);
      final body = await const Utf8Decoder(allowMalformed: true)
          .bind(resp)
          .join()
          .timeout(timeout);
      return (statusCode: resp.statusCode, body: body);
    } finally {
      client.close(force: true);
    }
  }

  // ---------------------------------------------------------------------------
  // Cross-platform GUI App Node.js Executable Discovery
  // ---------------------------------------------------------------------------

  static String _envValue(Map<String, String> env, String key) {
    final direct = env[key];
    if (direct != null && direct.trim().isNotEmpty) return direct.trim();
    final target = key.toLowerCase();
    for (final entry in env.entries) {
      if (entry.key.toLowerCase() == target && entry.value.trim().isNotEmpty) {
        return entry.value.trim();
      }
    }
    return '';
  }

  static List<String> _defaultListSubdirNames(String dirPath) {
    try {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) return const [];
      return dir
          .listSync(followLinks: false)
          .whereType<Directory>()
          .map((d) => _basename(d.path))
          .where((name) => name.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static int _compareSemverDesc(String a, String b) {
    List<int> parse(String raw) {
      final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
      final parts = cleaned.split(RegExp(r'[.\-_+]'));
      return [
        for (var i = 0; i < 3; i++)
          i < parts.length ? (int.tryParse(parts[i]) ?? -1) : 0,
      ];
    }

    final pa = parse(a);
    final pb = parse(b);
    for (var i = 0; i < 3; i++) {
      if (pa[i] != pb[i]) return pb[i].compareTo(pa[i]);
    }
    return b.compareTo(a);
  }

  /// Builds the ordered list of `node` executable probe candidates for desktop
  /// GUI apps (where `PATH` is often stripped by Finder / Windows Explorer).
  @visibleForTesting
  static List<String> buildNodeExecutableCandidates({
    required bool isWindows,
    required bool isMacOS,
    required Map<String, String> environment,
    List<String> Function(String dirPath)? listSubdirNames,
  }) {
    final listDirs = listSubdirNames ?? _defaultListSubdirNames;
    final candidates = <String>[];
    final seen = <String>{};

    void add(String candidate) {
      final trimmed = candidate.trim();
      if (trimmed.isEmpty) return;
      final norm = isWindows ? trimmed.toLowerCase() : trimmed;
      if (seen.add(norm)) {
        candidates.add(trimmed);
      }
    }

    if (isWindows) {
      add('node');
      add('node.exe');

      String joinWin(String base, String tail) {
        final cleanBase = base.replaceAll(RegExp(r'[\\/]+$'), '');
        return '$cleanBase\\$tail';
      }

      final programFiles = _envValue(environment, 'ProgramFiles');
      final programFilesX86 = _envValue(environment, 'ProgramFiles(x86)');
      final localAppData = _envValue(environment, 'LOCALAPPDATA');
      final appData = _envValue(environment, 'APPDATA');
      final nvmSymlink = _envValue(environment, 'NVM_SYMLINK');
      final userProfile = _envValue(environment, 'USERPROFILE');

      if (programFiles.isNotEmpty) {
        add(joinWin(programFiles, r'nodejs\node.exe'));
      }
      if (programFilesX86.isNotEmpty) {
        add(joinWin(programFilesX86, r'nodejs\node.exe'));
      }
      if (localAppData.isNotEmpty) {
        add(joinWin(localAppData, r'Programs\nodejs\node.exe'));
      }
      if (nvmSymlink.isNotEmpty) {
        add(joinWin(nvmSymlink, 'node.exe'));
      }
      if (userProfile.isNotEmpty) {
        add(joinWin(userProfile, r'.volta\bin\node.exe'));
        add(joinWin(userProfile, r'scoop\shims\node.exe'));
      }
      if (appData.isNotEmpty) {
        final nvmDir = joinWin(appData, 'nvm');
        final versions = List<String>.from(listDirs(nvmDir))
          ..sort(_compareSemverDesc);
        for (final ver in versions) {
          add(joinWin(nvmDir, '$ver\\node.exe'));
        }
      }
      if (localAppData.isNotEmpty) {
        final fnmDir = joinWin(localAppData, 'fnm_multishells');
        final shells = List<String>.from(listDirs(fnmDir))
          ..sort((a, b) => b.compareTo(a));
        for (final shell in shells) {
          add(joinWin(fnmDir, '$shell\\node.exe'));
        }
      }
      return candidates;
    }

    // macOS / Linux
    add('node');
    add('/opt/homebrew/bin/node');
    add('/usr/local/bin/node');

    final home = _envValue(environment, 'HOME');
    if (home.isNotEmpty) {
      final cleanHome = home.replaceAll(RegExp(r'/+$'), '');
      add('$cleanHome/.volta/bin/node');
      add('$cleanHome/.asdf/shims/node');
      add('$cleanHome/.fnm/current/bin/node');

      final nvmDir = _envValue(environment, 'NVM_DIR');
      final nvmBase = nvmDir.isNotEmpty
          ? nvmDir.replaceAll(RegExp(r'/+$'), '')
          : '$cleanHome/.nvm';
      final nvmVersionsDir = '$nvmBase/versions/node';
      final versions = List<String>.from(listDirs(nvmVersionsDir))
        ..sort(_compareSemverDesc);
      for (final ver in versions) {
        add('$nvmVersionsDir/$ver/bin/node');
      }
    }

    if (!isMacOS) {
      add('/usr/bin/node');
    }
    return candidates;
  }

  /// Resolves the best available `node` executable across `PATH` and common
  /// macOS / Linux / Windows GUI-app install locations (Homebrew, Volta, asdf,
  /// fnm, nvm, Scoop, Program Files).
  static Future<String?> findNodeExecutable({
    bool? isWindows,
    bool? isMacOS,
    Map<String, String>? environment,
    List<String> Function(String dirPath)? listSubdirNames,
    bool Function(String path)? fileExists,
  }) async {
    if (Platform.isIOS || Platform.isAndroid) {
      if (isWindows == null && isMacOS == null && fileExists == null) {
        return null;
      }
    }
    final win = isWindows ?? Platform.isWindows;
    final mac = isMacOS ?? Platform.isMacOS;
    final exists = fileExists ?? ((p) => File(p).existsSync());
    final candidates = buildNodeExecutableCandidates(
      isWindows: win,
      isMacOS: mac,
      environment: environment ?? Platform.environment,
      listSubdirNames: listSubdirNames,
    );

    for (final bin in candidates) {
      try {
        if (bin.contains('/') || bin.contains('\\')) {
          if (exists(bin)) return bin;
          continue;
        }
        if (fileExists != null) {
          // Pure mock probe in unit tests: skip spawning shell `which`/`where`.
          continue;
        }
        final res = await Process.run(
          win ? 'where' : 'which',
          [bin],
        );
        if (res.exitCode == 0) {
          final found =
              res.stdout.toString().split(RegExp(r'\r?\n')).first.trim();
          if (found.isNotEmpty) return found;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Persistent Node.js host script for CatVodNode / CatPawOpen `index.js`
  /// Fastify bundles. Injects `globalThis.catServerFactory` bound to `127.0.0.1:0`
  /// (zero port collisions), probes `/config` until ready, and exits cleanly on
  /// parent stdin EOF / close / error.
  static const String _kCatPawNodeRunnerScript = r'''
'use strict';
const fs = require('fs');
const http = require('http');

const jsPath = process.argv[2];
const cfgPath = process.argv[3] || '';
const workDir = process.argv[4] || process.cwd();

const capturedServers = [];

function bindEphemeralServer(srv) {
  if (!srv || srv.__cupoWrapped) return srv;
  srv.__cupoWrapped = true;
  const origListen = srv.listen.bind(srv);
  srv.listen = function (...args) {
    const cb = [...args].reverse().find((a) => typeof a === 'function');
    return origListen({ port: 0, host: '127.0.0.1' }, cb);
  };
  capturedServers.push(srv);
  return srv;
}

// Intercept only classic CatPaw hardcoded ports (8888/9988/9977) on direct
// http.Server.listen calls (for mini-engines that bypass catServerFactory),
// leaving auxiliary ports (e.g. danmu_api 9321) untouched.
const CATPAW_DEFAULT_PORTS = new Set([8888, 9988, 9977]);
const origProtoListen = http.Server.prototype.listen;
http.Server.prototype.listen = function (...args) {
  if (!this.__cupoWrapped) {
    let requestedPort = null;
    if (typeof args[0] === 'number') requestedPort = args[0];
    else if (args[0] && typeof args[0] === 'object' && typeof args[0].port === 'number') {
      requestedPort = args[0].port;
    }
    if (requestedPort !== null && CATPAW_DEFAULT_PORTS.has(requestedPort)) {
      const cb = [...args].reverse().find((a) => typeof a === 'function');
      if (!capturedServers.includes(this)) capturedServers.push(this);
      return origProtoListen.call(this, { port: 0, host: '127.0.0.1' }, cb);
    }
  }
  return origProtoListen.apply(this, args);
};

globalThis.catDartServerPort = () => 0;
globalThis.messageToDart = async () => null;
globalThis.catServerFactory = (handler) => bindEphemeralServer(http.createServer(handler));

function probeConfig(port) {
  return new Promise((resolve) => {
    const req = http.request(
      { hostname: '127.0.0.1', port, path: '/config', method: 'GET', timeout: 3000 },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const body = Buffer.concat(chunks).toString('utf8');
          resolve({ status: res.statusCode || 0, body });
        });
      }
    );
    req.on('error', () => resolve({ status: 0, body: '' }));
    req.on('timeout', () => { req.destroy(); resolve({ status: 0, body: '' }); });
    req.end();
  });
}

async function waitForReady(timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    for (const srv of capturedServers) {
      let addr = null;
      try { addr = srv.address && srv.address(); } catch (_) {}
      if (addr && typeof addr === 'object' && addr.port) {
        const r = await probeConfig(addr.port);
        if (r.status === 200 && r.body && (r.body.includes('"sites"') || r.body.includes('"video"'))) {
          return { port: addr.port, configJson: r.body };
        }
      }
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  return null;
}

let shuttingDown = false;
function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  for (const s of capturedServers) {
    try { s.close(); } catch (_) {}
  }
  process.exit(0);
}

process.stdin.resume();
process.stdin.on('end', shutdown);
process.stdin.on('close', shutdown);
process.stdin.on('error', shutdown);
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

async function main() {
  fs.mkdirSync(workDir, { recursive: true });
  process.chdir(workDir);

  let cfg = {};
  if (cfgPath && fs.existsSync(cfgPath)) {
    try {
      const loadedCfg = require(cfgPath);
      cfg = loadedCfg && loadedCfg.default ? loadedCfg.default : loadedCfg;
    } catch (_) {}
  }

  const mod = require(jsPath);
  const startFn = (mod && typeof mod.start === 'function')
    ? mod.start
    : (mod && mod.default && typeof mod.default.start === 'function' ? mod.default.start : null);

  if (!startFn) {
    process.stdout.write('__CUPO_CATPAW_ERROR__bundle does not export start()\n');
    process.exit(1);
    return;
  }

  const bootCfg = Object.assign({}, cfg || {}, { root: workDir, cacheRoot: workDir, port: 0 });
  Promise.resolve(startFn(bootCfg)).catch((err) => {
    const msg = err && err.message ? err.message : String(err);
    process.stderr.write('[CatPaw start warning] ' + msg + '\n');
  });

  const ready = await waitForReady(18000);
  if (!ready) {
    process.stdout.write('__CUPO_CATPAW_ERROR__timed out waiting for /config endpoint\n');
    process.exit(1);
    return;
  }

  process.stdout.write('__CUPO_CATPAW_READY__' + JSON.stringify(ready) + '\n');
}

main().catch((err) => {
  const msg = err && err.stack ? String(err.stack) : String(err);
  process.stdout.write('__CUPO_CATPAW_ERROR__' + msg.replace(/\r?\n/g, ' | ') + '\n');
  process.exit(1);
});
''';
}

class _InflightCatPawBoot {
  const _InflightCatPawBoot({
    required this.future,
    required this.expectedMd5,
    required this.contentSha256,
  });

  final Future<_RunningCatPawBundle> future;
  final String expectedMd5;
  final String contentSha256;
}

class _RunningCatPawBundle {
  _RunningCatPawBundle({
    required this.instanceId,
    required this.bundleUrl,
    required this.port,
    required this.md5,
    required this.contentSha256,
    required this.process,
    required this.tempDir,
    required this.isAliveGetter,
    this.cachedConfigJson,
  });

  final int instanceId;
  final String bundleUrl;
  final int port;
  final String md5;
  final String contentSha256;
  final Process process;
  final Directory tempDir;
  final bool Function() isAliveGetter;
  String? cachedConfigJson;

  bool get isAlive => isAliveGetter();

  void killNow() {
    try {
      process.stdin.close();
    } catch (_) {}
    try {
      process.kill();
    } catch (_) {}
  }

  Future<void> waitForExit() async {
    try {
      await process.exitCode.timeout(const Duration(milliseconds: 500));
    } catch (_) {}
  }

  Future<void> stop() async {
    killNow();
    await waitForExit();
  }
}
