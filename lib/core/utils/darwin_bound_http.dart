import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

final class _PollFd extends ffi.Struct {
  @ffi.Int32()
  external int fd;

  @ffi.Int16()
  external int events;

  @ffi.Int16()
  external int revents;
}

typedef _IfNameToIndexC = ffi.Uint32 Function(ffi.Pointer<ffi.Int8>);
typedef _IfNameToIndexDart = int Function(ffi.Pointer<ffi.Int8>);
typedef _SocketC = ffi.Int32 Function(ffi.Int32, ffi.Int32, ffi.Int32);
typedef _SocketDart = int Function(int, int, int);
typedef _SetSockOptC = ffi.Int32 Function(
    ffi.Int32, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Uint32);
typedef _SetSockOptDart = int Function(
    int, int, int, ffi.Pointer<ffi.Int32>, int);
typedef _GetSockOptC = ffi.Int32 Function(
    ffi.Int32, ffi.Int32, ffi.Int32, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Uint32>);
typedef _GetSockOptDart = int Function(
    int, int, int, ffi.Pointer<ffi.Int32>, ffi.Pointer<ffi.Uint32>);
typedef _FcntlC = ffi.Int32 Function(ffi.Int32, ffi.Int32, ffi.Int32);
typedef _FcntlDart = int Function(int, int, int);
typedef _ConnectC = ffi.Int32 Function(
    ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.Uint32);
typedef _ConnectDart = int Function(int, ffi.Pointer<ffi.Uint8>, int);
typedef _PollC = ffi.Int32 Function(ffi.Pointer<_PollFd>, ffi.Uint32, ffi.Int32);
typedef _PollDart = int Function(ffi.Pointer<_PollFd>, int, int);
typedef _WriteC = ffi.IntPtr Function(
    ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.IntPtr);
typedef _WriteDart = int Function(int, ffi.Pointer<ffi.Uint8>, int);
typedef _ReadC = ffi.IntPtr Function(
    ffi.Int32, ffi.Pointer<ffi.Uint8>, ffi.IntPtr);
typedef _ReadDart = int Function(int, ffi.Pointer<ffi.Uint8>, int);
typedef _ShutdownC = ffi.Int32 Function(ffi.Int32, ffi.Int32);
typedef _ShutdownDart = int Function(int, int);
typedef _CloseC = ffi.Int32 Function(ffi.Int32);
typedef _CloseDart = int Function(int);
typedef _CallocC = ffi.Pointer<ffi.Void> Function(ffi.IntPtr, ffi.IntPtr);
typedef _CallocDart = ffi.Pointer<ffi.Void> Function(int, int);
typedef _FreeC = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Void>);

class DarwinRawHttpResponse {
  const DarwinRawHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;

  String get contentType => headers['content-type'] ?? '';
  String get location => headers['location'] ?? '';
}

/// Non-blocking Darwin (iOS / macOS) POSIX HTTP client that binds sockets
/// directly to a physical interface (`IP_BOUND_IF = 25`, e.g. `en0` or
/// `pdp_ip0`) inside a background `Isolate.run`, bypassing `utun*` VPN
/// packet tunnels and system HTTP proxies at the XNU kernel layer.
abstract final class DarwinBoundHttp {
  static const int _afInet = 2;
  static const int _sockStream = 1;
  static const int _ipProtoIp = 0;
  static const int _ipBoundIf = 25;
  static const int _solSocket = 0xffff;
  static const int _soError = 0x1007;
  static const int _fGetFl = 3;
  static const int _fSetFl = 4;
  static const int _oNonBlock = 0x0004;
  static const int _pollIn = 0x0001;
  static const int _pollOut = 0x0004;
  static const int _pollErr = 0x0008;
  static const int _pollHup = 0x0010;
  static const int _pollNval = 0x0020;

