import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/live_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/update/update_service.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo;
import 'package:cupo_x/ui/pages/browse_page.dart';
import 'package:cupo_x/ui/pages/live_page.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/pages/search_page.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/shell/cupo_shell.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/player_touch_gesture_layer.dart';
import 'package:cupo_x/ui/widgets/poster_card.dart';
import 'package:cupo_x/ui/widgets/tv_focusable.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Loopback extends HttpOverrides {}

class _SearchDns extends DohResolver {
  final lookups = <String>[];
  int binds = 0;

  @override
  Future<List<String>> resolveA(String host,
      {bool forceRefresh = false}) async {
    lookups.add(host);
    return host == 'first.invalid' ? ['192.0.2.1', '192.0.2.2'] : ['192.0.2.3'];
  }

  @override
  Future<InternetAddress?> pickPreferredPhysicalIpv4({
    bool forceRefresh = false,
  }) async {
    binds++;
    return InternetAddress.loopbackIPv4;
  }
}

final class _SearchSockets extends IOOverrides {
  final attempts = <(String, bool)>[];

  @override
  Future<ConnectionTask<Socket>> socketStartConnect(dynamic host, int port,
      {dynamic sourceAddress, int sourcePort = 0}) async {
    attempts.add((host.toString(), sourceAddress != null));
    if (sourceAddress != null || host == '192.0.2.1') {
      throw const SocketException('simulated bind or edge failure');
    }
    return super.socketStartConnect(InternetAddress.loopbackIPv4, port);
  }
}

class _History extends StorageService {
  _History(Directory dir) : super(supportDirectory: dir);
  final saved = <WatchHistoryItem>[];

  @override
  Future<void> upsertWatchHistory(WatchHistoryItem item) {
    saved.add(item);
    return super.upsertWatchHistory(item);
  }
}

class _Catalog extends CmsSourceEngine {
  int requests = 0;
  @override
  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    requests++;
    return [];
  }
}

class _Live extends LiveEngine {
  int requests = 0;
  @override
  Future<List<LiveGroup>> fetchFromUrl(String url) async {
    requests++;
    return [];
  }
}

class _Images extends ImageProvider<_Images> {
  _Images(this.image);
  final ui.Image image;
  int loads = 0;

  @override
  Future<_Images> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_Images key, ImageDecoderCallback decode) {
    loads++;
    return OneFrameImageStreamCompleter(
      Future.value(ImageInfo(image: image.clone())),
    );
  }
}

class _HeldRequests implements HttpClientAdapter {
  final started = Completer<void>();
  final aborted = Completer<void>();
  int calls = 0;
  final cancelled = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    if (!started.isCompleted) started.complete();
    final query = options.uri.queryParameters['wd'];
    if (query == '新片') {
      return ResponseBody.fromString(
          '{"list":[{"vod_id":"2","vod_name":"新片"}]}', 200);
    }
    await cancelFuture!;
    cancelled.add(query ?? '');
    if (!aborted.isCompleted) aborted.complete();
    return ResponseBody.fromString(
        '{"list":[{"vod_id":"1","vod_name":"过期"}]}', 200);
  }

  @override
  void close({bool force = false}) {}
}

const _video = VodItem(
  id: 'a',
  siteKey: 'test',
  siteName: '测试站',
  title: '样片',
  playSources: [
    PlaySource(
      name: '直链',
      episodes: [
        PlayEpisode(name: '第一集', url: 'http://127.0.0.1/1.mp4'),
        PlayEpisode(name: '第二集', url: 'http://127.0.0.1/2.mp4'),
      ],
    ),
  ],
);

SiteConfig _site(String name, String url, {SiteType type = SiteType.cmsJson}) =>
    SiteConfig(key: name, name: name, type: type, apiUrl: url);

