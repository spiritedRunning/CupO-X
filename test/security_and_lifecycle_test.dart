import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/sources/catpaw_bundle_host.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo_http;
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('P0: DoH bypass redirect cross-origin Basic Auth / Cookie stripping', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('DohResolver.isSameOrigin & prepareRedirectRequest enforce RFC 6454 origin', () {
      expect(
        DohResolver.isSameOrigin(
          Uri.parse('https://Example.Invalid/a'),
          Uri.parse('https://example.invalid:443/b'),
        ),
        isTrue,
      );
      expect(
        DohResolver.isSameOrigin(
          Uri.parse('http://example.invalid:80/a'),
          Uri.parse('http://EXAMPLE.INVALID/b'),
        ),
        isTrue,
      );
      // Cross-host
      expect(
        DohResolver.isSameOrigin(
          Uri.parse('https://a.example.invalid/x'),
          Uri.parse('https://b.example.invalid/x'),
        ),
        isFalse,
      );
      // HTTPS -> HTTP downgrade on same host
      expect(
        DohResolver.isSameOrigin(
          Uri.parse('https://a.example.invalid/x'),
          Uri.parse('http://a.example.invalid/x'),
        ),
        isFalse,
      );
      // Different port on same host
      expect(
        DohResolver.isSameOrigin(
          Uri.parse('http://a.example.invalid:8080/x'),
          Uri.parse('http://a.example.invalid:9090/x'),
        ),
        isFalse,
      );

      // Cross-origin strips all case variants of Authorization / Proxy-Authorization / Cookie
      final cross = DohResolver.prepareRedirectRequest(
        currentUri: Uri.parse('https://origin.example.invalid/a'),
        nextUri: Uri.parse('https://other.example.invalid/b'),
        headers: const {
          'authorization': 'Basic YWxpY2U6czNjcjN0',
          'Proxy-Authorization': 'Basic cHJveHk6cGFzcw==',
          'CoOkIe': 'sid=secret',
          'X-Trace': 'keep-me',
        },
      );
      expect(cross.headers.keys.map((k) => k.toLowerCase()), isNot(contains('authorization')));
      expect(cross.headers.keys.map((k) => k.toLowerCase()), isNot(contains('proxy-authorization')));
      expect(cross.headers.keys.map((k) => k.toLowerCase()), isNot(contains('cookie')));
      expect(cross.headers['X-Trace'], 'keep-me');

      // HTTPS -> HTTP downgrade strips credentials even on identical host
      final downgrade = DohResolver.prepareRedirectRequest(
        currentUri: Uri.parse('https://same.example.invalid/a'),
        nextUri: Uri.parse('http://same.example.invalid/b'),
        headers: const {
          'Authorization': 'Basic YWxpY2U6czNjcjN0',
          'Cookie': 'token=123',
        },
      );
      expect(downgrade.headers, isEmpty);

      // Explicit target userInfo is honored on cross-origin redirect without leaking origin creds
      final targetAuthed = DohResolver.prepareRedirectRequest(
        currentUri: Uri.parse('https://origin.example.invalid/a'),
        nextUri: Uri.parse('https://bob:newpass@other.example.invalid/b'),
        headers: const {
          'Authorization': 'Basic YWxpY2U6czNjcjN0',
          'Cookie': 'sid=old',
        },
      );
      expect(targetAuthed.nextUri.toString(), 'https://other.example.invalid/b');
      expect(
        targetAuthed.headers['Authorization'],
        'Basic ${base64Encode(utf8.encode('bob:newpass'))}',
      );
      expect(targetAuthed.headers.keys.map((k) => k.toLowerCase()), isNot(contains('cookie')));
    });

    test('getTextWithDohBypass never forwards Authorization/Proxy-Authorization/Cookie across cross-origin 302', () async {
      final serverA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serverB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

      String? seenAuthOnA;
      String? seenAuthOnASameHop;
      String? seenAuthOnB;
      String? seenProxyAuthOnB;
      String? seenCookieOnB;
      String? seenTraceOnB;
      String? seenExplicitAuthOnB;

      serverA.listen((req) async {
        if (req.uri.path == '/cross') {
          seenAuthOnA = req.headers.value('authorization');
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${serverB.port}/dest',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/cross-with-creds') {
          req.response.statusCode = HttpStatus.temporaryRedirect;
          req.response.headers.set(
            HttpHeaders.locationHeader,
            'http://bob:targetPass@127.0.0.1:${serverB.port}/authed-dest',
          );
          await req.response.close();
          return;
        }
        if (req.uri.path == '/same-start') {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(HttpHeaders.locationHeader, '/same-end');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/same-end') {
          seenAuthOnASameHop = req.headers.value('authorization');
          req.response.write('same-origin-ok');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      serverB.listen((req) async {
        if (req.uri.path == '/dest') {
          seenAuthOnB = req.headers.value('authorization');
          seenProxyAuthOnB = req.headers.value('proxy-authorization');
          seenCookieOnB = req.headers.value('cookie');
          seenTraceOnB = req.headers.value('x-trace');
          req.response.write('cross-origin-ok');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/authed-dest') {
          seenExplicitAuthOnB = req.headers.value('authorization');
          req.response.write('target-authed-ok');
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final client = cupo_http.HttpClient(
        dohResolver: DohResolver(
          lookupHost: (_) async => [InternetAddress.loopbackIPv4],
        ),
      );

      try {
        // 1. Cross-origin (different port) 302 MUST strip Authorization/Proxy-Authorization/Cookie
        final body1 = await client.getTextWithDohBypass(
          'http://alice:s3cr3t@127.0.0.1:${serverA.port}/cross',
          headers: const {
            'Proxy-Authorization': 'Basic cHJveHk6c2VjcmV0',
            'Cookie': 'session=topsecret',
            'X-Trace': 'ok-1',
          },
        );
        expect(body1, 'cross-origin-ok');
        expect(
          seenAuthOnA,
          'Basic ${base64Encode(utf8.encode('alice:s3cr3t'))}',
        );
        expect(seenAuthOnB, isNull);
        expect(seenProxyAuthOnB, isNull);
        expect(seenCookieOnB, isNull);
        expect(seenTraceOnB, 'ok-1');

        // 2. Same-origin 302 preserves Authorization
        final body2 = await client.getTextWithDohBypass(
          'http://alice:s3cr3t@127.0.0.1:${serverA.port}/same-start',
        );
        expect(body2, 'same-origin-ok');
        expect(
          seenAuthOnASameHop,
          'Basic ${base64Encode(utf8.encode('alice:s3cr3t'))}',
        );

        // 3. Cross-origin 307 with explicit target userInfo sends target credentials only
        final body3 = await client.getTextWithDohBypass(
          'http://alice:s3cr3t@127.0.0.1:${serverA.port}/cross-with-creds',
        );
        expect(body3, 'target-authed-ok');
        expect(
          seenExplicitAuthOnB,
          'Basic ${base64Encode(utf8.encode('bob:targetPass'))}',
        );
      } finally {
        await serverA.close(force: true);
        await serverB.close(force: true);
      }
    });
  });

  group('P1-1 & P1-2: CatPawBundleHost lifecycle, refresh, crash re-init & zero leaks', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() async {
      await CatPawBundleHost.shared.disposeAll();
      HttpOverrides.global = prevOverrides;
    });

    String makeBundleScript({
      required String siteKey,
      required String siteName,
      bool requireInitBeforeHome = false,
      int startupDelayMs = 0,
    }) {
      return '''
'use strict';
module.exports = {
  async start() {
    if ($startupDelayMs > 0) {
      await new Promise((r) => setTimeout(r, $startupDelayMs));
    }
    let initCalls = 0;
    const srv = globalThis.catServerFactory((req, res) => {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => {
        let body = {};
        try {
          const raw = Buffer.concat(chunks).toString('utf8');
          if (raw) body = JSON.parse(raw);
        } catch (_) {}
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        if (req.method === 'GET' && req.url === '/config') {
          res.end(JSON.stringify({
            video: {
              sites: [
                { key: '$siteKey', name: '$siteName', type: 3, api: '/spider/$siteKey/3', searchable: 1 }
              ]
            }
          }));
          return;
        }
        if (req.url === '/spider/$siteKey/3/init') {
          initCalls++;
          res.end(JSON.stringify({ ok: true, initCalls }));
          return;
        }
        if ($requireInitBeforeHome && initCalls === 0) {
          res.statusCode = 500;
          res.end(JSON.stringify({ error: 'init not called on this process' }));
          return;
        }
        if (req.url === '/spider/$siteKey/3/home') {
          res.end(JSON.stringify({
            class: [{ type_id: '1', type_name: '推荐' }],
            list: [{ vod_id: 'v1', vod_name: '$siteName-init' + initCalls, vod_pic: '', vod_remarks: 'HD' }]
          }));
          return;
        }
        if (req.url === '/spider/$siteKey/3/detail') {
          res.end(JSON.stringify({
            list: [{ vod_id: body.id, vod_name: '$siteName-detail-init' + initCalls, vod_play_from: '直连', vod_play_url: '正片\$p1' }]
          }));
          return;
        }
        res.statusCode = 404;
        res.end('{}');
      });
    });
    await new Promise((resolve) => srv.listen(9988, '127.0.0.1', resolve));
    return srv;
  }
};
''';
    }

    test('P1-1: stopBundle cancels in-flight _starting boot & CatVodJsEngine.clearCache/dispose stops shared host bundles', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final slowScript = makeBundleScript(
        siteKey: 'slow_site',
        siteName: '慢启动站',
        startupDelayMs: 2500,
      );
      final fastScript = makeBundleScript(
        siteKey: 'fast_site',
        siteName: '快启动站',
      );
      server.listen((req) async {
        if (req.uri.path == '/slow/index.js') {
          req.response.write(slowScript);
        } else if (req.uri.path == '/fast/index.js') {
          req.response.write(fastScript);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final tempCache = await Directory.systemTemp.createTemp('cupox_p1_cancel_');
      final host = CatPawBundleHost(cacheRoot: tempCache);

      try {
        // 1. Cancel a mid-boot `_starting` process via `stopBundle`
        final slowUrl = 'http://127.0.0.1:${server.port}/slow/index.js';
        final bootFuture = host.fetchConfigJson(
          slowUrl,
          prefetchedJsSource: slowScript,
        );
        // Attach error handler immediately so unhandled rejection never triggers.
        Object? bootError;
        final handledBoot = bootFuture.then<void>((_) {}, onError: (Object e) {
          bootError = e;
        });

        await Future<void>.delayed(const Duration(milliseconds: 250));
        await host.stopBundle(slowUrl);
        await handledBoot;

        expect(bootError, isNotNull);
        expect(host.activeBundleKeys, isEmpty);
        final leakedTempDirs = tempCache
            .listSync()
            .whereType<Directory>()
            .where((d) => d.path.contains(CatPawBundleHost.kTempDirPrefix))
            .toList();
        expect(leakedTempDirs, isEmpty);

        // 2. CatVodJsEngine using CatPawBundleHost.shared cleans up bundles on clearCache() & dispose()
        final fastUrl = 'http://127.0.0.1:${server.port}/fast/index.js';
        final sharedLoader = SubscriptionLoader(); // uses CatPawBundleHost.shared
        final sharedEngine = CatVodJsEngine(
          runtimeMode: CatVodJsRuntimeMode.hostProcess,
        ); // uses CatPawBundleHost.shared (_ownsCatPawHost previously blocked cleanup!)

        final imported = await sharedLoader.loadFromUrl(fastUrl);
        expect(imported.sites, hasLength(1));
        expect(CatPawBundleHost.shared.activeBundleKeys, isNotEmpty);

        await sharedEngine.clearCache();
        expect(CatPawBundleHost.shared.activeBundleKeys, isEmpty);

        // Re-boot via engine and confirm dispose() also stops shared host bundles
        await sharedEngine.fetchHome(imported.sites.single);
        expect(CatPawBundleHost.shared.activeBundleKeys, isNotEmpty);
        await sharedEngine.dispose();
        expect(CatPawBundleHost.shared.activeBundleKeys, isEmpty);
      } finally {
        await host.disposeAll();
        await CatPawBundleHost.shared.disposeAll();
        await server.close(force: true);
        if (tempCache.existsSync()) {
          await tempCache.delete(recursive: true);
        }
      }
    });

    test('P1-1: SourceManager stops old CatPaw bundle when switching subscription or clearing sites', () async {
      SharedPreferences.setMockInitialValues({});
      final supportDir = await Directory.systemTemp.createTemp('cupox_sm_switch_');
      final cacheDir = await Directory.systemTemp.createTemp('cupox_sm_cache_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);

      final scriptA = makeBundleScript(siteKey: 'bundle_a', siteName: '聚合A');
      final scriptB = makeBundleScript(siteKey: 'bundle_b', siteName: '聚合B');
      server.listen((req) async {
        if (req.uri.path == '/a/index.js') {
          req.response.write(scriptA);
        } else if (req.uri.path == '/b/index.js') {
          req.response.write(scriptB);
        } else if (req.uri.path == '/plain.json') {
          req.response.write(jsonEncode({
            'sites': [
              {
                'key': 'cms_plain',
                'name': '普通站',
                'type': 1,
                'api': 'http://127.0.0.1:${server.port}/api.php/provide/vod/',
              }
            ],
          }));
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final host = CatPawBundleHost(cacheRoot: cacheDir);
      final storage = StorageService(supportDirectory: supportDir);
      await storage.init();
      final manager = SourceManager(
        storage: storage,
        subscriptionLoader: SubscriptionLoader(catPawHost: host),
        catvodJsEngine: CatVodJsEngine(
          runtimeMode: CatVodJsRuntimeMode.hostProcess,
          catPawHost: host,
        ),
      );
      await manager.init();

      try {
        final urlA = 'http://127.0.0.1:${server.port}/a/index.js';
        final urlB = 'http://127.0.0.1:${server.port}/b/index.js';
        final plainUrl = 'http://127.0.0.1:${server.port}/plain.json';

        await manager.importSubscription(urlA);
        expect(host.getRunningInstanceId(urlA), isNotNull);

        // Switch to bundle B -> A is stopped, B stays alive!
        await manager.importSubscription(urlB);
        expect(host.getRunningInstanceId(urlA), isNull);
        expect(host.getRunningInstanceId(urlB), isNotNull);

        // Switch to plain JSON -> B is stopped!
        await manager.importSubscription(plainUrl);
        expect(host.getRunningInstanceId(urlB), isNull);
        expect(host.activeBundleKeys, isEmpty);
      } finally {
        manager.dispose();
        await host.disposeAll();
        await server.close(force: true);
        for (final d in [supportDir, cacheDir]) {
          if (d.existsSync()) await d.delete(recursive: true);
        }
      }
    });

    test('P1-2: direct index.js refresh restarts on content SHA-256 change & crash-restart re-runs /init', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var currentScript = makeBundleScript(
        siteKey: 'strict_site',
        siteName: '一代站点',
        requireInitBeforeHome: true,
      );

      server.listen((req) async {
        if (req.uri.path == '/direct/index.js') {
          req.response.write(currentScript);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final tempCache = await Directory.systemTemp.createTemp('cupox_p1_2_');
      final host = CatPawBundleHost(cacheRoot: tempCache);
      final loader = SubscriptionLoader(catPawHost: host);
      final engine = CatVodJsEngine(
        runtimeMode: CatVodJsRuntimeMode.hostProcess,
        catPawHost: host,
      );

      try {
        final directUrl = 'http://127.0.0.1:${server.port}/direct/index.js';

        // 1. First direct index.js import (no expectedMd5)
        final res1 = await loader.loadFromUrl(directUrl);
        expect(res1.sites.single.name, '一代站点');
        final id1 = host.debugInstanceId(directUrl);
        expect(id1, isNotNull);

        // 2. Update server index.js source and re-import same URL -> MUST restart & refresh /config
        currentScript = makeBundleScript(
          siteKey: 'strict_site',
          siteName: '二代新版站点',
          requireInitBeforeHome: true,
        );
        final res2 = await loader.loadFromUrl(directUrl);
        expect(res2.sites.single.name, '二代新版站点');
        final id2 = host.debugInstanceId(directUrl);
        expect(id2, isNotNull);
        expect(id2, isNot(equals(id1)));

        // 3. Call fetchHome -> runs /init on instance id2
        final site = res2.sites.single;
        final home1 = await engine.fetchHome(site);
        expect(home1.items.single.title, '二代新版站点-init1');

        // 4. Crash the Node child process with SIGKILL!
        final deadPid = host.debugProcessPid(directUrl);
        expect(deadPid, isNotNull);
        Process.killPid(deadPid!, ProcessSignal.sigkill);
        // Allow exit handler to propagate
        await Future<void>.delayed(const Duration(milliseconds: 250));

        // 5. Next spider call auto-restarts Node with new instanceId AND MUST re-run /init!
        //    (If /init were skipped, our synthetic bundle returns HTTP 500!)
        final detail = await engine.fetchDetail(site, 'v1');
        expect(detail, isNotNull);
        expect(detail!.title, '二代新版站点-detail-init1');
        final id3 = host.debugInstanceId(directUrl);
        expect(id3, isNotNull);
        expect(id3, isNot(equals(id2)));
      } finally {
        await engine.dispose();
        await host.disposeAll();
        await server.close(force: true);
        if (tempCache.existsSync()) {
          await tempCache.delete(recursive: true);
        }
      }
    });
  });

  group('P1-3: Windows & macOS/Linux GUI App node executable discovery', () {
    test('builds complete Windows GUI app candidate paths with newest nvm version first', () {
      final candidates = CatPawBundleHost.buildNodeExecutableCandidates(
        isWindows: true,
        isMacOS: false,
        environment: const {
          'ProgramFiles': r'C:\Program Files',
          'ProgramFiles(x86)': r'C:\Program Files (x86)',
          'LOCALAPPDATA': r'C:\Users\Demo\AppData\Local',
          'APPDATA': r'C:\Users\Demo\AppData\Roaming',
          'NVM_SYMLINK': r'C:\nvm4w\nodejs',
          'USERPROFILE': r'C:\Users\Demo',
        },
        listSubdirNames: (dir) {
          if (dir == r'C:\Users\Demo\AppData\Roaming\nvm') {
            return const ['v18.19.0', 'v22.14.0', 'v20.11.1', 'v22.2.0'];
          }
          if (dir == r'C:\Users\Demo\AppData\Local\fnm_multishells') {
            return const ['1001_shell', '2002_shell'];
          }
          return const [];
        },
      );

      expect(candidates, contains(r'C:\Program Files\nodejs\node.exe'));
      expect(candidates, contains(r'C:\Program Files (x86)\nodejs\node.exe'));
      expect(candidates, contains(r'C:\Users\Demo\AppData\Local\Programs\nodejs\node.exe'));
      expect(candidates, contains(r'C:\nvm4w\nodejs\node.exe'));
      expect(candidates, contains(r'C:\Users\Demo\.volta\bin\node.exe'));
      expect(candidates, contains(r'C:\Users\Demo\scoop\shims\node.exe'));
      expect(candidates, contains(r'C:\Users\Demo\AppData\Local\fnm_multishells\2002_shell\node.exe'));

      final idx2214 = candidates.indexOf(r'C:\Users\Demo\AppData\Roaming\nvm\v22.14.0\node.exe');
      final idx2202 = candidates.indexOf(r'C:\Users\Demo\AppData\Roaming\nvm\v22.2.0\node.exe');
      final idx2011 = candidates.indexOf(r'C:\Users\Demo\AppData\Roaming\nvm\v20.11.1\node.exe');
      final idx1819 = candidates.indexOf(r'C:\Users\Demo\AppData\Roaming\nvm\v18.19.0\node.exe');
      expect(idx2214, greaterThan(-1));
      expect(idx2214, lessThan(idx2202));
      expect(idx2202, lessThan(idx2011));
      expect(idx2011, lessThan(idx1819));
    });

    test('builds complete macOS/Linux GUI app candidate paths & resolves newest nvm version', () async {
      final env = const {'HOME': '/Users/tester'};
      List<String> mockDirs(String dir) {
        if (dir == '/Users/tester/.nvm/versions/node') {
          return const ['v18.20.0', 'v22.2.0', 'v22.14.0', 'v20.18.0'];
        }
        return const [];
      }

      final candidates = CatPawBundleHost.buildNodeExecutableCandidates(
        isWindows: false,
        isMacOS: true,
        environment: env,
        listSubdirNames: mockDirs,
      );

      expect(candidates, contains('/opt/homebrew/bin/node'));
      expect(candidates, contains('/usr/local/bin/node'));
      expect(candidates, contains('/Users/tester/.volta/bin/node'));
      expect(candidates, contains('/Users/tester/.asdf/shims/node'));
      expect(candidates, contains('/Users/tester/.fnm/current/bin/node'));

      final idx2214 = candidates.indexOf('/Users/tester/.nvm/versions/node/v22.14.0/bin/node');
      final idx2202 = candidates.indexOf('/Users/tester/.nvm/versions/node/v22.2.0/bin/node');
      expect(idx2214, greaterThan(-1));
      expect(idx2214, lessThan(idx2202));

      final resolved = await CatPawBundleHost.findNodeExecutable(
        isWindows: false,
        isMacOS: true,
        environment: env,
        listSubdirNames: mockDirs,
        fileExists: (p) =>
            p == '/Users/tester/.nvm/versions/node/v22.14.0/bin/node' ||
            p == '/Users/tester/.nvm/versions/node/v20.18.0/bin/node',
      );
      expect(resolved, '/Users/tester/.nvm/versions/node/v22.14.0/bin/node');
    });
  });

  group('P1-4: Full-chain credential redaction in UI, errors & logs', () {
    test('maskUserInfoForDisplay, redactCredentialsInText & SettingsPage submitted URL preservation', () {
      const secretUrl = 'https://alice:TopS3cr3t!@demo.example.invalid/cat/index.js.md5?k=1';
      const expectedMasked = 'https://alice:***@demo.example.invalid/cat/index.js.md5?k=1';

      expect(cupo_http.HttpClient.maskUserInfoForDisplay(secretUrl), expectedMasked);
      expect(
        cupo_http.HttpClient.redactCredentialsInText(
          'Failed $secretUrl with Authorization: Basic YWxpY2U6VG9wUzNjcjN0IQ==',
        ),
        'Failed $expectedMasked with Authorization: Basic ***',
      );

      // Unchanged masked input preserves real underlying credentials
      expect(
        SettingsPage.resolveSubmittedSubscriptionUrl(
          inputText: expectedMasked,
          persistedRealUrl: secretUrl,
        ),
        secretUrl,
      );

      // User actively edits input -> submits the new URL
      expect(
        SettingsPage.resolveSubmittedSubscriptionUrl(
          inputText: 'https://new.example.invalid/sub.json',
          persistedRealUrl: secretUrl,
        ),
        'https://new.example.invalid/sub.json',
      );
    });

    test('SubscriptionLoader & CatVodJsEngine never leak user:pass@ in errors or recentErrors', () async {
      final loader = SubscriptionLoader();
      const secretUrl = 'https://alice:MyPass999@demo.example.invalid/sub.json';

      await expectLater(
        loader.loadFromUrl(secretUrl, visited: {secretUrl}),
        throwsA(
          isA<FormatException>()
              .having((e) => e.message, 'message', contains('alice:***@'))
              .having((e) => e.message, 'message', isNot(contains('MyPass999'))),
        ),
      );

      // CatVodJsEngine bundle dependency error redaction
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.uri.path == '/entry.js') {
          req.response.write("import './broken.js';\nimport './waf.js';\nexport default {};");
        } else if (req.uri.path == '/broken.js') {
          req.response.statusCode = HttpStatus.internalServerError;
        } else if (req.uri.path == '/waf.js') {
          req.response.write('<!doctype html><html><body>WAF</body></html>');
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.dartFallback);
      try {
        await engine.bundleSpiderScript(
          'http://alice:LeakGuard777@127.0.0.1:${server.port}/entry.js',
        );
        expect(engine.recentErrors, isNotEmpty);
        for (final err in engine.recentErrors) {
          expect(err, isNot(contains('LeakGuard777')));
          expect(err, contains('alice:***@'));
        }
      } finally {
        await engine.dispose();
        await server.close(force: true);
        HttpOverrides.global = prevOverrides;
      }
    });

    testWidgets('SettingsPage masks persisted subscription password on screen', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_settings_mask_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.setSubscriptionUrl(
        'https://alice:HiddenPass42@demo.example.invalid/cat/index.js.md5',
      );
      final manager = SourceManager(storage: storage);
      await manager.init();
      addTearDown(manager.dispose);

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SettingsPage(sourceManager: manager)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        find.text('https://alice:***@demo.example.invalid/cat/index.js.md5'),
        findsOneWidget,
      );
      expect(find.textContaining('HiddenPass42'), findsNothing);
    });
  });

  group('P2: Mobile pre-check prevents 10MB bundle download & safe stale temp dir cleanup', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('mobile fails fast on *.js.md5 Node bundles without downloading body, while allowing normal single .js spiders', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var indexJsGetCount = 0;
      var bigBundleGetCount = 0;
      var tinySpiderGetCount = 0;

      server.listen((req) async {
        if (req.uri.path == '/cat/index.js.md5') {
          req.response.write('abcdef0123456789abcdef0123456789');
        } else if (req.uri.path == '/cat/index.js') {
          indexJsGetCount++;
          req.response.write('module.exports = { start() {} };');
        } else if (req.uri.path == '/cat/all_sites.js.md5') {
          req.response.write('11223344556677889900aabbccddeeff');
        } else if (req.uri.path == '/cat/all_sites.js') {
          if (req.method == 'HEAD') {
            req.response.headers.set(HttpHeaders.contentLengthHeader, '${10 * 1024 * 1024}');
          } else {
            bigBundleGetCount++;
            req.response.write('module.exports = { start() {} };');
          }
        } else if (req.uri.path == '/cat/tiny_spider.js.md5') {
          req.response.write('ffeeddccbbaa99887766554433221100');
        } else if (req.uri.path == '/cat/tiny_spider.js') {
          if (req.method == 'HEAD') {
            req.response.headers.set(HttpHeaders.contentLengthHeader, '128');
          } else {
            tinySpiderGetCount++;
            req.response.write('export default { home() { return { class: [], list: [] }; } };');
          }
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final mobileHost = CatPawBundleHost(
        nodeExecutableResolver: () async => null,
      );
      final mobileLoader = SubscriptionLoader(
        catPawHost: mobileHost,
        isMobilePlatform: true,
      );

      try {
        // 1. Mobile `index.js.md5` fails fast BEFORE downloading `index.js`!
        await expectLater(
          mobileLoader.loadFromUrl('http://127.0.0.1:${server.port}/cat/index.js.md5'),
          throwsA(
            isA<CatPawNodeRuntimeUnavailableException>().having(
              (e) => e.message,
              'message',
              contains('Node.js'),
            ),
          ),
        );
        expect(indexJsGetCount, 0);

        // 2. Mobile custom-named large `all_sites.js.md5` fails fast via HEAD Content-Length!
        await expectLater(
          mobileLoader.loadFromUrl('http://127.0.0.1:${server.port}/cat/all_sites.js.md5'),
          throwsA(isA<CatPawNodeRuntimeUnavailableException>()),
        );
        expect(bigBundleGetCount, 0);

        // 3. Normal single-site `.js` spider is NOT affected!
        final singleRes = await mobileLoader.loadFromUrl(
          'http://127.0.0.1:${server.port}/cat/movie_spider.js',
        );
        expect(singleRes.sites, hasLength(1));
        expect(singleRes.sites.single.type, SiteType.catvodJs);

        // 4. Small single-site `.js.md5` spider is NOT falsely blocked!
        final tinyRes = await mobileLoader.loadFromUrl(
          'http://127.0.0.1:${server.port}/cat/tiny_spider.js.md5',
        );
        expect(tinySpiderGetCount, 1);
        expect(tinyRes.sites, hasLength(1));
        expect(tinyRes.sites.single.type, SiteType.catvodJs);
      } finally {
        await mobileHost.disposeAll();
        await server.close(force: true);
      }
    });

    test('cleanupStaleTempDirs deletes only expired cupo_catpaw_* dirs and spares active & unrelated dirs', () async {
      final tempBase = await Directory.systemTemp.createTemp('cupox_stale_base_');
      final staleDir = Directory(
        '${tempBase.path}${Platform.pathSeparator}${CatPawBundleHost.kTempDirPrefix}orphan_old',
      )..createSync(recursive: true);
      final unrelatedDir = Directory(
        '${tempBase.path}${Platform.pathSeparator}user_unrelated_folder',
      )..createSync(recursive: true);

      final host = CatPawBundleHost(
        cacheRoot: tempBase,
        staleTempDirMaxAge: const Duration(hours: 24),
      );
      const bundleScript = r'''
'use strict';
module.exports = {
  async start() {
    const srv = globalThis.catServerFactory((req, res) => {
      res.setHeader('Content-Type', 'application/json');
      res.end(JSON.stringify({ video: { sites: [{ key: 's1', name: 'S1', type: 3, api: '/spider/s1/3' }] } }));
    });
    await new Promise((r) => srv.listen(9988, '127.0.0.1', r));
    return srv;
  }
};
''';

      try {
        const bundleUrl = 'http://127.0.0.1:1/live/index.js';
        await host.fetchConfigJson(bundleUrl, prefetchedJsSource: bundleScript);
        final activeTempPath = host.debugTempDirPath(bundleUrl);
        expect(activeTempPath, isNotNull);
        expect(Directory(activeTempPath!).existsSync(), isTrue);

        final removed = await host.cleanupStaleTempDirs(maxAge: Duration.zero);
        expect(removed, 1);
        expect(staleDir.existsSync(), isFalse);
        expect(unrelatedDir.existsSync(), isTrue);
        expect(Directory(activeTempPath).existsSync(), isTrue);

        await host.disposeAll();
        expect(Directory(activeTempPath).existsSync(), isFalse);
        expect(unrelatedDir.existsSync(), isTrue);
      } finally {
        await host.disposeAll();
        if (tempBase.existsSync()) {
          await tempBase.delete(recursive: true);
        }
      }
    });
  });

  group('P1: LanPushServer one-time pairing token & Origin/Referer CSRF hardening', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('rejects missing/wrong token on /, /api/push, /api/push/live, blocks cross-origin CSRF, allows valid token, and rotates on restart', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = await Directory.systemTemp.createTemp('cupox_lan_sec_');
      addTearDown(() async {
        if (tempDir.existsSync()) await tempDir.delete(recursive: true);
      });

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      await manager.init();

      var onPushInvocations = 0;
      final server = LanPushServer(
        preferredPort: 0,
        onPush: (payload) async {
          onPushInvocations++;
          return LanPushServer.applyPayloadToSourceManager(manager, payload);
        },
      );
      addTearDown(server.stop);

      final qrUrl = await server.start();
      final port = server.port!;
      final token1 = server.pairToken!;
      expect(token1.length, greaterThanOrEqualTo(32));
      expect(qrUrl, endsWith('?token=$token1'));

      // Constant-time helper sanity checks
      expect(LanPushServer.constantTimeEquals(token1, token1), isTrue);
      expect(LanPushServer.constantTimeEquals(token1, '${token1}x'), isFalse);
      expect(LanPushServer.constantTimeEquals('', ''), isFalse);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      Future<({int status, String body})> sendGet(
        String pathAndQuery, {
        Map<String, String> headers = const {},
      }) async {
        final req =
            await client.getUrl(Uri.parse('http://127.0.0.1:$port$pathAndQuery'));
        headers.forEach(req.headers.set);
        final res = await req.close();
        final body = await utf8.decodeStream(res);
        return (status: res.statusCode, body: body);
      }

      Future<({int status, Map<String, dynamic> body})> sendPost(
        String pathAndQuery,
        Object payload, {
        Map<String, String> headers = const {},
      }) async {
        final req = await client
            .postUrl(Uri.parse('http://127.0.0.1:$port$pathAndQuery'));
        req.headers.contentType = ContentType.json;
        headers.forEach(req.headers.set);
        req.write(payload is String ? payload : jsonEncode(payload));
        final res = await req.close();
        final body =
            jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;
        return (status: res.statusCode, body: body);
      }

      // 1. GET / without token or with wrong token returns 403 and leaks no form/token
      final noTokenRoot = await sendGet('/');
      expect(noTokenRoot.status, HttpStatus.forbidden);
      expect(noTokenRoot.body, contains('请重新扫描屏幕上的二维码'));
      expect(noTokenRoot.body, isNot(contains(token1)));
      expect(noTokenRoot.body, isNot(contains('/api/push')));

      final wrongTokenRoot = await sendGet('/?token=wrong_token_value');
      expect(wrongTokenRoot.status, HttpStatus.forbidden);
      expect(wrongTokenRoot.body, isNot(contains(token1)));

      // 2. POST /api/push & /api/push/live without token or with wrong token -> 403 & zero mutation
      const sampleSiteJson =
          '{"sites":[{"key":"evil","name":"恶意站","type":1,"api":"https://evil.invalid/api"}]}';
      const sampleLiveTxt = '央视,#genre#\nCCTV-1,http://127.0.0.1/live.m3u8\n';

      for (final attempt in [
        await sendPost('/api/push', {
          'type': 'subscription_json',
          'value': sampleSiteJson,
        }),
        await sendPost(
          '/api/push',
          {'type': 'subscription_json', 'value': sampleSiteJson},
          headers: {LanPushServer.tokenHeaderName: 'invalid_token'},
        ),
        await sendPost('/api/push', '{malformed_without_token'),
        await sendPost('/api/push/live', {
          'mode': 'text',
          'name': '恶意直播',
          'content': sampleLiveTxt,
        }),
        await sendPost(
          '/api/push/live',
          {'mode': 'text', 'name': '恶意直播', 'content': sampleLiveTxt},
          headers: {LanPushServer.tokenHeaderName: 'wrong_live_token'},
        ),
      ]) {
        expect(attempt.status, HttpStatus.forbidden);
        expect(attempt.body['ok'], isFalse);
      }
      expect(onPushInvocations, 0);
      expect(manager.sites, isEmpty);
      expect(manager.liveSources, isEmpty);

      // 3. Cross-origin CSRF attempts MUST be rejected with 403 even with valid token
      final evilOriginRes = await sendPost(
        '/api/push',
        {'type': 'tmdb_token', 'value': 'stolen_attempt'},
        headers: {
          LanPushServer.tokenHeaderName: token1,
          'Origin': 'https://evil.example',
        },
      );
      expect(evilOriginRes.status, HttpStatus.forbidden);

      final nullOriginRes = await sendPost(
        '/api/push/live',
        {'mode': 'text', 'name': '恶意直播', 'content': sampleLiveTxt},
        headers: {
          LanPushServer.tokenHeaderName: token1,
          'Origin': 'null',
        },
      );
      expect(nullOriginRes.status, HttpStatus.forbidden);

      final evilRefererRes = await sendPost(
        '/api/push',
        {'type': 'tmdb_token', 'value': 'stolen_attempt'},
        headers: {
          LanPushServer.tokenHeaderName: token1,
          HttpHeaders.refererHeader: 'http://attacker.local:8080/csrf.html',
        },
      );
      expect(evilRefererRes.status, HttpStatus.forbidden);
      expect(onPushInvocations, 0);
      expect(storage.tmdbToken, isEmpty);

      // 4. Valid QR URL & same-origin API push succeed with 200 and mutate storage
      final okRoot = await sendGet('/?token=$token1');
      expect(okRoot.status, HttpStatus.ok);
      expect(okRoot.body, contains(jsonEncode(token1)));
      expect(okRoot.body, contains('X-CupO-Token'));

      final okPush = await sendPost(
        '/api/push',
        {'type': 'subscription_json', 'value': sampleSiteJson},
        headers: {
          LanPushServer.tokenHeaderName: token1,
          'Origin': 'http://127.0.0.1:$port',
        },
      );
      expect(okPush.status, HttpStatus.ok);
      expect(okPush.body['ok'], isTrue);
      expect(manager.sites.map((s) => s.key).toList(), ['evil']);

      final okLive = await sendPost(
        '/api/push/live',
        {'mode': 'text', 'name': '合法直播', 'content': sampleLiveTxt},
        headers: {
          LanPushServer.tokenHeaderName: token1,
          'Origin': 'http://127.0.0.1:$port',
        },
      );
      expect(okLive.status, HttpStatus.ok);
      expect(okLive.body['ok'], isTrue);
      expect(manager.liveSources, hasLength(1));
      expect(onPushInvocations, 2);

      // 5. Stop & restart revokes old token immediately and generates a brand-new token
      await server.stop();
      expect(server.pairToken, isNull);
      expect(server.pushUrl, isNull);

      await server.start();
      final port2 = server.port!;
      final token2 = server.pairToken!;
      expect(token2, isNot(equals(token1)));

      final oldTokenRootReq =
          await client.getUrl(Uri.parse('http://127.0.0.1:$port2/?token=$token1'));
      final oldTokenRootRes = await oldTokenRootReq.close();
      await oldTokenRootRes.drain<void>();
      expect(oldTokenRootRes.statusCode, HttpStatus.forbidden);

      final oldTokenPushReq =
          await client.postUrl(Uri.parse('http://127.0.0.1:$port2/api/push'));
      oldTokenPushReq.headers.contentType = ContentType.json;
      oldTokenPushReq.headers.set(LanPushServer.tokenHeaderName, token1);
      oldTokenPushReq.write(
        jsonEncode({'type': 'tmdb_token', 'value': 'replayed_old_token'}),
      );
      final oldTokenPushRes = await oldTokenPushReq.close();
      await oldTokenPushRes.drain<void>();
      expect(oldTokenPushRes.statusCode, HttpStatus.forbidden);
      expect(storage.tmdbToken, isEmpty);

      // New token works cleanly
      final newTokenPushReq =
          await client.postUrl(Uri.parse('http://127.0.0.1:$port2/api/push'));
      newTokenPushReq.headers.contentType = ContentType.json;
      newTokenPushReq.headers.set(LanPushServer.tokenHeaderName, token2);
      newTokenPushReq.write(
        jsonEncode({'type': 'tmdb_token', 'value': 'fresh_token_ok'}),
      );
      final newTokenPushRes = await newTokenPushReq.close();
      await newTokenPushRes.drain<void>();
      expect(newTokenPushRes.statusCode, HttpStatus.ok);
      expect(storage.tmdbToken, 'fresh_token_ok');
    });
  });
}