  /// Executes a single HTTP/1.1 or HTTPS (TLS 1.3 with real SNI) request over
  /// a Darwin socket bound strictly to [interfaceName] (`en0`, `pdp_ip0`, etc.).
  static Future<DarwinRawHttpResponse> fetch({
    required String ip,
    required int port,
    required String hostHeader,
    required String pathAndQuery,
    required String interfaceName,
    required Map<String, String> headers,
    bool useTls = false,
    String? tlsHost,
    Duration connectTimeout = const Duration(seconds: 5),
    Duration receiveTimeout = const Duration(seconds: 8),
  }) {
    if (!Platform.isIOS && !Platform.isMacOS) {
      throw UnsupportedError('IP_BOUND_IF is only supported on iOS and macOS');
    }
    if (useTls) {
      return fetchTls(
        ip: ip,
        port: port,
        hostHeader: hostHeader,
        tlsHost: tlsHost ?? hostHeader.split(':').first,
        pathAndQuery: pathAndQuery,
        interfaceName: interfaceName,
        headers: headers,
        connectTimeout: connectTimeout,
        receiveTimeout: receiveTimeout,
      );
    }
    final cleanHeaders = Map<String, String>.from(headers);
    final connectMs = connectTimeout.inMilliseconds;
    final receiveMs = receiveTimeout.inMilliseconds;

    return Isolate.run(
      () => _fetchSync(
        ip: ip,
        port: port,
        hostHeader: hostHeader,
        pathAndQuery: pathAndQuery,
        interfaceName: interfaceName,
        headers: cleanHeaders,
        connectTimeoutMs: connectMs,
        receiveTimeoutMs: receiveMs,
      ),
    );
  }

  /// Executes an HTTPS (BoringSSL TLS 1.3 + full SNI + system CA verification)
  /// request over a Darwin POSIX socket kernel-pinned to [interfaceName] via
  /// `IP_BOUND_IF = 25`, bridged locally to `SecureSocket.secure`.
  static Future<DarwinRawHttpResponse> fetchTls({
    required String ip,
    required int port,
    required String hostHeader,
    required String tlsHost,
    required String pathAndQuery,
    required String interfaceName,
    required Map<String, String> headers,
    Duration connectTimeout = const Duration(seconds: 5),
    Duration receiveTimeout = const Duration(seconds: 8),
  }) async {
    if (!Platform.isIOS && !Platform.isMacOS) {
      throw UnsupportedError('IP_BOUND_IF is only supported on iOS and macOS');
    }
    final cleanHeaders = Map<String, String>.from(headers);
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final acceptFuture = server.first;
    // Prevent unhandled `Bad state: No element` when server closes early on connect failure.
    acceptFuture.ignore();
    final replyPort = ReceivePort();
    Isolate? worker;
    Socket? localSock;
    SecureSocket? tlsSock;

    try {
      worker = await Isolate.spawn(
        _tlsBridgeWorker,
        <String, Object>{
          'ip': ip.trim(),
          'port': port,
          'iface': interfaceName.trim(),
          'localPort': server.port,
          'connectMs': connectTimeout.inMilliseconds,
          'idleMs': receiveTimeout.inMilliseconds,
          'reply': replyPort.sendPort,
        },
        errorsAreFatal: true,
      );

      final status = await replyPort.first.timeout(
        connectTimeout + const Duration(seconds: 1),
      );
      if (status is! String || status != 'OK') {
        throw SocketException(
          'IP_BOUND_IF($interfaceName) TLS bridge failed: $status',
        );
      }

      localSock = await acceptFuture.timeout(connectTimeout);
      await server.close();

      tlsSock = await SecureSocket.secure(
        localSock,
        host: tlsHost.trim().isNotEmpty ? tlsHost.trim() : hostHeader,
      ).timeout(connectTimeout);
      unawaited(tlsSock.done.catchError((_) {}));

      final reqBuf = StringBuffer()
        ..write('GET $pathAndQuery HTTP/1.1\r\n')
        ..write('Host: $hostHeader\r\n')
        ..write('Accept-Encoding: gzip\r\n')
        ..write('Connection: close\r\n');
      cleanHeaders.forEach((k, v) {
        final lk = k.trim().toLowerCase();
        if (lk == 'host' ||
            lk == 'accept-encoding' ||
            lk == 'connection') {
          return;
        }
        reqBuf.write('$k: $v\r\n');
      });
      reqBuf.write('\r\n');

      tlsSock.add(utf8.encode(reqBuf.toString()));
      await tlsSock.flush().timeout(connectTimeout);

      final rawOut = BytesBuilder(copy: false);
      try {
        await for (final chunk in tlsSock.timeout(receiveTimeout)) {
          rawOut.add(chunk);
        }
      } on SocketException {
        // Some servers close TCP right after sending the response body without
        // sending a TLS close_notify alert; parse if we already got bytes.
        if (rawOut.isEmpty) rethrow;
      }
      return parseRawHttpResponse(rawOut.takeBytes());
    } finally {
      replyPort.close();
      try {
        tlsSock?.destroy();
      } catch (_) {}
      try {
        localSock?.destroy();
      } catch (_) {}
      try {
        await server.close();
      } catch (_) {}
      // Give the bridge worker a brief moment to observe EOF and exit cleanly.
      worker?.kill(priority: Isolate.beforeNextEvent);
    }
  }

