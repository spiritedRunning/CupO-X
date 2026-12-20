import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/catpaw_bundle_host.dart';
import 'package:cupo_x/core/sources/catvod_dart_fallback.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/default_subscription_bootstrap.dart';
import 'package:cupo_x/core/sources/pan_site_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/http_client.dart' as net;
import 'package:cupo_x/ui/pages/browse_page.dart';
import 'package:cupo_x/ui/pages/detail_page.dart';
import 'package:cupo_x/ui/pages/home_page.dart';
import 'package:cupo_x/ui/pages/search_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/cinema_backdrop.dart';
import 'package:cupo_x/ui/widgets/multi_repo_switcher_dialog.dart';
import 'package:cupo_x/ui/widgets/poster_card.dart';
import 'package:cupo_x/ui/widgets/tv_focusable.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

SiteConfig site(String name) => SiteConfig(
  key: 'same',
  name: name,
  type: SiteType.cmsJson,
  apiUrl: 'http://mock.example/$name',
);
String config(String name) => jsonEncode({
  'sites': [site(name).toJson()],
});
VodItem movie(String name) =>
    VodItem(id: '1', siteKey: 'same', siteName: 'Demo', title: name);
HomePageData home(String name) => HomePageData(
  categories: const [VodCategory(typeId: '1', typeName: '影片')],
  items: [movie(name)],
);

class _PanClient extends net.HttpClient {
  final paths = <String>[];
  String year = '2024';

  @override
  Future<String> getTextWithDohBypass(
    String url, {
    Map<String, String>? headers,
    Duration? receiveTimeout,
    bool forceBypass = false,
  }) async {
    final path = Uri.parse(url).path;
    paths.add(path);
    if (path.contains('/search.html') && year == '2024') {
      throw DohRouteNotFoundException(statusCode: 404, url: url);
    }
    return '<html><div class="library-box"><a href="/">全部</a>'
        '<a href="/index.php/vod/show/year/$year/id/1.html">$year</a></div>${' ' * 200}</html>';
  }
}

class _Cms extends CmsSourceEngine {
  final calls = <String>[];
  final categories = <String>[];
  final searches = <String>[];
  final queued = <Completer<HomePageData>>[];
  Completer<List<VodItem>>? oldCategory;
  @override
  Future<HomePageData> fetchHome(SiteConfig site) async {
    calls.add(site.name);
    if (queued.isNotEmpty) return queued.removeAt(0).future;
    return home('Home${site.name}');
  }

  @override
  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    categories.add(site.name);
    if (site.name == 'A' && oldCategory != null) return oldCategory!.future;
    return [movie('Browse${site.name}')];
  }

  @override
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    searches.add(site.name);
    return [movie('Search${site.name}')];
  }
}

class _RestartedHost extends CatPawBundleHost {
  final started = Completer<void>(), release = Completer<void>();
  int instance = 1;
  int stops = 0;

  @override
  Future<int> ensureBundleInstanceId(String bundleUrl) async => instance;

  @override
  int getRunningInstanceId(String bundleUrl) => instance;

  @override
  Future<void> stopBundle(String urlOrKey) async => stops++;

