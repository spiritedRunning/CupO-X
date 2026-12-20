import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/sources/catpaw_bundle_host.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/shell/cupo_shell.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/multi_repo_switcher_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _isKeyDescendantFocused(WidgetTester tester, Key widgetKey) {
  final primary = FocusManager.instance.primaryFocus;
  if (primary == null) return false;
  final finder = find.byKey(widgetKey);
  if (finder.evaluate().isEmpty) return false;
  final targetElement = finder.evaluate().first;
  final focusContext = primary.context;
  if (focusContext == null) return false;
  var matched = identical(focusContext, targetElement);
  if (!matched) {
    focusContext.visitAncestorElements((ancestor) {
      if (identical(ancestor, targetElement)) {
        matched = true;
        return false;
      }
      return true;
    });
  }
  return matched;
}

Future<void> _sendRemoteKey(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  Duration settle = const Duration(milliseconds: 120),
}) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(settle);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TVBox Multi-Repo (1-level urls & 2-level storeHouse)', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });
    test(
      'parses 1-level urls multi-repo (relative paths, dedup, empty filter, BasicAuth mask), switches routes, persists across cold restart, and preserves selection on refresh',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('cupox_multirepo_urls_');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final baseUrl = 'http://127.0.0.1:${server.port}';

        var manifestVersion = 1;
        var manifestFetches = 0;

        server.listen((req) async {
          final path = req.uri.path;
          req.response.headers.contentType = ContentType.json;
          if (path == '/multi/index.json') {
            manifestFetches++;
            final urls = <Map<String, dynamic>>[
              {'name': '主线A', 'url': './routes/line_a.json'},
              // Duplicate URL should be deduplicated
              {'name': '主线A重复', 'url': '$baseUrl/multi/routes/line_a.json'},
              // Empty / invalid URL should be skipped
              {'name': '空线路', 'url': '   '},
              {'name': '非法协议', 'url': 'ftp://invalid.local/a.json'},
              // Relative URL with Basic Auth credentials in fallback name test
              {
                'name': '极速线B',
                'url': 'http://demo:topsecret@127.0.0.1:${server.port}/multi/routes/line_b.json',
              },
              if (manifestVersion >= 2)
                {'name': '新增线C', 'url': './routes/line_c.json'},
            ];
            req.response.write(jsonEncode({'urls': urls}));
          } else if (path == '/multi/routes/line_a.json') {
            req.response.write(
              jsonEncode({
                'sites': [
                  {
                    'key': 'cms_a1',
                    'name': '线路A影院',
                    'type': 1,
                    'api': '$baseUrl/api/a1/provide/vod/',
                  },
                ],
                'lives': [
                  {'name': 'A线直播', 'url': '$baseUrl/live/a.m3u'},
                ],
              }),
            );
          } else if (path == '/multi/routes/line_b.json') {
            req.response.write(
              jsonEncode({
                'sites': [
                  {
                    'key': 'cms_b1',
                    'name': manifestVersion >= 2 ? '线路B影院v2' : '线路B影院',
                    'type': 1,
                    'api': '$baseUrl/api/b1/provide/vod/',
                  },
                  {
                    'key': 'cms_b2',
                    'name': '线路B备用站',
                    'type': 1,
                    'api': '$baseUrl/api/b2/provide/vod/',
                  },
                ],
              }),
            );
          } else if (path == '/multi/routes/line_c.json') {
            req.response.write(
              jsonEncode({
                'sites': [
                  {
                    'key': 'cms_c1',
                    'name': '线路C影院',
                    'type': 1,
                    'api': '$baseUrl/api/c1/provide/vod/',
                  },
                ],
              }),
            );
          } else {
            req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });

        final storage1 = StorageService(supportDirectory: tempDir);
        await storage1.init();
        final manager1 = SourceManager(storage: storage1);
        await manager1.init();

        SourceManager? manager2;
        try {
          // 1. Initial import loads route 0 and deduplicates/filters cleanly
          final res = await manager1.importSubscription('$baseUrl/multi/index.json');
          expect(manager1.isMultiRepo, isTrue);
          expect(res.multiRepo, isNotNull);
          expect(res.multiRepo!.routes, hasLength(2));
          expect(res.multiRepo!.activeRouteIndex, 0);
          expect(res.multiRepo!.activeRouteName, '主线A');
          expect(
            res.multiRepo!.routes[0].url,
            '$baseUrl/multi/routes/line_a.json',
          );
          expect(manager1.sites.map((s) => s.key), ['cms_a1']);
          expect(manager1.liveSources, hasLength(1));

          // 2. Switch to route 1 ("极速线B")
          final switched = await manager1.switchRepoRoute(
            manager1.repoRoutes[1],
            routeIndex: 1,
          );
          expect(switched.sites, hasLength(2));
          expect(manager1.sites.map((s) => s.key), ['cms_b1', 'cms_b2']);
          expect(manager1.multiRepoConfig!.activeRouteIndex, 1);
          expect(manager1.multiRepoConfig!.activeRouteName, '极速线B');
          expect(manager1.activeSite?.key, 'cms_b1');

          // 3. Cold restart restores full multi-repo state & active route
          manager1.dispose();
          final storage2 = StorageService(supportDirectory: tempDir);
          await storage2.init();
          manager2 = SourceManager(storage: storage2);
          await manager2.init();

          expect(manager2.isMultiRepo, isTrue);
          expect(manager2.repoRoutes, hasLength(2));
          expect(manager2.multiRepoConfig!.activeRouteIndex, 1);
          expect(manager2.multiRepoConfig!.activeRouteName, '极速线B');
          expect(manager2.sites.map((s) => s.key), ['cms_b1', 'cms_b2']);

          // 4. Refresh re-fetches outer manifest (now 3 routes!) and preserves "极速线B"
          manifestVersion = 2;
          final beforeFetches = manifestFetches;
          final refreshed = await manager2.refreshSubscription();
          expect(refreshed, isNotNull);
          expect(manifestFetches, greaterThan(beforeFetches));
          expect(manager2.repoRoutes, hasLength(3));
          expect(manager2.multiRepoConfig!.activeRouteName, '极速线B');
          expect(manager2.multiRepoConfig!.activeRouteIndex, 1);
          expect(manager2.sites.first.name, '线路B影院v2');

          // Verify Basic Auth masking in offline fallback route names
          final maskedManifest = SubscriptionLoader.tryParseMultiRepoManifest(
            jsonEncode({
              'urls': [
                {'url': 'https://alice:hunter2@mock.invalid/sub1.json'},
                {'url': 'https://bob:pw999@mock.invalid/sub2.json'},
              ],
            }),
          );
          expect(maskedManifest, isNotNull);
          expect(maskedManifest!.routes, hasLength(2));
          expect(maskedManifest.routes[0].name, isNot(contains('hunter2')));
          expect(maskedManifest.routes[0].name, contains('***'));
        } finally {
          manager2?.dispose();
          await server.close(force: true);
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        }
      },
    );

    test(
      'parses 2-level storeHouse multi-repo, inspects second warehouse, switches route, and persists across restart',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('cupox_multirepo_sh_');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final baseUrl = 'http://127.0.0.1:${server.port}';

        server.listen((req) async {
          req.response.headers.contentType = ContentType.json;
          switch (req.uri.path) {
            case '/dc/store.json':
              req.response.write(
                jsonEncode({
                  'storeHouse': [
                    {'sourceName': '主仓', 'sourceUrl': './sh_main.json'},
                    {'sourceName': '主仓重复', 'sourceUrl': '$baseUrl/dc/sh_main.json'},
                    {'sourceName': '空仓', 'sourceUrl': ''},
                    {'sourceName': '备仓', 'sourceUrl': './sh_backup.json'},
                    {'sourceName': '直连仓', 'sourceUrl': './direct_repo.json'},
                  ],
                }),
              );
            case '/dc/sh_main.json':
              req.response.write(
                jsonEncode({
                  'urls': [
                    {'name': '主仓线1', 'url': './sites_m1.json'},
                    {'name': '主仓线2', 'url': './sites_m2.json'},
                  ],
                }),
              );
            case '/dc/sh_backup.json':
              req.response.write(
                jsonEncode({
                  'urls': [
                    {'name': '备仓线1', 'url': './sites_b1.json'},
                    {'name': '备仓线2', 'url': './sites_b2.json'},
                  ],
                }),
              );
            case '/dc/sites_m1.json':
              req.response.write(
                jsonEncode({
                  'sites': [
                    {
                      'key': 'm1_site',
                      'name': '主仓一站',
                      'type': 1,
                      'api': '$baseUrl/api/m1/provide/vod/',
                    },
                  ],
                }),
              );
            case '/dc/sites_b2.json':
              req.response.write(
                jsonEncode({
                  'sites': [
                    {
                      'key': 'b2_site',
                      'name': '备仓二站',
                      'type': 1,
                      'api': '$baseUrl/api/b2/provide/vod/',
                    },
                  ],
                }),
              );
            case '/dc/direct_repo.json':
              req.response.write(
                jsonEncode({
                  'sites': [
                    {
                      'key': 'direct_site',
                      'name': '直连单仓站',
                      'type': 1,
                      'api': '$baseUrl/api/direct/provide/vod/',
                    },
                  ],
                }),
              );
            default:
              req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });

        final storage1 = StorageService(supportDirectory: tempDir);
        await storage1.init();
        final manager1 = SourceManager(storage: storage1);
        await manager1.init();

        SourceManager? manager2;
        try {
          await manager1.importSubscription('$baseUrl/dc/store.json');
          expect(manager1.isMultiRepo, isTrue);
          expect(manager1.storeHouses, hasLength(3));
          expect(manager1.storeHouses.map((e) => e.name), ['主仓', '备仓', '直连仓']);
          expect(manager1.multiRepoConfig!.activeStoreHouseIndex, 0);
          expect(manager1.multiRepoConfig!.activeStoreHouseName, '主仓');
          expect(manager1.repoRoutes, hasLength(2));
          expect(manager1.multiRepoConfig!.activeRouteName, '主仓线1');
          expect(manager1.activeRepoDisplayName, '主仓 · 主仓线1');
          expect(manager1.sites.single.key, 'm1_site');

          // Inspect 2nd warehouse ("备仓") without mutating active sites yet
          final inspected = await manager1.inspectStoreHouse(1);
          expect(inspected.hasRoutes, isTrue);
          expect(inspected.routes.map((e) => e.name), ['备仓线1', '备仓线2']);
          expect(manager1.sites.single.key, 'm1_site');

          // Switch into 备仓 -> 备仓线2
          await manager1.switchRepoRoute(
            inspected.routes[1],
            routeIndex: 1,
            storeHouse: manager1.storeHouses[1],
            storeHouseIndex: 1,
            routesOverride: inspected.routes,
          );
          expect(manager1.multiRepoConfig!.activeStoreHouseIndex, 1);
          expect(manager1.multiRepoConfig!.activeStoreHouseName, '备仓');
          expect(manager1.multiRepoConfig!.activeRouteIndex, 1);
          expect(manager1.multiRepoConfig!.activeRouteName, '备仓线2');
          expect(manager1.sites.single.key, 'b2_site');

          // Cold restart keeps both storeHouse and nested routes intact
          manager1.dispose();
          final storage2 = StorageService(supportDirectory: tempDir);
          await storage2.init();
          manager2 = SourceManager(storage: storage2);
          await manager2.init();
          expect(manager2.storeHouses, hasLength(3));
          expect(manager2.multiRepoConfig!.activeStoreHouseName, '备仓');
          expect(manager2.multiRepoConfig!.activeRouteName, '备仓线2');
          expect(manager2.sites.single.key, 'b2_site');

          // Switch to direct single-repo warehouse ("直连仓")
          final directSwitched = await manager2.switchStoreHouse(2);
          expect(directSwitched.sites.single.key, 'direct_site');
          expect(manager2.multiRepoConfig!.activeStoreHouseIndex, 2);
          expect(manager2.multiRepoConfig!.activeStoreHouseName, '直连仓');
          expect(manager2.isMultiRepo, isTrue);
        } finally {
          manager2?.dispose();
          await server.close(force: true);
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        }
      },
    );

    test(
      'preserves multi-repo list on first-route failure or Android .jar-only routes and returns friendly Chinese guidance (including LAN push)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('cupox_multirepo_jar_');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final baseUrl = 'http://127.0.0.1:${server.port}';

        server.listen((req) async {
          req.response.headers.contentType = ContentType.json;
          switch (req.uri.path) {
            case '/fallback/index.json':
              req.response.write(
                jsonEncode({
                  'urls': [
                    {'name': '故障线1', 'url': './broken.json'},
                    {'name': '纯JAR线2', 'url': './jar_only.json'},
                    {'name': '可用线3', 'url': './good.json'},
                  ],
                }),
              );
            case '/alljar/index.json':
              req.response.write(
                jsonEncode({
                  'urls': [
                    {'name': '纯JAR甲', 'url': '/fallback/jar_only.json'},
                    {'name': '纯JAR乙', 'url': '/fallback/jar_only_2.json'},
                  ],
                }),
              );
            case '/fallback/broken.json':
              req.response.statusCode = HttpStatus.internalServerError;
              req.response.write('internal error');
            case '/fallback/jar_only.json':
            case '/fallback/jar_only_2.json':
              req.response.write(
                jsonEncode({
                  'sites': [
                    {
                      'key': 'csp_demo',
                      'name': '安卓专用源',
                      'type': 3,
                      'api': 'csp_DemoJar',
                      'jar': './spider.jar',
                    },
                  ],
                }),
              );
            case '/fallback/good.json':
              req.response.write(
                jsonEncode({
                  'sites': [
                    {
                      'key': 'good_cms',
                      'name': '跨平台影院',
                      'type': 1,
                      'api': '$baseUrl/api/good/provide/vod/',
                    },
                  ],
                }),
              );
            default:
              req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });

        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        final manager = SourceManager(storage: storage);
        await manager.init();

        try {
          // 1. Route 1 fails (500) + Route 2 is .jar-only -> falls back to Route 3
          //    while preserving ALL 3 routes in multiRepoConfig!
          final res =
              await manager.importSubscription('$baseUrl/fallback/index.json');
          expect(manager.isMultiRepo, isTrue);
          expect(manager.repoRoutes, hasLength(3));
          expect(res.sites.single.key, 'good_cms');
          expect(manager.multiRepoConfig!.activeRouteIndex, 2);
          expect(manager.multiRepoConfig!.activeRouteName, '可用线3');

          // 2. Switching explicitly to .jar-only Route 2 keeps multi-repo list
          //    and working sites intact, returning the exact friendly Chinese hint.
          final jarSwitch = await manager.switchRepoRoute(
            manager.repoRoutes[1],
            routeIndex: 1,
          );
          expect(jarSwitch.sites, isEmpty);
          expect(jarSwitch.isAndroidJarOnly, isTrue);
          expect(jarSwitch.skippedJarCount, 1);
          expect(
            jarSwitch.warnings,
            contains(SubscriptionLoader.kAndroidJarOnlyMessage),
          );
          expect(manager.isMultiRepo, isTrue);
          expect(manager.repoRoutes, hasLength(3));
          expect(manager.sites.single.key, 'good_cms');

          // 3. Importing an all-.jar multi-repo via LAN push still persists the
          //    full multi-repo list and replies ok with clear Chinese guidance.
          final pushRes = await LanPushServer.applyPayloadToSourceManager(
            manager,
            LanPushPayload(
              type: LanPushType.subscriptionUrl,
              value: '$baseUrl/alljar/index.json',
            ),
          );
          expect(pushRes.ok, isTrue);
          expect(
            pushRes.message,
            contains(SubscriptionLoader.kAndroidJarOnlyMessage),
          );
          expect(manager.isMultiRepo, isTrue);
          expect(manager.repoRoutes, hasLength(2));
        } finally {
          manager.dispose();
          await server.close(force: true);
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        }
      },
    );

    test(
      'switching away from CatPawNode index.js.md5 route cleanly stops old CatPawBundleHost process',
      () async {
        final hasNode = await CatPawBundleHost().hasNodeRuntime();
        if (!hasNode) return;

        SharedPreferences.setMockInitialValues({});
        final supportDir =
            Directory.systemTemp.createTempSync('cupox_mr_catpaw_sup_');
        final cacheDir =
            Directory.systemTemp.createTempSync('cupox_mr_catpaw_cache_');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final baseUrl = 'http://127.0.0.1:${server.port}';

        const bundleJs = r'''
'use strict';
module.exports = {
  async start() {
    const srv = globalThis.catServerFactory((req, res) => {
      res.setHeader('Content-Type', 'application/json; charset=utf-8');
      if (req.method === 'GET' && req.url === '/config') {
        res.end(JSON.stringify({
          video: {
            sites: [
              { key: 'bundle_vod', name: '聚合猫源站', type: 3, api: '/spider/bundle_vod/3' }
            ]
          }
        }));
        return;
      }
      res.statusCode = 404;
      res.end('{}');
    });
    await new Promise((resolve) => srv.listen(8888, '127.0.0.1', resolve));
    return srv;
  }
};
''';

        server.listen((req) async {
          switch (req.uri.path) {
            case '/mr/index.json':
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'urls': [
                    {'name': '猫源聚合仓', 'url': './bundle/index.js.md5'},
                    {'name': '普通CMS仓', 'url': './cms.json'},
                  ],
                }),
              );
            case '/mr/bundle/index.js.md5':
              req.response.write('abcdef1234567890abcdef1234567890');
            case '/mr/bundle/index.js':
              req.response.headers.contentType =
                  ContentType('application', 'javascript', charset: 'utf-8');
              req.response.write(bundleJs);
            case '/mr/cms.json':
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                jsonEncode({
                  'sites': [
                    {
                      'key': 'plain_cms',
                      'name': '纯CMS站',
                      'type': 1,
                      'api': '$baseUrl/api/cms/provide/vod/',
                    },
                  ],
                }),
              );
            default:
              req.response.statusCode = HttpStatus.notFound;
          }
          await req.response.close();
        });

        final host = CatPawBundleHost(cacheRoot: cacheDir);
        final storage = StorageService(supportDirectory: supportDir);
        await storage.init();
        final manager = SourceManager(
          storage: storage,
          subscriptionLoader: SubscriptionLoader(
            catPawHost: host,
            isMobilePlatform: false,
          ),
          catvodJsEngine: CatVodJsEngine(
            runtimeMode: CatVodJsRuntimeMode.hostProcess,
            catPawHost: host,
          ),
        );
        await manager.init();

        try {
          await manager.importSubscription('$baseUrl/mr/index.json');
          expect(manager.sites.single.key, 'bundle_vod');
          expect(host.activeBundleKeys, hasLength(1));

          // Switch to plain CMS route -> old CatPawBundleHost MUST be stopped!
          await manager.switchRepoRoute(manager.repoRoutes[1], routeIndex: 1);
          expect(manager.sites.single.key, 'plain_cms');
          expect(host.activeBundleKeys, isEmpty);
        } finally {
          manager.dispose();
          await host.dispose();
          await server.close(force: true);
          for (final d in [supportDir, cacheDir]) {
            if (d.existsSync()) d.deleteSync(recursive: true);
          }
        }
      },
    );
  });

  group('Multi-Repo Five-Platform & TV 960x540 Switcher UI', () {
    testWidgets(
      'single-repo mode renders zero multi-repo UI clutter on Settings and Mobile shell',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('cupox_single_repo_ui_');
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final storage = StorageService(supportDirectory: tempDir);
        await tester.runAsync(() => storage.init());
        final manager = SourceManager(storage: storage);
        await tester.runAsync(() => manager.init());

        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: CupoTheme.build(),
            home: CupoShell(sourceManager: manager),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          find.byKey(const ValueKey('mobile_quick_switch_repo_btn')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('home_quick_switch_repo_btn')),
          findsNothing,
        );

        await tester.tap(find.text('设置'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.byKey(const ValueKey('settings_multi_repo_card')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TV 960x540 MultiRepoSwitcherDialog: auto-focuses active route, D-Pad navigates & switches routes, shows .jar warning without dropping list, Escape closes with 0 overflow',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('cupox_tv_multirepo_ui_');
        addTearDown(() => tempDir.deleteSync(recursive: true));

        late HttpServer server;
        late String baseUrl;
        final prevOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = prevOverrides);

        await tester.runAsync(() async {
          server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          baseUrl = 'http://127.0.0.1:${server.port}';
          server.listen((req) async {
            req.response.headers.contentType = ContentType.json;
            switch (req.uri.path) {
              case '/tv/store.json':
                req.response.write(
                  jsonEncode({
                    'storeHouse': [
                      {'sourceName': '影视主仓', 'sourceUrl': './sh1.json'},
                      {'sourceName': '备用仓库', 'sourceUrl': './sh2.json'},
                    ],
                  }),
                );
              case '/tv/sh1.json':
                req.response.write(
                  jsonEncode({
                    'urls': [
                      {'name': '默认线A', 'url': './r_a.json'},
                      {'name': '纯JAR线B', 'url': './r_jar.json'},
                      {'name': '极速线C', 'url': './r_c.json'},
                      {'name': '测试线D', 'url': './r_c.json?d=1'},
                      {'name': '测试线E', 'url': './r_c.json?e=1'},
                      {'name': '测试线F', 'url': './r_c.json?f=1'},
                    ],
                  }),
                );
              case '/tv/sh2.json':
                req.response.write(
                  jsonEncode({
                    'urls': [
                      {'name': '备仓极速1', 'url': './r_c.json?sh2=1'},
                    ],
                  }),
                );
              case '/tv/r_a.json':
                req.response.write(
                  jsonEncode({
                    'sites': [
                      {
                        'key': 'tv_site_a',
                        'name': '主线A影院',
                        'type': 1,
                        'api': '$baseUrl/api/a/provide/vod/',
                      },
                    ],
                  }),
                );
              case '/tv/r_jar.json':
                req.response.write(
                  jsonEncode({
                    'sites': [
                      {
                        'key': 'csp_only',
                        'name': '安卓JAR站',
                        'type': 3,
                        'api': 'csp_OnlyJar',
                      },
                    ],
                  }),
                );
              case '/tv/r_c.json':
                req.response.write(
                  jsonEncode({
                    'sites': [
                      {
                        'key': 'tv_site_c',
                        'name': '极速C影院',
                        'type': 1,
                        'api': '$baseUrl/api/c/provide/vod/',
                      },
                    ],
                  }),
                );
              default:
                req.response.statusCode = HttpStatus.notFound;
            }
            await req.response.close();
          });
        });
        addTearDown(() async {
          await tester.runAsync(() => server.close(force: true));
        });

        final storage = StorageService(supportDirectory: tempDir);
        final manager = SourceManager(storage: storage);
        await tester.runAsync(() async {
          await storage.init();
          await manager.init();
          await manager.importSubscription('$baseUrl/tv/store.json');
        });
        addTearDown(manager.dispose);

        // True Android TV 960x540 viewport
        tester.view.physicalSize = const Size(960, 540);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: CupoTheme.build(),
            home: Scaffold(
              body: SettingsPage(sourceManager: manager),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // Settings shows multi-repo card with current route and switch CTA
        expect(
          find.byKey(const ValueKey('settings_multi_repo_card')),
          findsOneWidget,
        );
        expect(find.textContaining('影视主仓 · 默认线A'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('settings_switch_repo_btn')),
          findsOneWidget,
        );

        // Open multi-repo switcher dialog
        await tester.ensureVisible(
          find.byKey(const ValueKey('settings_switch_repo_btn')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('settings_switch_repo_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          find.byKey(const ValueKey('multi_repo_switcher_dialog')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('multi_repo_storehouse_0')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('multi_repo_storehouse_1')),
          findsOneWidget,
        );
        // Auto-focused on currently active route 0 ("默认线A")
        expect(
          _isKeyDescendantFocused(tester, const ValueKey('multi_repo_route_0')),
          isTrue,
        );

        // D-Pad down -> focuses route 1 ("纯JAR线B"), press Select -> shows clear Chinese hint
        await _sendRemoteKey(tester, LogicalKeyboardKey.arrowDown);
        expect(
          _isKeyDescendantFocused(tester, const ValueKey('multi_repo_route_1')),
          isTrue,
        );
        await tester.runAsync(() async {
          await tester.sendKeyEvent(LogicalKeyboardKey.select);
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          find.textContaining(SubscriptionLoader.kAndroidJarOnlyMessage),
          findsOneWidget,
        );
        // Multi-repo list stays completely intact!
        expect(manager.repoRoutes, hasLength(6));
        expect(
          find.byKey(const ValueKey('multi_repo_switcher_dialog')),
          findsOneWidget,
        );

        // D-Pad down -> focuses route 2 ("极速线C"), press Enter -> switches & closes dialog!
        await _sendRemoteKey(tester, LogicalKeyboardKey.arrowDown);
        expect(
          _isKeyDescendantFocused(tester, const ValueKey('multi_repo_route_2')),
          isTrue,
        );
        await tester.runAsync(() async {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          find.byKey(const ValueKey('multi_repo_switcher_dialog')),
          findsNothing,
        );
        expect(manager.multiRepoConfig!.activeRouteName, '极速线C');
        expect(manager.sites.single.key, 'tv_site_c');

        // Re-open dialog -> auto-focuses route 2; tap storeHouse 1 ("备用仓库") to expand its routes, then Escape closes cleanly
        await tester.tap(find.byKey(const ValueKey('settings_switch_repo_btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          find.byKey(const ValueKey('multi_repo_switcher_dialog')),
          findsOneWidget,
        );
        expect(
          _isKeyDescendantFocused(tester, const ValueKey('multi_repo_route_2')),
          isTrue,
        );
        await tester.runAsync(() async {
          await tester.tap(find.byKey(const ValueKey('multi_repo_storehouse_1')));
          await Future<void>.delayed(const Duration(milliseconds: 120));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('备仓极速1'), findsOneWidget);
        await _sendRemoteKey(
          tester,
          LogicalKeyboardKey.escape,
          settle: const Duration(milliseconds: 250),
        );
        expect(
          find.byKey(const ValueKey('multi_repo_switcher_dialog')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Mobile 390x844 CupoShell shows compact "换仓" quick button in multi-repo mode with zero overflow',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        final tempDir =
            Directory.systemTemp.createTempSync('cupox_mobile_mr_ui_');
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final storage = StorageService(supportDirectory: tempDir);
        await tester.runAsync(() async {
          await storage.init();
          await storage.saveMultiRepoConfig(
            const MultiRepoConfig(
              rootUrl: 'https://mock.invalid/multi.json',
              routes: [
                RepoRouteItem(name: '线路甲', url: 'https://mock.invalid/r1.json'),
                RepoRouteItem(name: '线路乙', url: 'https://mock.invalid/r2.json'),
              ],
              activeRouteIndex: 0,
              activeRouteName: '线路甲',
              activeRouteUrl: 'https://mock.invalid/r1.json',
            ),
          );
        });
        final manager = SourceManager(storage: storage);
        await tester.runAsync(() => manager.init());
        addTearDown(manager.dispose);

        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: CupoTheme.build(),
            home: CupoShell(sourceManager: manager),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          find.byKey(const ValueKey('mobile_quick_switch_repo_btn')),
          findsOneWidget,
        );
        expect(find.text('换仓'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('mobile_quick_switch_repo_btn')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(MultiRepoSwitcherDialog), findsOneWidget);
        expect(find.text('线路甲'), findsOneWidget);
        expect(find.text('线路乙'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