  static void _tlsBridgeWorker(Map<String, Object> args) {
    final remoteIp = args['ip'] as String;
    final remotePort = args['port'] as int;
    final iface = args['iface'] as String;
    final localPort = args['localPort'] as int;
    final connectMs = args['connectMs'] as int;
    final idleMs = args['idleMs'] as int;
    final replyPort = args['reply'] as SendPort;

    final lib = ffi.DynamicLibrary.process();
    final callocFn = lib.lookupFunction<_CallocC, _CallocDart>('calloc');
    final freeFn = lib.lookupFunction<_FreeC, _FreeDart>('free');
    final ifNameToIndex =
        lib.lookupFunction<_IfNameToIndexC, _IfNameToIndexDart>('if_nametoindex');
    final socketFn = lib.lookupFunction<_SocketC, _SocketDart>('socket');
    final setSockOptFn =
        lib.lookupFunction<_SetSockOptC, _SetSockOptDart>('setsockopt');
    final getSockOptFn =
        lib.lookupFunction<_GetSockOptC, _GetSockOptDart>('getsockopt');
    final fcntlFn = lib.lookupFunction<_FcntlC, _FcntlDart>('fcntl');
    final connectFn = lib.lookupFunction<_ConnectC, _ConnectDart>('connect');
    final pollFn = lib.lookupFunction<_PollC, _PollDart>('poll');
    final writeFn = lib.lookupFunction<_WriteC, _WriteDart>('write');
    final readFn = lib.lookupFunction<_ReadC, _ReadDart>('read');
    final shutdownFn = lib.lookupFunction<_ShutdownC, _ShutdownDart>('shutdown');
    final closeFn = lib.lookupFunction<_CloseC, _CloseDart>('close');

    final allocs = <ffi.Pointer<ffi.Void>>[];
    ffi.Pointer<ffi.Uint8> allocBytes(int len) {
      final p = callocFn(1, len);
      allocs.add(p);
      return p.cast<ffi.Uint8>();
    }

    int openAndConnect(String ip, int port, String? bindIface) {
      final octets = ip.trim().split('.').map(int.tryParse).toList();
      if (octets.length != 4 ||
          octets.any((v) => v == null || v < 0 || v > 255)) {
        throw ArgumentError('Invalid IPv4 literal: $ip');
      }
      final fd = socketFn(_afInet, _sockStream, 0);
      if (fd < 0) {
        throw const SocketException('Failed to create IPv4 socket');
      }
      if (bindIface != null && bindIface.isNotEmpty) {
        final units = utf8.encode(bindIface);
        final ptr = allocBytes(units.length + 1).cast<ffi.Int8>();
        for (var i = 0; i < units.length; i++) {
          ptr[i] = units[i];
        }
        ptr[units.length] = 0;
        final ifIdx = ifNameToIndex(ptr);
        if (ifIdx <= 0) {
          closeFn(fd);
          throw SocketException('Interface not found: $bindIface');
        }
        final idxPtr = allocBytes(4).cast<ffi.Int32>()..value = ifIdx;
        if (setSockOptFn(fd, _ipProtoIp, _ipBoundIf, idxPtr, 4) != 0) {
          closeFn(fd);
          throw SocketException('IP_BOUND_IF($bindIface) failed');
        }
      }
      final flags = fcntlFn(fd, _fGetFl, 0);
      if (flags >= 0) {
        fcntlFn(fd, _fSetFl, flags | _oNonBlock);
      }
      final sa = allocBytes(16);
      sa[0] = 16;
      sa[1] = _afInet;
      sa[2] = (port >> 8) & 0xff;
      sa[3] = port & 0xff;
      sa[4] = octets[0]!;
      sa[5] = octets[1]!;
      sa[6] = octets[2]!;
      sa[7] = octets[3]!;
      final rc = connectFn(fd, sa, 16);
      if (rc != 0) {
        final pfd = allocBytes(ffi.sizeOf<_PollFd>()).cast<_PollFd>();
        pfd.ref.fd = fd;
        pfd.ref.events = _pollOut;
        pfd.ref.revents = 0;
        if (pollFn(pfd, 1, connectMs) <= 0) {
          closeFn(fd);
          throw SocketException(
            'Connect timeout on $ip:$port via ${bindIface ?? "lo0"}',
          );
        }
        final errPtr = allocBytes(4).cast<ffi.Int32>();
        final lenPtr = allocBytes(4).cast<ffi.Uint32>()..value = 4;
        getSockOptFn(fd, _solSocket, _soError, errPtr, lenPtr);
        if (errPtr.value != 0) {
          closeFn(fd);
          throw SocketException(
            'Connect failed on $ip:$port (errno=${errPtr.value})',
          );
        }
      }
      return fd;
    }

    bool writeAll(int fd, ffi.Pointer<ffi.Uint8> buf, int len,
        ffi.Pointer<_PollFd> wpfd) {
      var off = 0;
      final sw = Stopwatch()..start();
      while (off < len) {
        final slice = ffi.Pointer<ffi.Uint8>.fromAddress(buf.address + off);
        final w = writeFn(fd, slice, len - off);
        if (w > 0) {
          off += w;
          continue;
        }
        final rem = idleMs - sw.elapsedMilliseconds;
        if (rem <= 0) return false;
        wpfd.ref.fd = fd;
        wpfd.ref.events = _pollOut;
        wpfd.ref.revents = 0;
        final pr = pollFn(wpfd, 1, rem);
        if (pr <= 0 || (wpfd.ref.revents & (_pollErr | _pollHup | _pollNval)) != 0) {
          return false;
        }
      }
      return true;
    }

    var rfd = -1;
    var lfd = -1;
    var replied = false;
    try {
      rfd = openAndConnect(remoteIp, remotePort, iface);
      lfd = openAndConnect('127.0.0.1', localPort, null);
      replyPort.send('OK');
      replied = true;

      final pfds = allocBytes(ffi.sizeOf<_PollFd>() * 2).cast<_PollFd>();
      final wpfd = allocBytes(ffi.sizeOf<_PollFd>()).cast<_PollFd>();
      const bufSize = 16384;
      final buf = allocBytes(bufSize);

      var rEof = false;
      var lEof = false;
      while (!(rEof && lEof)) {
        pfds[0].fd = rEof ? -1 : rfd;
        pfds[0].events = _pollIn;
        pfds[0].revents = 0;
        pfds[1].fd = lEof ? -1 : lfd;
        pfds[1].events = _pollIn;
        pfds[1].revents = 0;

        final pr = pollFn(pfds, 2, idleMs);
        if (pr <= 0) break;

        if (!rEof && (pfds[0].revents & (_pollIn | _pollHup | _pollErr)) != 0) {
          final n = readFn(rfd, buf, bufSize);
          if (n <= 0) {
            rEof = true;
            shutdownFn(lfd, 1); // SHUT_WR
          } else if (!writeAll(lfd, buf, n, wpfd)) {
            break;
          }
        }
        if (!lEof && (pfds[1].revents & (_pollIn | _pollHup | _pollErr)) != 0) {
          final n = readFn(lfd, buf, bufSize);
          if (n <= 0) {
            lEof = true;
            shutdownFn(rfd, 1); // SHUT_WR
          } else if (!writeAll(rfd, buf, n, wpfd)) {
            break;
          }
        }
      }
    } catch (e) {
      if (!replied) {
        replyPort.send('ERR:$e');
      }
    } finally {
      if (lfd >= 0) closeFn(lfd);
      if (rfd >= 0) closeFn(rfd);
      for (final p in allocs) {
        freeFn(p);
      }
    }
  }

