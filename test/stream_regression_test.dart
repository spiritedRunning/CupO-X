import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

const block = 65536;

class _StreamFixture {
  final HttpClient client = HttpClient();
  late LocalStreamProxy proxy;
  late Uri uri;
  final ranges = <String>[];
  final connections = <int>{};
  final probeStalled = Completer<void>();
  ProxyStreamStats get stats =>
      proxy.getStats(LocalStreamProxy.tokenFromUrl(uri.toString()));

  Future<void> open(
    Uint8List data, {
    int size = block,
    int probe = block,
    bool mirror = false,
    int? failAt,
    bool stall = false,
    bool noHeaders = false,
    bool chunked = false,
    int failureStatus = 404,
    int workers = 1,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final range = req.headers.value('range')!;
      ranges.add(range);
      connections.add(req.connectionInfo!.remotePort);
      final parts = range.substring(6).split('-');
      final start = int.parse(parts.first);
      final end = int.parse(parts.last).clamp(start, data.length - 1);
      final response = req.response;
      if (ranges.length == failAt) {
        response.statusCode = failureStatus;
        await response.close();
        return;
      }
      if (noHeaders) return;
      response.statusCode = 206;
      response.headers.set('content-type', 'video/mp4');
      response.headers.set('content-range', 'bytes $start-$end/${data.length}');
      if (!chunked) response.contentLength = end - start + 1;
      if (stall && req.uri.path == '/primary') {
        response.add([1]);
        await response.flush();
        probeStalled.complete();
        return;
      }
      response.add(Uint8List.sublistView(data, start, end + 1));
      if (chunked) {
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await response.close();
    });
    proxy = LocalStreamProxy(
      firstChunkSize: size,
      chunkSize: size,
      probeReadBytes: probe,
      maxConcurrency: workers,
      maxChunkRetries: 0,
      idleChunkTimeout: const Duration(milliseconds: 120),
      chunkTimeout: const Duration(milliseconds: 450),
      hedgeDelay: const Duration(seconds: 2),
    );
    addTearDown(proxy.dispose);
    addTearDown(() => client.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    uri = await proxy.registerStream(
      upstreamUrl: '$base/primary',
      headers: const {},
      mirrorUrls: [if (mirror) '$base/mirror'],
    );
  }

  Future<HttpClientResponse> get(int start, int end) async {
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=$start-$end');
    return req.close().timeout(const Duration(seconds: 2));
  }

  Future<Uint8List> read(int start, int end) async {
    final res = await get(start, end);
    expect(res.statusCode, 206);
    final bytes = BytesBuilder(copy: false);
    await res.forEach(bytes.add).timeout(const Duration(seconds: 3));
    return bytes.takeBytes();
  }

  Future<void> expectIdle() async {
    for (
      var i = 0;
      i < 100 && (stats.activeWorkers > 0 || stats.bufferedBytes > 0);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(stats.activeWorkers, 0);
    expect(stats.bufferedBytes, 0);
    expect(proxy.currentBufferedBytes, 0);
  }
}

void main() {
  test('64 KiB probe followed by first chunk 404 ends before headers and never prefetches', () async {
    final f = _StreamFixture();
    await f.open(Uint8List(10 * block), size: 2 * block, failAt: 2);
    final response = await f.get(0, 3 * block - 1);
    expect(response.statusCode, 404);
    await response.drain<void>();
    await f.expectIdle();
    expect(f.ranges, ['bytes=0-65535', 'bytes=0-131071']);
  });
  test(
    'chunked 206 probe and blocks reach EOF and share the connection',
    () async {
      final f = _StreamFixture();
      await f.open(Uint8List(4 * block), chunked: true);
      expect((await f.read(0, 4 * block - 1)).length, 4 * block);
      expect(f.ranges, hasLength(4));
      expect(f.connections, hasLength(1));
    },
  );

  test('first chunk 403 is propagated without lookahead', () async {
    final f = _StreamFixture();
    await f.open(
      Uint8List(8 * block),
      size: 2 * block,
      failAt: 2,
      failureStatus: 403,
    );
    final response = await f.get(0, 3 * block - 1);
    expect(response.statusCode, 403);
    await response.drain<void>();
    await f.expectIdle();
    expect(f.ranges, hasLength(2));
  });

  for (final headers in [true, false]) {
    test('stalled probe (headers sent $headers) terminates with 502', () async {
      final f = _StreamFixture();
      await f.open(Uint8List(2 * block), stall: true, noHeaders: !headers);
      final response = await f.get(0, 2047);
      expect(response.statusCode, 502);
      await response.drain<void>();
      await f.expectIdle();
      expect(f.ranges, hasLength(1));
    });
  }
  test(
    'unregister during a stalled probe returns 503 without retrying',
    () async {
      final f = _StreamFixture();
      await f.open(Uint8List(3 * block), stall: true, mirror: true);
      final pending = f.get(0, 511);
      await f.probeStalled.future.timeout(const Duration(seconds: 2));
      await f.proxy.unregisterByUrl(f.uri.toString());
      final response = await pending;
      expect(response.statusCode, 503);
      await response.drain<void>();
      expect(f.ranges, hasLength(1));
      await f.expectIdle();
    },
  );

  test('one stalled byte switches probe to the mirror', () async {
    final f = _StreamFixture();
    await f.open(Uint8List(3 * block), stall: true, mirror: true);
    expect(await f.read(0, 511), Uint8List(512));
    expect(f.ranges, hasLength(2));
  });
  test('failure after committed first chunk closes truncated response without prefetch', () async {
    final f = _StreamFixture();
    await f.open(Uint8List(6 * block), failAt: 2);
    final response = await f.get(0, 2 * block - 1);
    expect(response.statusCode, 206);
    var received = 0;
    try {
      await response
          .forEach((chunk) => received += chunk.length)
          .timeout(const Duration(seconds: 2));
    } on HttpException {
      // A shorter body than Content-Length is reported as an HTTP error.
    }
    expect(received, block);
    await f.expectIdle();
    expect(f.ranges, hasLength(2));
  });
  test('client disconnect releases active workers and buffered data', () async {
    final f = _StreamFixture();
    await f.open(Uint8List(120 * block), workers: 2);
    final response = await f.get(0, 120 * block - 1);
    await response.first;
    f.client.close(force: true);
    await f.expectIdle();
    expect(f.ranges.length, lessThan(120));
  });
  test(
    'ten blocks include the probe once, skip mdat and reuse hot seek',
    () async {
      final data = Uint8List(10 * block);
      data.setAll(0, [0, 0, 0, 16, ...'ftypisom'.codeUnits]);
      data.setAll(16, [0, 0, 0, 0, ...'mdat'.codeUnits]);
      data[block + 42] = 124;
      final f = _StreamFixture();
      await f.open(data, workers: 3);
      expect(await f.read(0, data.length - 1), data);
      expect(f.ranges, hasLength(10));
      expect(f.ranges.where((s) => s == 'bytes=0-65535'), hasLength(1));
      expect(f.stats.doviScanBytes, lessThanOrEqualTo(block));
      expect(await f.read(block, block + 99), data.sublist(block, block + 100));
      expect(f.ranges, hasLength(10));
      expect(f.stats.hotCacheHits, greaterThan(0));
    },
  );
  test('ordinary MKV skips Cluster data across 4 MiB chunks', () async {
    final data = Uint8List(9 * 1024 * 1024);
    data.setAll(0, [0x1a, 0x45, 0xdf, 0xa3]);
    data.setAll(32, [0x16, 0x54, 0xae, 0x6b]);
    data.setAll(256, [0x1f, 0x43, 0xb6, 0x75]);
    final f = _StreamFixture();
    await f.open(data, size: 4 * 1024 * 1024);
    expect((await f.read(0, data.length - 1)).length, data.length);
    expect(f.stats.container, 'mkv');
    expect(f.stats.doviProfile, isNull);
    expect(f.stats.doviScanBytes, lessThanOrEqualTo(block));
  });

  test(
    'explicit P8 metadata in the next block supersedes a dvh1 hint',
    () async {
      final data = Uint8List(3 * block);
      data.setAll(0, [0, 0, 0, 16, ...'ftypisom'.codeUnits]);
      data.setAll(16, [0, 2, 255, 240, ...'moov'.codeUnits]);
      data.setAll(block - 24, [0, 0, 0, 120, ...'dvh1'.codeUnits]);
      data.setAll(block + 40, [0, 0, 0, 12, ...'dvvC'.codeUnits, 1, 0, 16, 0]);
      final f = _StreamFixture();
      await f.open(data);
      await f.read(0, data.length - 1);
      expect(f.stats.doviProfile, 8);
    },
  );

  test(
    'MKV SeekHead references do not hide Tracks ending at the Cluster',
    () async {
      final data = Uint8List(3 * block);
      data.setAll(0, [0x1a, 0x45, 0xdf, 0xa3]);
      data.setAll(32, [0x53, 0xab, 0x84, 0x1f, 0x43, 0xb6, 0x75]);
      data.setAll(block + 16, [0x16, 0x54, 0xae, 0x6b]);
      data.setAll(block + 64, [0x41, 0xed, 0x85, 1, 0, 10, 0, 0]);
      data.setAll(block + 72, [0x1f, 0x43, 0xb6, 0x75]);
      final f = _StreamFixture();
      await f.open(data);
      await f.read(0, data.length - 1);
      expect(f.stats.doviProfile, 5);
    },
  );

  for (final mode in ['head', 'tail', 'cross', 'mkv', 'prefix', 'unknown']) {
    test('DoVi $mode uses virtual offsets and handles P5/P8', () async {
      final prefix = mode == 'prefix' ? 64 : 0;
      final data = Uint8List(20 * block + prefix);
      if (prefix != 0) data.setAll(0, [0xff, 0xd8, 0xff, 0xe0]);
      if (mode == 'mkv') {
        data.setAll(0, [0x1a, 0x45, 0xdf, 0xa3]);
        data.setAll(block - 4, [0x41, 0xed, 0x85, 1, 0, 16, 0, 0]);
      } else {
        if (mode != 'unknown') {
          data.setAll(prefix, [0, 0, 0, 16, ...'ftypisom'.codeUnits]);
        }
        final offset = switch (mode) {
          'tail' || 'unknown' => data.length - 32,
          'cross' => 2 * block - 6,
          'prefix' => block - 6,
          _ => 36,
        };
        if (mode == 'tail') {
          ByteData.sublistView(data).setUint32(16, data.length - 80);
          data.setAll(20, 'mdat'.codeUnits);
          data.setAll(data.length - 64, [0, 0, 0, 64, ...'moov'.codeUnits]);
        }
        data.setAll(offset, [
          0,
          0,
          0,
          12,
          ...'dvcC'.codeUnits,
          1,
          0,
          mode == 'head' ? 10 : 16,
          0,
        ]);
      }
      final f = _StreamFixture();
      await f.open(data, probe: block + prefix, workers: 3);
      expect(
        await f.read(0, 20 * block - 1),
        Uint8List.sublistView(data, prefix),
      );
      expect(f.stats.strippedPrefixBytes, prefix);
      expect(f.stats.doviProfile, mode == 'head' ? 5 : 8);
      expect(f.ranges, hasLength(20));
    });
  }
}