  @override
  Future<dynamic> callSpider({
    required String bundleUrl,
    required String spiderPath,
    required String action,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    if (action == 'home' && instance == 1) {
      started.complete();
      await release.future;
      throw const SocketException('previous instance closed');
    }
    return <String, dynamic>{};
  }
}

class _SlowStorage extends StorageService {
  _SlowStorage(Directory dir) : super(supportDirectory: dir);
  final started = Completer<void>(), release = Completer<void>();
  final writes = <String>[];
  @override
  Future<void> saveSites(List<SiteConfig> sites) async {
    writes.add(sites.first.name);
    if (!started.isCompleted) {
      started.complete();
      await release.future;
    }
    await super.saveSites(sites);
  }
}

class _Fixture {
  late Directory dir;
  final cms = _Cms();
  late SourceManager manager;
  late String base;
  late HttpServer server;
  final gets = <String>[];
  final arrived = Completer<void>(), release = Completer<void>();
  int count = 100;
  bool fail = false;
  String routes(List<String> names) => jsonEncode({
    'urls': [
      for (final n in names) {'name': n, 'url': '$base/$n'},
    ],
  });
  Future<void> init() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('catalog_cases_');
    manager = SourceManager(
      storage: StorageService(supportDirectory: dir),
      cmsEngine: cms,
    );
    await manager.init();
    await manager.storage.setDoubanScrapeEnabled(false);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final name = req.uri.pathSegments.last;
      final res = req.response;
      if (req.uri.query.isEmpty) gets.add(name);
      if (name == 'B') {
        if (!arrived.isCompleted) arrived.complete();
        await release.future;
      }
      if (req.headers.value('user-agent') != 'okhttp/3.15' || name == 'fake') {
        res.write('<!DOCTYPE html><title>ordinary</title>');
      } else if (const ['jarLive', 'placeholder', 'jarOnly'].contains(name)) {
        res.write(jsonEncode({
          'sites': [
            if (name == 'placeholder')
              {'key': 'douban_discovery', 'type': 1, 'api': '$base/api'}
            else
              for (var i = 0; i < 2; i++)
                {'key': 'jar$i', 'type': 3, 'api': 'csp_demo$i', 'jar': './a.jar'},
          ],
          if (name != 'jarOnly')
            'lives': [
              {'name': name, 'url': '$base/$name.m3u'},
            ],
        }));
      } else if (name == 'list') {
        res.write(routes(List.generate(count, (i) => 'Channel$i')));
      } else if (name.startsWith('bad') || fail) {
        res.statusCode = 500;
      } else if (name == 'comments') {
        final sample = req.uri.queryParameters['case'];
        final (prefix, suffix) = switch (sample) {
          'bom' => ('\uFEFF', '/**/'),
          'space' => ('  ', '// ***\n'),
          _ => ('/* header */\n', '// **v2\n'),
        };
        res.add(utf8.encode('$prefix${config('A')}$suffix'));
      } else if (name == 'stars') {
        res.write(
          '  {"sites":[{"key":"stars","type":1,"name":"a**b","api":"./api"}]}',
        );
      } else if (name == 'xml') {
        res.write('<rss><list/></rss>');
      } else if (name == 'pan') {
        res.write(
          '<html><title>网盘</title><a href="/voddetail/99">Demo</a></html>',
        );
      } else if (name == 'jpeg' || name == 'png') {
        res.add([
          if (name == 'jpeg') ...[
            255,
            216,
            255,
            224,
            0,
            16,
            ...'JFIF'.codeUnits,
            0,
            255,
            217,
          ] else ...[
            137,
            80,
            78,
            71,
            13,
            10,
            26,
            10,
            0,
            255,
          ],
          ...ascii.encode('**${base64Encode(utf8.encode(config(name)))}'),
        ]);
      } else if (name.startsWith('aes')) {
        final key = List.generate(5, (i) => 65 + i);
        final iv = List.generate(name == 'aes16' ? 16 : 13, (i) => 48 + i % 10);
        final body = CatVodCrypto.aesEncrypt(
          utf8.encode(config(name)),
          name == 'aesDigit' ? [...key, ...List.filled(11, 48)] : key,
          iv: name == 'aesDigit' ? [...iv, 48, 48, 48] : iv,
        );
        final hex = CatVodCrypto.bytesToHex([
          36,
          35,
          ...key,
          35,
          36,
          ...body,
          ...iv,
        ]);
        res.write(name == 'aesbad' ? hex.substring(0, hex.length - 2) : hex);
      } else if (name == 'go') {
        res.statusCode = 302;
        res.headers.set('Location', Uri.encodeFull('/目录/配置'));
      } else if (name == '配置') {
        res.write('{"sites":[{"key":"local","type":1,"api":"./api"}]}');
      } else {
        res.write(config(name));
      }
      await res.close();
    });
  }

  Future<void> dispose() async {
    if (!release.isCompleted) release.complete();
    await server.close(force: true);
    manager.dispose();
    await dir.delete(recursive: true);
  }

  Future<void> waitHome() async {
    for (
      var i = 0;
      i < 500 && (manager.isLoadingHome || manager.isSwitchingRepo);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(manager.isLoadingHome || manager.isSwitchingRepo, false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HttpOverrides? prior;
  setUp(() {
    prior = HttpOverrides.current;
    HttpOverrides.global = null;
  });
  tearDown(() => HttpOverrides.global = prior);
  Future<_Fixture> create() async {
    final f = _Fixture();
    await f.init();
    addTearDown(f.dispose);
    return f;
  }

  test(
    'RFC 3492 label vectors, mixed separators, encoded path and route dedup',
    () {
      const normalize = net.HttpClient.normalizeUrl;
      expect(
        normalize('http://他们为什么不说中文/'),
        'http://xn--ihqwcrb4cv8a8dqg056pqjye/',
      );
      expect(normalize('http://中文。中国/'), 'http://xn--fiq228c.xn--fiqs8s/');
      expect(
        normalize('http://www｡测试域名．example:8123/中文?q=1%2F2'),
        'http://www.xn--eqrt2gbuzr31a.example:8123/%E4%B8%AD%E6%96%87?q=1%2F2',
      );
      expect(
        normalize('http://bücher.example/'),
        'http://xn--bcher-kva.example/',
      );
      expect(normalize('http://[::1]:9012/a?x=1'), 'http://[::1]:9012/a?x=1');
      final manifest = SubscriptionLoader.tryParseMultiRepoManifest(
        '{"urls":[{"url":"./a"},{"url":"http://xn--0zwm56d.example/a"}]}',
        baseUrl: 'http://测试.example/root',
      )!;
      expect(manifest.routes.single.url, 'http://xn--0zwm56d.example/a');
      expect(manifest.rootUrl, 'http://xn--0zwm56d.example/root');
    },
  );

  test('IDN redirect requests reach loopback with the correct host, port and Chinese path', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = <String>[];
    server.listen((req) async {
      seen.add(
        '${req.headers.host}:${req.headers.port}/${req.uri.pathSegments.last}',
      );
      if (seen.length == 1) {
        req.response.statusCode = 302;
        req.response.headers.set(
          'location',
          Uri.encodeFull('http://中文.example:${server.port}/配置'),
        );
      } else {
        req.response.write(config('A'));
      }
      await req.response.close();
    });
    final dio = Dio()
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => HttpClient()
          ..findProxy = ((_) => 'DIRECT')
          ..connectionFactory = (uri, _, _) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, uri.port),
      );
    addTearDown(() => dio.close(force: true));
    final loader = SubscriptionLoader(httpClient: net.HttpClient(dio: dio));
    expect(
      (await loader.loadFromUrl('http://测试.example:${server.port}/入口'))
          .sites
          .single
          .name,
      'A',
    );
    expect(seen, [
      'xn--0zwm56d.example:${server.port}/入口',
      'xn--fiq228c.example:${server.port}/配置',
    ]);
  });

  test(
    'BOM and leading comments preserve JSON before trailing stars',
    () async {
      final f = await create();
      final loader = SubscriptionLoader();
      for (final sample in ['bom', 'space', 'comment']) {
        final result = await loader.loadFromUrl(
          '${f.base}/comments?case=$sample',
        );
        expect(result.sites.single.name, 'A', reason: sample);
      }
    },
  );

  test('TVBox UA, redirect base, image bytes, CBC variants, HTML and Python filtering', () async {
    final f = await create();
    final loader = SubscriptionLoader();
    expect(await net.HttpClient().getText('${f.base}/A'), contains('ordinary'));
    expect(
      (await loader.loadFromUrl('${f.base}/stars')).sites.single.name,
      'a**b',
    );
    for (final name in ['jpeg', 'png', 'aes13', 'aes16', 'aesDigit']) {
      expect(
        (await loader.loadFromUrl('${f.base}/$name')).sites.single.name,
        name,
      );
    }
    await expectLater(
      loader.loadFromUrl('${f.base}/aesbad'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('解密失败'),
        ),
      ),
    );
    expect(
      Uri.parse((await loader.loadFromUrl('${f.base}/go')).sites.single.apiUrl)
          .pathSegments,
      ['目录', 'api'],
    );
    expect(
      (await loader.loadFromUrl('${f.base}/pan')).sites.single.type,
      SiteType.panHtml,
    );
    await expectLater(
      loader.loadFromUrl('${f.base}/fake'),
      throwsFormatException,
    );
    final result = await loader.loadFromText(f.routes(['fake', 'pan', 'A']));
    expect(result.multiRepo!.activeRouteName, 'A');
    final parsed = loader.parseSubscriptionText('''{"sites":[
      {"type":3,"api":"http://mock.example/a.PY?x=1#f"},
      {"type":3,"api":"python","ext":"./spider.py"},
      {"type":1,"api":"http://mock.example/ok"}]}''');
    expect(parsed.skippedPythonCount, 2);
    expect(parsed.sites.single.type, SiteType.cmsJson);
  });

  test(
    'late failure of a previous process never stops the replacement',
    () async {
      final host = _RestartedHost();
      final engine = CatVodJsEngine(catPawHost: host);
      addTearDown(engine.dispose);
      final source = site('A').copyWith(
        type: SiteType.catvodJs,
        apiUrl: CatPawBundleHost.buildBundleSiteUrl(
          'http://mock.example/index.js',
          '/spider/example',
        ),
      );
      final pending = engine.fetchHome(source);
      await host.started.future;
      host.instance = 2;
      host.release.complete();
      await pending;
      expect(host.stops, 0);
    },
  );

  test('late A home cannot replace same-key C on disk or in memory', () async {
    final f = await create();
    final m = f.manager;
    final old = Completer<HomePageData>();
    f.cms.queued.add(old);
    await m.importSubscriptionText(f.routes(['A', 'C']));
    await m.switchRepoRoute(m.repoRoutes.last);
    await f.waitHome();
    old.complete(home('HomeA'));
    await Future<void>.delayed(Duration.zero);
    final restored = SourceManager(
      storage: StorageService(supportDirectory: f.dir),
    );
    addTearDown(restored.dispose);
    await restored.init();
    expect(f.cms.calls, ['A', 'C']);
    for (final current in [m, restored]) {
      expect(current.homeData.items.single.title, 'HomeC');
      expect(current.activeRepoDisplayName, 'C');
      expect(current.isLoadingHome, false);
    }
  });

  test(
    'pasted manifest survives startup with a same-key builtin and no outer URL',
    () async {
      final f = await create();
      await f.manager.importSubscriptionText(f.routes(['A', 'C']));
      await f.waitHome();
      final m = SourceManager(storage: StorageService(supportDirectory: f.dir));
      addTearDown(m.dispose);
      await m.init();
      final bootstrap = DefaultSubscriptionBootstrap(
        defaultSubUrl: '${f.base}/builtin',
        defaultSubB64: base64Encode(utf8.encode(config('builtin'))),
      );
      await bootstrap.applyOfflineFallbackIfNeeded(m);
      expect(await bootstrap.refreshRemoteSilently(m), false);
      expect(m.sites.single.name, 'A');
      expect(m.homeData.items.single.title, 'HomeA');
      expect(m.storage.subscriptionUrl, isEmpty);
      expect(f.gets, ['A']);
    },
  );

  for (final clear in [false, true]) {
    test(
      'late B cannot replace ${clear ? "clear" : "C"} in memory or on restart',
      () async {
        final f = await create();
        final m = f.manager;
        await m.importSubscriptionText(f.routes(['A', 'B', 'C']));
        final slow = m.switchRepoRoute(m.repoRoutes[1]);
        await f.arrived.future.timeout(const Duration(seconds: 3));
        if (clear) {
          await m.clearSubscription();
        } else {
          await m.switchRepoRoute(m.repoRoutes.last);
        }
        f.release.complete();
        await slow;
        await f.waitHome();
        expect(m.isSwitchingRepo, false);
        expect(f.cms.calls, clear ? ['A'] : ['A', 'C']);
        final restored = SourceManager(
          storage: StorageService(supportDirectory: f.dir),
        );
        addTearDown(restored.dispose);
        await restored.init();
        for (final manager in [m, restored]) {
          expect(manager.multiRepoConfig?.activeRouteName, clear ? null : 'C');
          expect(manager.sites.map((s) => s.name), clear ? [] : ['C']);
          expect(
            manager.homeData.items.map((e) => e.title),
            clear ? [] : ['HomeC'],
          );
        }
      },
    );
  }
  test('later home wins over delayed same-site success and failure, legacy snapshots skipped', () async {
    final f = await create();
    final m = f.manager;
    await m.storage.writeHomeSnapshot('same', home('legacy'));
    await m.addCustomSite(site('A'));
    final restored = SourceManager(
      storage: StorageService(supportDirectory: f.dir),
    );
    addTearDown(restored.dispose);
    await restored.init();
    expect(restored.homeData.isEmpty, true);
    for (final fail in [false, true]) {
      final gate = Completer<HomePageData>();
      f.cms.queued.add(gate);
      final first = m.loadHome(forceRefresh: true);
      await m.loadHome(forceRefresh: true);
      if (fail) {
        gate.completeError(StateError('old'));
      } else {
        gate.complete(home('old'));
      }
      await first;
      expect(m.homeData.items.single.title, 'HomeA');
      expect(m.homeError, isEmpty);
      expect(m.isLoadingHome, false);
      expect(
        (await m.storage.readHomeSnapshot(
          'same',
          sourceId: m.activeSourceId,
        ))!.items.single.title,
        'HomeA',
      );
    }
    await m.addCustomSite(site('A').copyWith(ext: 'other'));
    expect(
      await m.storage.readHomeSnapshot('same', sourceId: m.activeSourceId),
      isNull,
    );
  });

  test(
    'one in-flight write coalesces later commits to latest complete selection',
    () async {
      final f = await create();
      final storage = _SlowStorage(f.dir);
      final m = SourceManager(storage: storage);
      addTearDown(m.dispose);
      await m.init();
      Future<void> apply(String name) => m.applySubscriptionResult(
        SubscriptionImportResult(
          sites: [site(name)],
          lives: [LiveSourceConfig(name: name, url: '${f.base}/$name')],
        ),
        subscriptionUrl: '${f.base}/$name',
        activateFirstSite: true,
      );
      final initial = apply('A');
      await storage.started.future;
      final b = apply('B'), c = apply('C');
      storage.release.complete();
      await Future.wait([initial, b, c]);
      expect(storage.writes, ['A', 'C']);
      expect(storage.getSites().single.name, 'C');
      expect(storage.getLiveSources().single.name, 'C');
      expect(storage.subscriptionUrl, '${f.base}/C');
    },
  );

  test('a failed single route preserves the active manifest and URL', () async {
    final f = await create();
    final m = f.manager;
    final url = '${f.base}/list';
    await m.importSubscription(url);
    await f.waitHome();
    final previous = m.multiRepoConfig!;
    final result = await m.importSubscriptionText(f.routes(['bad1']));
    expect(result.usable, false);
    expect(result.multiRepo!.isMultiRepo, false);
    expect(m.multiRepoConfig, same(previous));
    expect(m.storage.getMultiRepoConfig()!.toJson(), previous.toJson());
    expect(m.storage.subscriptionUrl, url);
    expect(m.sites.single.name, 'Channel0');
    expect(f.cms.calls, ['Channel0']);
  });

  test('failed refresh preserves selection, failed paste saves inactive choices and no stale URL', () async {
    final f = await create();
    final m = f.manager;
    await m.importSubscription('${f.base}/list');
    f.fail = true;
    final result = await m.refreshSubscription();
    expect(result!.usable, false);
    expect(result.warnings, isNotEmpty);
    expect(m.activeRepoDisplayName, 'Channel0');
    final paste = await m.importSubscriptionText(f.routes(['bad1', 'bad2']));
    expect(paste.usable, false);
    expect(m.repoRoutes, hasLength(2));
    expect(m.multiRepoConfig!.activeRouteIndex, -1);
    expect(m.activeRepoDisplayName, contains('尚未启用'));
    expect(m.sites.single.name, 'Channel0');
    expect(m.storage.subscriptionUrl, isEmpty);
    expect(await m.refreshSubscription(), isNull);
    await f.waitHome();
  });

  test('live-only and Android-only warehouses retain the active VOD home', () async {
    final f = await create();
    final m = f.manager;
    await m.importSubscriptionText(jsonEncode({
      'storeHouse': [
        for (final name in ['A', 'jarLive', 'placeholder', 'jarOnly'])
          {'name': name, 'url': '${f.base}/$name'},
      ],
    }));
    await f.waitHome();
    final sites = m.sites;
    final original = m.homeData;
    expect(original.items.single.title, 'HomeA');
    for (final (index, name) in [(1, 'jarLive'), (2, 'placeholder'), (3, 'jarOnly')]) {
      final result = await m.switchStoreHouse(index);
      expect(result.sites, isEmpty);
      expect(result.loadSummary, contains('已保留原有点播列表'));
      if (index != 2) expect(result.loadSummary, contains('跳过 2 个安卓 .jar 源'));
      if (index == 3) {
        expect(result.isAndroidJarOnly, isTrue);
        expect(m.liveSources.single.name, 'placeholder');
      } else {
        expect(result.loadSummary, contains('已切换 1 个直播源'));
        expect(m.liveSources.single.name, name);
        expect(m.storage.getLiveSources().single.name, name);
      }
      expect(m.sites, same(sites));
      expect(m.activeSiteKey, 'same');
      expect(m.storage.activeSiteKey, 'same');
      expect(m.storage.getSites().single.name, 'A');
      expect(m.homeData, same(original));
      expect(f.cms.calls, ['A']);
    }
  });

  test('builtin background update cannot replace newer choice, live-only stays independent', () async {
    final f = await create();
    final m = f.manager;
    final gate = Completer<SubscriptionImportResult>();
    final pending = DefaultSubscriptionBootstrap(
      defaultSubUrl: '${f.base}/builtin',
    ).refreshRemoteSilently(m, remoteFetcher: (_) => gate.future);
    await m.importSubscriptionText(config('A'));
    gate.complete(SubscriptionImportResult(sites: [site('B')]));
    expect(await pending, false);
    final rev = m.catalogRevision;
    final live = jsonEncode({
      'lives': [
        {'name': 'test', 'url': '${f.base}/live'},
      ],
    });
    await m.importSubscriptionText(live);
    final liveRev = m.liveSourcesRevision;
    await m.importSubscriptionText(live);
    expect(m.liveSourcesRevision, liveRev);
    expect(m.catalogRevision, rev);
    expect(m.sites.single.name, 'A');
    await m.importSubscriptionText(config('C'));
    expect(m.liveSources.single.name, 'test');
    await f.waitHome();
  });

  test(
    'pan filters and learned route are scoped to origin, ext and repository',
    () async {
      final client = _PanClient();
      final engine = PanSiteEngine(httpClient: client);
      final a = site('A')
          .copyWith(type: SiteType.panHtml, routeUrl: 'http://mock.example/r1');
      Future<String> year(SiteConfig s) async =>
          (await engine.fetchCategoryFilters(
            s,
            '1',
          )).singleWhere((g) => g.key == 'year').options.last.value;
      expect(await year(a), '2024');
      await engine.search(a, '电影');
      expect(client.paths.last, contains('/vodsearch/'));
      client.year = '2025';
      for (final other in [
        a.copyWith(ext: 'changed'),
        a.copyWith(routeUrl: 'http://mock.example/r2'),
        a.copyWith(apiUrl: 'http://other.example/'),
      ]) {
        expect(await year(other), '2025');
        await engine.search(other, '电影');
        expect(client.paths.last, contains('/search.html'));
      }
      expect(await year(a), '2024');
      await engine.search(a, '电影');
      expect(client.paths.last, contains('/vodsearch/'));
    },
  );

  test('manual live writes do not release busy or invalidate a pending VOD selection', () async {
    final f = await create();
    final m = f.manager;
    await m.importSubscriptionText(f.routes(['A', 'B']));
    final pending = m.switchRepoRoute(m.repoRoutes.last);
    await f.arrived.future.timeout(const Duration(seconds: 3));
    await m.addCustomLiveSource(
      LiveSourceConfig(name: 'manual', url: '${f.base}/live'),
    );
    expect(m.isSwitchingRepo, true);
    f.release.complete();
    await pending;
    await f.waitHome();
    expect(m.activeRepoDisplayName, 'B');
    expect(m.storage.getLiveSources().single.name, 'manual');
  });

  test('only superseded warehouse inspection errors are discarded', () async {
    final f = await create();
    final m = f.manager;
    await m.importSubscriptionText(
      jsonEncode({
        'storeHouse': [
          for (final name in ['A', 'B', 'C'])
            {'name': name, 'url': '${f.base}/$name'},
        ],
      }),
    );
    final slow = m.openStoreHouse(1);
    await f.arrived.future.timeout(const Duration(seconds: 3));
    await m.openStoreHouse(2);
    f.fail = true;
    f.release.complete();
    expect((await slow).directResult!.warnings, ['已切换到其他选择']);
    await expectLater(m.openStoreHouse(1), throwsA(isA<DioException>()));
    await f.waitHome();
    expect(m.activeRepoDisplayName, 'C');
    expect(m.storage.getSites().single.name, 'C');
  });

  test('late warehouse failure cannot release a newer selection or overwrite its state', () async {
    final f = await create();
    final m = f.manager;
    await m.importSubscriptionText(f.routes(['A', 'B', 'C']));
    final slow = m.switchRepoRoute(m.repoRoutes[1]);
    await f.arrived.future.timeout(const Duration(seconds: 3));
    await m.switchRepoRoute(m.repoRoutes.last);
    f.fail = true;
    f.release.complete();
    expect((await slow).usable, false);
    await f.waitHome();
    expect(m.activeRepoDisplayName, 'C');
    expect(m.homeError, isEmpty);
    expect(m.homeData.items.single.title, 'HomeC');
    expect(m.storage.getSites().single.name, 'C');
  });

  test(
    'inspection belongs to a manifest version and refresh invalidates it',
    () async {
      final f = await create();
      final m = f.manager;
      final text = jsonEncode({
        'storeHouse': [
          for (final name in ['A', 'xml'])
            {'name': name, 'url': '${f.base}/$name'},
        ],
      });
      await m.importSubscriptionText(text);
      await m.inspectStoreHouse(1);
      await m.switchStoreHouse(1);
      expect(f.gets, ['A', 'xml']);
      await m.importSubscriptionText(text);
      await m.inspectStoreHouse(1);
      expect(f.gets, ['A', 'xml', 'A', 'xml']);
      await f.waitHome();
    },
  );

  Future<_Fixture> widgetFixture(WidgetTester tester) async {
    final f = (await tester.runAsync(() async {
      final fixture = _Fixture();
      await fixture.init();
      return fixture;
    }))!;
    addTearDown(() async {
      await tester.runAsync(f.dispose);
    });
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    return f;
  }

  Future<void> dialog(WidgetTester tester, SourceManager manager) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showMultiRepoSwitcherDialog(context, sourceManager: manager),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets('an invalid warehouse index still allows browsing routes', (
    tester,
  ) async {
    final f = await widgetFixture(tester);
    await tester.runAsync(
      () => f.manager.applySubscriptionResult(
        SubscriptionImportResult(
          multiRepo: MultiRepoConfig(
            storeHouses: [StoreHouseItem(name: 'A', url: '${f.base}/A')],
            activeStoreHouseIndex: 7,
            routes: [RepoRouteItem(name: 'Route', url: '${f.base}/route')],
          ),
        ),
        updateMultiRepo: true,
      ),
    );
    await dialog(tester, f.manager);
    expect(tester.takeException(), isNull);
    expect(find.text('Route').hitTestable(), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'MultiRepoRoute_0');
    await tester.runAsync(() async {
      await tester.tap(find.text('Route'));
      await f.waitHome();
    });
    await tester.pumpAndSettle();
    expect(f.manager.multiRepoConfig!.activeStoreHouseIndex, -1);
    expect(f.manager.multiRepoConfig!.activeRouteName, 'Route');
    expect(find.byType(MultiRepoSwitcherDialog), findsNothing);
  });

  testWidgets('100 long warehouse labels focus the offscreen active URL', (
    tester,
  ) async {
    final f = await widgetFixture(tester);
    final m = f.manager;
    final houses = List.generate(
      100,
      (i) => StoreHouseItem(name: '${'超长仓名' * 8}$i', url: '${f.base}/$i'),
    );
    await tester.runAsync(
      () => m.applySubscriptionResult(
        SubscriptionImportResult(
          sites: [site('A')],
          multiRepo: MultiRepoConfig(
            storeHouses: houses,
            activeStoreHouseIndex: 99,
            activeStoreHouseUrl: houses.last.url,
            activeStoreHouseName: houses.last.name,
          ),
        ),
        updateMultiRepo: true,
        activateFirstSite: true,
      ),
    );
    await dialog(tester, m);
    expect(
      find.byKey(const ValueKey('multi_repo_storehouse_99')).hitTestable(),
      findsOneWidget,
    );
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'MultiRepoSH_99');
    expect(tester.takeException(), isNull);
  });

  for (final name in ['json', 'xml', 'B']) {
    testWidgets(
      'direct $name warehouse only fetched once even if dismissed during inspection',
      (tester) async {
        final f = await widgetFixture(tester);
        final m = f.manager;
        await tester.runAsync(() async {
          await m.importSubscriptionText(
            jsonEncode({
              'storeHouse': [
                for (final n in ['A', name]) {'name': n, 'url': '${f.base}/$n'},
              ],
            }),
          );
          await f.waitHome();
        });
        await dialog(tester, m);
        await tester.runAsync(() async {
          await tester.tap(
            find.byKey(const ValueKey('multi_repo_storehouse_1')),
          );
          if (name == 'B') {
            await f.arrived.future.timeout(const Duration(seconds: 3));
          } else {
            await f.waitHome();
          }
        });
        if (name == 'B') {
          await tester.tapAt(const Offset(4, 4));
          await tester.pump(const Duration(milliseconds: 10));
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pump();
          expect(find.byType(MultiRepoSwitcherDialog), findsNothing);
          await tester.runAsync(() async {
            f.release.complete();
            await f.waitHome();
          });
        }
        await tester.pumpAndSettle();
        expect(f.gets, ['A', name]);
        expect(f.cms.calls, hasLength(2));
        expect(m.multiRepoConfig!.activeStoreHouseName, name);
        expect(m.homeData.items.single.title, 'Home${m.sites.single.name}');
        expect(find.byType(MultiRepoSwitcherDialog), findsNothing);
      },
    );
  }

  testWidgets(
    '100 routes focus last, search resets offset, refresh failure then shrink to 3',
    (tester) async {
      final f = await widgetFixture(tester);
      final m = f.manager;
      await tester.runAsync(() async {
        await m.importSubscription('${f.base}/list');
        await m.switchRepoRoute(m.repoRoutes.last);
        await f.waitHome();
      });
      await dialog(tester, m);
      final last = find.byKey(const ValueKey('multi_repo_route_99'));
      expect(last.hitTestable(), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'MultiRepoRoute_99',
      );
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(f.gets.where((e) => e == 'Channel99'), hasLength(1));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final search = tester.widget<CupoTvTextField>(
        find.byType(CupoTvTextField),
      );
      search.controller.text = 'Channel99';
      search.onChanged!('Channel99');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('multi_repo_route_0')).hitTestable(),
        findsOneWidget,
      );
      Future<void> refresh() async {
        await tester.runAsync(() async {
          await tester.tap(
            find.byKey(const ValueKey('multi_repo_refresh_btn')),
          );
          await f.waitHome();
        });
        await tester.pumpAndSettle();
      }

      f.fail = true;
      await refresh();
      expect(find.textContaining('刷新失败'), findsOneWidget);
      expect(find.textContaining('已刷新'), findsNothing);
      expect(m.activeRepoDisplayName, 'Channel99');
      f.fail = false;
      f.count = 3;
      await refresh();
      expect(search.controller.text, isEmpty);
      expect(find.byType(CupoTvTextField), findsNothing);
      expect(find.text('Channel0'), findsOneWidget);
      expect(find.textContaining('没有匹配'), findsNothing);
    },
  );

  for (final page in ['browse', 'late', 'search', 'home']) {
    testWidgets(
      '$page isolates warehouses sharing site key, category and vod id',
      (tester) async {
        final f = await widgetFixture(tester);
        final m = f.manager;
        if (page == 'late') f.cms.oldCategory = Completer<List<VodItem>>();
        await tester.runAsync(() async {
          await m.importSubscriptionText(f.routes(['A', 'C']));
          await f.waitHome();
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: CupoTheme.build(),
            home: Scaffold(
              body: switch (page) {
                'home' => HomePage(
                  sourceManager: m,
                  onOpenDetail: (_) {},
                  onPlayItem: (_) {},
                  onResumeHistory: (_) {},
                  onGoSettings: () {},
                ),
                'search' => SearchPage(
                  sourceManager: m,
                  onOpenDetail: (_) {},
                  externalQuery: '电影',
                  forceTvMode: false,
                ),
                _ => BrowsePage(sourceManager: m, onOpenDetail: (_) {}),
              },
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        List<String> posters() => tester
            .widgetList<PosterCard>(find.byType(PosterCard))
            .map((e) => e.title)
            .toList();
        if (page == 'browse') expect(posters(), contains('BrowseA'));
        if (page == 'search') {
          expect(posters(), contains('SearchA'));
          await tester.runAsync(
            () => m.addCustomLiveSource(
              LiveSourceConfig(name: 'live', url: '${f.base}/live'),
            ),
          );
          await tester.pump();
          expect(posters(), contains('SearchA'));
        }
        if (page == 'home') {
          final gate = Completer<HomePageData>()..complete(home('Updated'));
          f.cms.queued.add(gate);
          await tester.runAsync(() => m.loadHome(forceRefresh: true));
          await tester.pump();
          expect(
            tester.widget<CinemaBackdrop>(find.byType(CinemaBackdrop)).title,
            'Updated',
          );
        }
        await tester.runAsync(() async {
          await m.switchRepoRoute(m.repoRoutes.last);
          await f.waitHome();
        });
        f.cms.oldCategory?.complete([movie('BrowseA')]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        if (page == 'search') {
          expect(posters(), isEmpty);
          expect(f.cms.searches, ['A']);
          expect(
            tester
                .widget<EditableText>(find.byType(EditableText))
                .controller
                .text,
            '电影',
          );
        } else if (page == 'home') {
          expect(
            tester.widget<CinemaBackdrop>(find.byType(CinemaBackdrop)).title,
            'HomeC',
          );
        } else {
          expect(posters(), contains('BrowseC'));
          expect(posters(), isNot(contains('BrowseA')));
          expect(f.cms.categories, ['A', 'C']);
        }
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  test('300 episode labels match public formatter and are cached across reverse pages', () {
    for (final kind in ['direct', 'late', 'mixed', '夸克', 'long']) {
      final source = PlaySource(
        name: kind,
        episodes: List.generate(
          300,
          (i) => PlayEpisode(
            name: kind == 'long'
                ? '超长的电影剧集标题与多语言字幕音轨画质说明 第$i 集 超清修复完整版'
                : '第$i 集',
            url: 'http://mock.example/$i',
            panProvider: kind == 'late' && i == 299
                ? 'quark'
                : kind == 'mixed'
                ? ['', 'uc', 'baidu'][i % 3]
                : '',
          ),
        ),
      );
      final cached = EpisodeRouteLabels(source);
      if (kind == 'long') expect(cached.hasLongNames, true);
      if (kind == 'mixed') expect(cached.requiredProviders, hasLength(2));
      if (kind == 'late') expect(cached.providers.first, isNull);
      final expected = [
        for (var i = 0; i < 300; i++)
          DetailPage.formatEpisodeChipLabel(
            source.episodes[i],
            source: source,
            index: i,
            maxLen: 160,
          ),
      ];
      expect(cached.labels, expected);
      for (var page = 0; page < 15; page++) {
        final rebuilt = EpisodeRouteLabels(source);
        expect(identical(rebuilt, cached), true);
        for (var d = 20 * page; d < 20 * (page + 1); d++) {
          expect(
            rebuilt.labels[rebuilt.originalIndex(d, true)],
            expected[299 - d],
          );
        }
      }
      expect(identical(EpisodeRouteLabels(source.copyWith()), cached), false);
    }
  });
}