  static DarwinRawHttpResponse _fetchSync({
    required String ip,
    required int port,
    required String hostHeader,
    required String pathAndQuery,
    required String interfaceName,
    required Map<String, String> headers,
    required int connectTimeoutMs,
    required int receiveTimeoutMs,
  }) {
    final octets = ip.trim().split('.').map(int.tryParse).toList();
    if (octets.length != 4 || octets.any((v) => v == null || v < 0 || v > 255)) {
      throw ArgumentError('Invalid IPv4 literal: $ip');
    }

    final lib = ffi.DynamicLibrary.process();
    final callocFn = lib.lookupFunction<_CallocC, _CallocDart>('calloc');
    final freeFn = lib.lookupFunction<_FreeC, _FreeDart>('free');
    final ifNameToIndex =
        lib.lookupFunction<_IfNameToIndexC, _IfNameToIndexDart>('if_nametoindex');
    final socketFn = lib.lookupFunction<_SocketC, _SocketDart>('socket');
    final setSockOptFn =
        lib.lookupFunction<_SetSockOptC, _SetSockOptDart>('setsockopt');
    final getSockOptFn =
        lib.lookupFunction<_GetSockOptC, _GetSockOptDart>('getsockopt');
    final fcntlFn = lib.lookupFunction<_FcntlC, _FcntlDart>('fcntl');
    final connectFn = lib.lookupFunction<_ConnectC, _ConnectDart>('connect');
    final pollFn = lib.lookupFunction<_PollC, _PollDart>('poll');
    final writeFn = lib.lookupFunction<_WriteC, _WriteDart>('write');
    final readFn = lib.lookupFunction<_ReadC, _ReadDart>('read');
    final closeFn = lib.lookupFunction<_CloseC, _CloseDart>('close');

    final allocs = <ffi.Pointer<ffi.Void>>[];
    ffi.Pointer<ffi.Uint8> allocBytes(int len) {
      final p = callocFn(1, len);
      allocs.add(p);
      return p.cast<ffi.Uint8>();
    }

    var fd = -1;
    try {
      final ifNameUnits = utf8.encode(interfaceName.trim());
      final ifNamePtr = allocBytes(ifNameUnits.length + 1).cast<ffi.Int8>();
      for (var i = 0; i < ifNameUnits.length; i++) {
        ifNamePtr[i] = ifNameUnits[i];
      }
      ifNamePtr[ifNameUnits.length] = 0;

      final ifIdx = ifNameToIndex(ifNamePtr);
      if (ifIdx <= 0) {
        throw SocketException('Interface not found: $interfaceName');
      }

      fd = socketFn(_afInet, _sockStream, 0);
      if (fd < 0) {
        throw const SocketException('Failed to create IPv4 socket');
      }

      final idxPtr = allocBytes(4).cast<ffi.Int32>();
      idxPtr.value = ifIdx;
      final optRc =
          setSockOptFn(fd, _ipProtoIp, _ipBoundIf, idxPtr, 4);
      if (optRc != 0) {
        throw SocketException('IP_BOUND_IF($interfaceName) failed: rc=$optRc');
      }

      final curFlags = fcntlFn(fd, _fGetFl, 0);
      if (curFlags >= 0) {
        fcntlFn(fd, _fSetFl, curFlags | _oNonBlock);
      }

      // Darwin sockaddr_in: [sin_len=16, sin_family=2, sin_port_hi, sin_port_lo, ip0..3, zero...]
      final sa = allocBytes(16);
      sa[0] = 16;
      sa[1] = _afInet;
      sa[2] = (port >> 8) & 0xff;
      sa[3] = port & 0xff;
      sa[4] = octets[0]!;
      sa[5] = octets[1]!;
      sa[6] = octets[2]!;
      sa[7] = octets[3]!;

      final pfd = allocBytes(ffi.sizeOf<_PollFd>()).cast<_PollFd>();
      final connRc = connectFn(fd, sa, 16);
      if (connRc != 0) {
        pfd.ref.fd = fd;
        pfd.ref.events = _pollOut;
        pfd.ref.revents = 0;
        final pollRc = pollFn(pfd, 1, connectTimeoutMs);
        if (pollRc <= 0) {
          throw SocketException(
            'Connect timeout/error on $ip:$port via $interfaceName',
          );
        }
        final soErrPtr = allocBytes(4).cast<ffi.Int32>();
        final soLenPtr = allocBytes(4).cast<ffi.Uint32>();
        soLenPtr.value = 4;
        getSockOptFn(fd, _solSocket, _soError, soErrPtr, soLenPtr);
        if (soErrPtr.value != 0) {
          throw SocketException(
            'Connect failed on $ip:$port via $interfaceName (errno=${soErrPtr.value})',
          );
        }
      }

      final reqBuf = StringBuffer()
        ..write('GET $pathAndQuery HTTP/1.1\r\n')
        ..write('Host: $hostHeader\r\n')
        ..write('Accept-Encoding: identity\r\n')
        ..write('Connection: close\r\n');
      headers.forEach((k, v) {
        final lk = k.trim().toLowerCase();
        if (lk == 'host' ||
            lk == 'accept-encoding' ||
            lk == 'connection') {
          return;
        }
        reqBuf.write('$k: $v\r\n');
      });
      reqBuf.write('\r\n');

      final reqBytes = utf8.encode(reqBuf.toString());
      final reqPtr = allocBytes(reqBytes.length);
      for (var i = 0; i < reqBytes.length; i++) {
        reqPtr[i] = reqBytes[i];
      }

      var written = 0;
      final writeWatch = Stopwatch()..start();
      while (written < reqBytes.length) {
        final slicePtr = ffi.Pointer<ffi.Uint8>.fromAddress(
          reqPtr.address + written,
        );
        final n = writeFn(fd, slicePtr, reqBytes.length - written);
        if (n > 0) {
          written += n;
          continue;
        }
        final remaining = connectTimeoutMs - writeWatch.elapsedMilliseconds;
        if (remaining <= 0) {
          throw SocketException('Write timeout via $interfaceName');
        }
        pfd.ref.fd = fd;
        pfd.ref.events = _pollOut;
        pfd.ref.revents = 0;
        final pr = pollFn(pfd, 1, remaining);
        if (pr <= 0 || (pfd.ref.revents & (_pollErr | _pollNval)) != 0) {
          throw SocketException('Write poll failed via $interfaceName');
        }
      }

      const chunkBufSize = 16384;
      final readBuf = allocBytes(chunkBufSize);
      final rawOut = BytesBuilder(copy: true);
      final readWatch = Stopwatch()..start();

      while (true) {
        final remaining = receiveTimeoutMs - readWatch.elapsedMilliseconds;
        if (remaining <= 0) {
          throw SocketException('Read timeout via $interfaceName');
        }
        pfd.ref.fd = fd;
        pfd.ref.events = _pollIn;
        pfd.ref.revents = 0;
        final pr = pollFn(pfd, 1, remaining);
        if (pr <= 0) {
          throw SocketException('Read poll timeout/error via $interfaceName');
        }
        if ((pfd.ref.revents & _pollNval) != 0) {
          throw SocketException('Socket closed unexpectedly ($interfaceName)');
        }
        final n = readFn(fd, readBuf, chunkBufSize);
        if (n > 0) {
          rawOut.add(Uint8List.fromList(readBuf.asTypedList(n)));
          continue;
        }
        if (n == 0) {
          break;
        }
        if ((pfd.ref.revents & (_pollErr | _pollHup)) != 0) {
          break;
        }
      }

      return parseRawHttpResponse(rawOut.takeBytes());
    } finally {
      if (fd >= 0) {
        closeFn(fd);
      }
      for (final p in allocs) {
        freeFn(p);
      }
    }
  }