Future<_History> _storage(WidgetTester tester) async {
  SharedPreferences.setMockInitialValues({});
  final dir = Directory.systemTemp.createTempSync('cupox_batch2_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final storage = _History(dir);
  await tester.runAsync(() async {
    await storage.init();
    await storage.setDoubanScrapeEnabled(false);
    await storage.setLiveAutoPlayOnEnter(false);
  });
  return storage;
}

Map<Type, int> _countBuilds() {
  final counts = <Type, int>{};
  final old = debugOnRebuildDirtyWidget;
  debugOnRebuildDirtyWidget = (element, built) {
    final type = element.widget.runtimeType;
    if (type == PlayerPage || type == SettingsPage || type == CupoShell) {
      counts[type] = (counts[type] ?? 0) + 1;
    }
  };
  addTearDown(() => debugOnRebuildDirtyWidget = old);
  return counts;
}

Future<State<PlayerPage>> _open(
  WidgetTester tester,
  StorageService storage,
) async {
  const channel = MethodChannel('com.cupox.player/native_edr_channel');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  final manager = SourceManager(storage: storage);
  addTearDown(manager.dispose);
  tester.view.physicalSize = const Size(1200, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: CupoTheme.build(),
      home: PlayerPage.vod(
        sourceManager: manager,
        vod: _video,
        testDisableNativePlayer: true,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  return tester.state(find.byType(PlayerPage));
}

void main() {
  for (final limit in [1, 2]) {
    test(
      'aggregate shares $limit slots across all three site groups',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final manager = SourceManager(storage: StorageService());
        addTearDown(manager.dispose);
        var active = 0;
        var peak = 0;
        final started = <String>[];
        server.listen((request) async {
          started.add(request.uri.path);
          active++;
          if (active > peak) peak = active;
          await Future<void>.delayed(const Duration(milliseconds: 25));
          request.response.write('{"list":[{"vod_id":"1","vod_name":"样片"}]}');
          active--;
          await request.response.close();
        });
        final sites = [
          for (final key in ['wogg1', 'wogg2', '网盘1', '网盘2', 'cms1', 'cms2'])
            _site(key, 'http://127.0.0.1:${server.port}/$key'),
        ];
        final chunks = await HttpOverrides.runWithHttpOverrides(
            () => manager
                .aggregateSearch('样片', concurrency: limit, sitesOverride: sites)
                .toList(),
            _Loopback());
        expect(peak, limit);
        expect(started, hasLength(6));
        expect(started.take(2), containsAll(['/wogg1', '/cms1']));
        expect(chunks.where((c) => c.completed), hasLength(1));
        expect(chunks.expand((c) => c.items), hasLength(6));
      },
    );
  }

  test('CMS fallback uses the compatibility UA and skips binding literal IPs',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final dns = _SearchDns();
    final client = cupo.HttpClient(dohResolver: dns);
    final userAgents = <String?>[];
    server.listen((request) async {
      userAgents.add(request.headers.value('user-agent'));
      if (userAgents.length == 1) {
        request.response.statusCode = 403;
      } else {
        request.response.write('{"list":[{"vod_id":"1","vod_name":"样片"}]}');
      }
      await request.response.close();
    });
    final manager =
        SourceManager(storage: StorageService(), httpClient: client);
    addTearDown(manager.dispose);
    final results = await HttpOverrides.runWithHttpOverrides(
        () => manager.aggregateSearch('样片', sitesOverride: [
              _site('cms', 'http://127.0.0.1:${server.port}/search'),
            ]).toList(),
        _Loopback());
    expect(results.first.items.single.title, '样片');
    expect(userAgents,
        [cupo.HttpClient.desktopUserAgent, DohResolver.compatUserAgent]);
    expect(dns.lookups, isEmpty);
    expect(dns.binds, 0);
  });

  test('search retries unbound and next IP, re-resolves redirected host',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final dns = _SearchDns();
    final sockets = _SearchSockets();
    final client = cupo.HttpClient(dohResolver: dns);
    final sensitive = <bool>[];
    server.listen((request) async {
      sensitive.add(['authorization', 'proxy-authorization', 'cookie']
          .any((name) => request.headers[name] != null));
      if (request.uri.path == '/start') {
        request.response.statusCode = 307;
        request.response.headers
            .set('location', 'http://second.invalid:${server.port}/end');
      } else {
        request.response.write(request.headers.value('user-agent'));
      }
      await request.response.close();
    });
    final result = await IOOverrides.runWithIOOverrides(
        () => HttpOverrides.runWithHttpOverrides(
              () => cupo.SearchRequest().run(() => client.getTextWithDohBypass(
                    'http://first.invalid:${server.port}/start',
                    forceBypass: true,
                    headers: const {
                      'user-agent': 'offline-test',
                      'Authorization': 'synthetic',
                      'Proxy-Authorization': 'synthetic',
                      'Cookie': 'synthetic',
                    },
                  )),
              _Loopback(),
            ),
        sockets);
    expect(result, 'offline-test');
    expect(dns.lookups, ['first.invalid', 'second.invalid']);
    expect(sockets.attempts, [
      for (final ip in ['192.0.2.1', '192.0.2.2', '192.0.2.3']) ...[
        (ip, true),
        (ip, false),
      ],
    ]);
    expect(sensitive, [true, false]);
  });

  for (final type in [SiteType.panHtml, SiteType.cmsJson]) {
    test(
      'cancel $type aborts transport without a fallback or stale chunk',
      () async {
        final adapter = _HeldRequests();
        final dio = Dio()..httpClientAdapter = adapter;
        final manager = SourceManager(
          storage: StorageService(),
          httpClient: cupo.HttpClient(dio: dio),
        );
        addTearDown(manager.dispose);
        final results = <SearchChunk>[];
        final sub = manager.aggregateSearch(
          '测试',
          concurrency: 1,
          sitesOverride: [
            _site('wogg', 'http://127.0.0.1/', type: type),
            _site('cms', 'http://127.0.0.1/other'),
          ],
        ).listen(results.add);
        await adapter.started.future.timeout(const Duration(seconds: 1));
        await sub.cancel();
        await adapter.aborted.future.timeout(const Duration(seconds: 1));
        await Future<void>.delayed(Duration.zero);
        expect(adapter.calls, 1);
        expect(results, isEmpty);
      },
    );
  }

  testWidgets('replacing, clearing and changing catalog cancel the old query',
      (tester) async {
    final storage = await _storage(tester);
    final adapter = _HeldRequests();
    final manager = SourceManager(
        storage: storage,
        httpClient: cupo.HttpClient(dio: Dio()..httpClientAdapter = adapter));
    addTearDown(manager.dispose);
    await tester.runAsync(() async {
      await storage.saveSites([_site('cms', 'http://127.0.0.1/search')]);
      await manager.init();
    });
    Future<void> search(String query, int nonce) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SearchPage(
        sourceManager: manager,
        onOpenDetail: (_) {},
        externalQuery: query,
        externalQueryNonce: nonce,
      ))));
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump();
    }

    await search('旧片', 1);
    expect(adapter.calls, 1);
    await search('新片', 2);
    expect(adapter.cancelled, ['旧片']);
    expect(tester.widget<PosterCard>(find.byType(PosterCard)).title, '新片');
    await search('清词', 3);
    await tester.tap(find.byType(CupoTvTextField));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump(const Duration(milliseconds: 10));
    expect(adapter.cancelled, ['旧片', '清词']);
    await search('切仓', 4);
    await tester.runAsync(manager.clearSubscription);
    await tester.pump();
    expect(adapter.cancelled, ['旧片', '清词', '切仓']);
    expect(adapter.calls, 4);
    expect(find.byType(PosterCard), findsNothing);
  });

  test(
    'poster index backfills earlier sites and replaces a broken shared URL',
    () {
      final index = SearchPosterIndex();
      const a = 'http://127.0.0.1/a.jpg';
      const b = 'http://127.0.0.1/b.jpg';
      final earlier = index.add([_video.copyWith(title: '样片 4K')]);
      expect(index.missing, hasLength(1));
      final donor = index.add([_video.copyWith(posterUrl: a)]);
      expect(earlier.single.posterUrl, a);
      index.add([_video.copyWith(posterUrl: b)]);
      expect(index.reject(a), isTrue);
      expect([earlier.single.posterUrl, donor.single.posterUrl], [b, b]);
      expect(index.reject(b), isTrue);
      expect(index.missing, hasLength(1));
      final key = index.missing.single.key;
      expect(index.supply(key, a), isFalse);
      expect(index.supply(key, 'http://127.0.0.1/c.jpg'), isTrue);
      expect(index.missing, isEmpty);
      expect(earlier.single.posterUrl, endsWith('c.jpg'));
    },
  );

  testWidgets('player teardown never publishes active buffering or proxy speed',
      (tester) async {
    final state = await _open(tester, await _storage(tester));
    PlayerPage.debugProxyBuffering(state, 2048);
    await tester.pump();
    expect(find.textContaining('2 KB/s'), findsNWidgets(2));
    final displays = tester.widgetList<ValueListenableBuilder<(bool, String)>>(
      find.byWidgetPredicate(
          (w) => w is ValueListenableBuilder<(bool, String)>),
    );
    var notifications = 0;
    expect(displays, hasLength(2));
    for (final display in displays) {
      display.valueListenable.addListener(() => notifications++);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    expect(state.mounted, isFalse);
    expect(notifications, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'position and buffering stay local, hidden seek reads live progress',
    (tester) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      addTearDown(CupoDeviceProfile.resetForTesting);
      final builds = _countBuilds();
      final state = await _open(tester, await _storage(tester));
      final before = builds[PlayerPage]!;
      for (var i = 1; i <= 5; i++) {
        PlayerPage.debugPlayback(
          state,
          duration: const Duration(minutes: 2),
          position: Duration(seconds: i),
          buffered: Duration(seconds: 10 + i),
        );
        await tester.pump();
      }
      expect(builds[PlayerPage], before);
      final slider = find.byType(Slider).first;
      expect(tester.widget<Slider>(slider).value, 5000);
      expect(tester.widget<Slider>(slider).secondaryTrackValue, 15000);
      final layer = find.byType(PlayerTouchGestureLayer);
      tester.widget<PlayerTouchGestureLayer>(layer).onTap();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final hidden = builds[PlayerPage];
      PlayerPage.debugPlayback(state, position: const Duration(seconds: 60));
      await tester.pump();
      expect(builds[PlayerPage], hidden);
      expect(tester.widget<Slider>(slider).value, 5000);
      final detector = tester.widget<GestureDetector>(
        find.byKey(const ValueKey('player_touch_gesture_detector')),
      );
      detector.onPanDown!(
        DragDownDetails(globalPosition: const Offset(400, 250)),
      );
      detector.onPanUpdate!(
        DragUpdateDetails(
          delta: const Offset(120, 0),
          globalPosition: const Offset(520, 250),
        ),
      );
      await tester.pump();
      expect(find.text('01:12 / 02:00'), findsOneWidget);
      detector.onPanEnd!(DragEndDetails());
      tester.widget<PlayerTouchGestureLayer>(layer).onTap();
      await tester.pump();
      expect(tester.widget<Slider>(slider).value, 60000);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'paused history skips unchanged ticks and saves on switch and exit',
    (tester) async {
      final storage = await _storage(tester);
      final state = await _open(tester, storage);
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 2),
        position: const Duration(seconds: 16),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 10));
      }
      expect(storage.saved.map((e) => e.positionMs), [16000]);
      PlayerPage.debugPlayback(
        state,
        position: const Duration(milliseconds: 16123),
      );
      await tester.pump(const Duration(seconds: 10));
      expect(storage.saved.last.positionMs, 16123);
      PlayerPage.debugPlayback(state, position: const Duration(seconds: 18));
      await tester.tap(find.byTooltip('下一集'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(storage.saved.last.episodeIndex, 0);
      expect(storage.saved.last.positionMs, 18000);
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 3),
        position: const Duration(seconds: 8),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      expect(storage.saved.last.episodeIndex, 1);
      expect(storage.getWatchHistory().single.positionMs, 8000);
    },
  );

  testWidgets('poster decode skips zero and unbounded widths and rounds up',
      (tester) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(32, 48);
    picture.dispose();
    addTearDown(image.dispose);
    final provider = _Images(image);
    for (final width in [0.0, double.infinity, 1.0]) {
      await tester.pumpWidget(MaterialApp(
          home: Center(
              child: PosterCard(
        title: '样片',
        width: 140,
        debugImageProvider: provider,
      ))));
      final layout = find
          .descendant(
              of: find.byType(PosterCard), matching: find.byType(LayoutBuilder))
          .first;
      final probe = tester
          .widget<LayoutBuilder>(layout)
          .builder(tester.element(layout), BoxConstraints(maxWidth: width));
      await tester.pumpWidget(MaterialApp(
          home:
              Center(child: SizedBox(width: 140, height: 210, child: probe))));
      await tester.pump();
      final displayed = tester.widget<Image>(find.byType(Image)).image;
      if (width == 1) {
        expect((displayed as ResizeImage).width, 64);
      } else {
        expect(displayed, same(provider));
      }
    }
  });

  testWidgets('poster probe releases its clone on replacement and unmount', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    final invalid = <String>[];
    final images = <ui.Image>[];
    for (final (w, h) in [(1, 1), (4, 8), (32, 48)]) {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(w, h);
      picture.dispose();
      images.add(image);
      final provider = _Images(image);
      final url = 'http://127.0.0.1/$w.jpg';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: PosterCard(
                width: 140,
                title: '样片',
                posterUrl: url,
                debugImageProvider: provider,
                onPosterInvalid: invalid.add,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(provider.loads, 1);
      if (w < 16) {
        expect(invalid, contains(url));
      } else {
        final resize =
            tester.widget<Image>(find.byType(Image)).image as ResizeImage;
        expect(resize.width, 192);
        expect(resize.allowUpscaling, isFalse);
        expect(invalid, hasLength(2));
      }
      if (w < 16) expect(image.debugGetOpenHandleStackTraces()!.length, 2);
      addTearDown(image.dispose);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    PaintingBinding.instance.imageCache.clear();
    await tester.pumpWidget(const SizedBox.shrink());
    for (final image in images) {
      expect(image.debugGetOpenHandleStackTraces()!.length, 1);
    }
  });

  testWidgets(
    'shell defers category, playlist and large settings tree until entry',
    (tester) async {
      final storage = await _storage(tester);
      final cms = _Catalog();
      final live = _Live();
      final manager = SourceManager(
        storage: storage,
        cmsEngine: cms,
        liveEngine: live,
      );
      addTearDown(manager.dispose);
      final site = _site('test', 'http://127.0.0.1/test');
      await tester.runAsync(() async {
        await storage.saveSites([
          site,
          for (var i = 0; i < 150; i++) _site('额外站$i', 'http://127.0.0.1/$i'),
        ]);
        await storage.setActiveSiteKey(site.key);
        await storage.saveLiveSources(const [
          LiveSourceConfig(name: '直播', url: 'http://127.0.0.1/live'),
        ]);
        await storage.writeHomeSnapshot(
          site.key,
          const HomePageData(
            categories: [VodCategory(typeId: '1', typeName: '电影')],
            items: [_video],
          ),
          sourceId: site.sourceId,
        );
        await manager.init();
      });
      expect(manager.homeData.categories, isNotEmpty);
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: CupoShell(sourceManager: manager),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester.widget<IndexedStack>(find.byType(IndexedStack)).children,
        hasLength(6),
      );
      for (final page in [BrowsePage, LivePage, SettingsPage]) {
        expect(find.byType(page, skipOffstage: false), findsNothing);
      }
      expect(find.textContaining('额外站', skipOffstage: false), findsNothing);
      expect([cms.requests, live.requests], [0, 0]);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 1; i <= 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 160));
        expect(tester.widget<IndexedStack>(find.byType(IndexedStack)).index, i);
        expect([cms.requests, live.requests], [0, 0]);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(live.requests, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'download progress updates settings labels without rebuilding roots',
    (tester) async {
      final storage = await _storage(tester);
      final dir = Directory.systemTemp.createTempSync('cupox_update_');
      addTearDown(() => dir.deleteSync(recursive: true));
      late Completer<void> entered;
      late Completer<void> release;
      late void Function(int, int) send;
      final bytes = List.generate(100, (i) => i);
      const channel = MethodChannel('test/local-update');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'installApk' ? 'launched' : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final service = UpdateService(
        nativeChannel: channel,
        textFetcher: (_) async => jsonEncode({
          'version': '99.0.0',
          'tag': 'v99.0.0',
          'build': 999,
          'assets': [
            {
              'name': 'test-android-arm64_v8a.apk',
              'url': 'http://127.0.0.1/test.apk',
              'sha256': CupoSha256.hashBytes(bytes),
              'size': bytes.length,
            },
          ],
        }),
        fileDownloader: (_, path, progress) async {
          send = progress;
          release = Completer<void>();
          entered.complete();
          await release.future;
          await File(path).writeAsBytes(bytes);
        },
      );
      final manager = SourceManager(storage: storage, updateService: service);
      addTearDown(manager.dispose);
      final counts = _countBuilds();
      await tester.runAsync(() async {
        await manager.init();
        await service.checkForUpdate(silent: true);
      });
      expect(service.hasUpdate, isTrue);
      tester.view.physicalSize = const Size(780, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: CupoShell(sourceManager: manager),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('设置').last);
      await tester.pump();
      late Future<UpdateInstallOutcome> outcome;
      await tester.runAsync(() async {
        entered = Completer<void>();
        outcome = service.downloadAndInstallAndroidUpdate(
          cacheDirectory: dir,
          abiOverride: 'arm64-v8a',
        );
        await entered.future.timeout(const Duration(seconds: 2));
      });
      await tester.pump();
      await tester.pump();
      expect(counts[SettingsPage], isPositive);
      expect(counts[CupoShell], isPositive);
      final before = Map.of(counts);
      for (final percent in [10, 45, 99]) {
        send(percent, 100);
        await tester.pump();
        expect(find.text('下载中 $percent%'), findsWidgets);
        expect(counts, before);
      }
      await tester.runAsync(() async {
        release.complete();
        expect((await outcome).ok, isTrue);
      });
      await tester.pumpWidget(const SizedBox.shrink());
      service.dispose();
    },
  );
}