  /// Parses raw HTTP/1.x socket bytes (headers + body), decoding chunked
  /// transfer framing and gzip compression when present.
  static DarwinRawHttpResponse parseRawHttpResponse(Uint8List rawBytes) {
    if (rawBytes.isEmpty) {
      throw const FormatException('Empty HTTP socket response');
    }

    var headerEnd = -1;
    var sepLen = 0;
    for (var i = 0; i <= rawBytes.length - 4; i++) {
      if (rawBytes[i] == 13 &&
          rawBytes[i + 1] == 10 &&
          rawBytes[i + 2] == 13 &&
          rawBytes[i + 3] == 10) {
        headerEnd = i;
        sepLen = 4;
        break;
      }
    }
    if (headerEnd < 0) {
      for (var i = 0; i <= rawBytes.length - 2; i++) {
        if (rawBytes[i] == 10 && rawBytes[i + 1] == 10) {
          headerEnd = i;
          sepLen = 2;
          break;
        }
      }
    }
    if (headerEnd < 0) {
      throw const FormatException('Malformed HTTP response: missing header separator');
    }

    final headerText = latin1.decode(rawBytes.sublist(0, headerEnd));
    final lines = headerText.split(RegExp(r'\r?\n'));
    if (lines.isEmpty) {
      throw const FormatException('Missing HTTP status line');
    }

    final statusMatch =
        RegExp(r'^HTTP/\d(?:\.\d)?\s+(\d{3})').firstMatch(lines.first.trim());
    if (statusMatch == null) {
      throw FormatException('Invalid HTTP status line: ${lines.first}');
    }
    final statusCode = int.parse(statusMatch.group(1)!);

    final headers = <String, String>{};
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i];
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final k = line.substring(0, colon).trim().toLowerCase();
      final v = line.substring(colon + 1).trim();
      headers[k] = headers.containsKey(k) ? '${headers[k]}, $v' : v;
    }

    var body = Uint8List.sublistView(rawBytes, headerEnd + sepLen);
    final te = (headers['transfer-encoding'] ?? '').toLowerCase();
    if (te.contains('chunked')) {
      body = decodeChunkedBody(body);
    }

    final ce = (headers['content-encoding'] ?? '').toLowerCase();
    if (ce.contains('gzip')) {
      body = Uint8List.fromList(gzip.decode(body));
    }

    return DarwinRawHttpResponse(
      statusCode: statusCode,
      headers: headers,
      bodyBytes: body,
    );
  }

  /// Decodes HTTP/1.1 `Transfer-Encoding: chunked` body bytes.
  static Uint8List decodeChunkedBody(Uint8List chunked) {
    final out = BytesBuilder(copy: false);
    var pos = 0;
    while (pos < chunked.length) {
      var lineEnd = -1;
      for (var i = pos; i <= chunked.length - 2; i++) {
        if (chunked[i] == 13 && chunked[i + 1] == 10) {
          lineEnd = i;
          break;
        }
      }
      if (lineEnd < 0) break;
      final sizeLine =
          latin1.decode(Uint8List.sublistView(chunked, pos, lineEnd)).trim();
      final semi = sizeLine.indexOf(';');
      final hexStr = (semi >= 0 ? sizeLine.substring(0, semi) : sizeLine).trim();
      final size = int.tryParse(hexStr, radix: 16);
      if (size == null) break;
      pos = lineEnd + 2;
      if (size == 0) break;
      if (pos + size > chunked.length) {
        out.add(Uint8List.sublistView(chunked, pos));
        break;
      }
      out.add(Uint8List.sublistView(chunked, pos, pos + size));
      pos += size;
      if (pos + 2 <= chunked.length &&
          chunked[pos] == 13 &&
          chunked[pos + 1] == 10) {
        pos += 2;
      }
    }
    return out.takeBytes();
  }
}
