import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agenthorde/services/ssh_tunnel_service.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

/// HTTP proxy mode could not serve a single request: `_readHeaders` subscribed
/// to the client socket and cancelled, then `run()` listened to the same
/// single-subscription socket again, so every CONNECT died with
/// `Bad state: Stream has already been listened to`. Loopback only — the SSH
/// tunnel is replaced with a plain TCP connect.
void main() {
  late ServerSocket echo;
  late HttpConnectProxyServer proxy;
  final opened = <String>[];

  setUp(() async {
    echo = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    echo.listen((socket) {
      socket.listen(
        socket.add,
        onDone: () => socket.destroy(),
        onError: (_) => socket.destroy(),
      );
    });
    opened.clear();
    proxy = await HttpConnectProxyServer.bind(
      bindHost: '127.0.0.1',
      bindPort: 0,
      openTunnel: (host, port) {
        opened.add('$host:$port');
        return SSHSocket.connect(host, port);
      },
    );
  });

  tearDown(() async {
    await proxy.close();
    await echo.close();
  });

  Future<Socket> connectProxy() =>
      Socket.connect('127.0.0.1', proxy.port).timeout(
        const Duration(seconds: 5),
      );

  test('CONNECT establishes a tunnel and bytes round-trip', () async {
    final client = await connectProxy();
    final seen = BytesBuilder(copy: false);
    final gotBody = Completer<void>();
    client.listen((data) {
      seen.add(data);
      final text = utf8.decode(seen.toBytes(), allowMalformed: true);
      if (text.contains('hello back') && !gotBody.isCompleted) {
        gotBody.complete();
      }
    });

    client.add(
      utf8.encode(
        'CONNECT 127.0.0.1:${echo.port} HTTP/1.1\r\n'
        'Host: 127.0.0.1:${echo.port}\r\n\r\n',
      ),
    );
    await client.flush();

    // Give the proxy a turn to answer 200 before writing payload.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    client.add(utf8.encode('hello back'));
    await client.flush();

    await gotBody.future.timeout(const Duration(seconds: 5));

    final text = utf8.decode(seen.toBytes(), allowMalformed: true);
    expect(text, startsWith('HTTP/1.1 200 Connection Established'));
    expect(text, endsWith('hello back'));
    expect(opened, ['127.0.0.1:${echo.port}']);

    client.destroy();
  });

  test('bytes sent in the same packet as the headers are not lost', () async {
    // A client that pipelines its first payload onto the CONNECT request used
    // to have it dropped between the header reader and the relay handler.
    final client = await connectProxy();
    final seen = BytesBuilder(copy: false);
    final gotBody = Completer<void>();
    client.listen((data) {
      seen.add(data);
      final text = utf8.decode(seen.toBytes(), allowMalformed: true);
      if (text.contains('pipelined') && !gotBody.isCompleted) {
        gotBody.complete();
      }
    });

    client.add(
      utf8.encode(
        'CONNECT 127.0.0.1:${echo.port} HTTP/1.1\r\n\r\npipelined',
      ),
    );
    await client.flush();

    await gotBody.future.timeout(const Duration(seconds: 5));
    expect(
      utf8.decode(seen.toBytes(), allowMalformed: true),
      endsWith('pipelined'),
    );

    client.destroy();
  });

  test('a non-CONNECT request is refused without opening a tunnel', () async {
    final client = await connectProxy();
    final seen = BytesBuilder(copy: false);
    final answered = Completer<void>();
    client.listen(
      (data) {
        seen.add(data);
        if (!answered.isCompleted) answered.complete();
      },
      onDone: () {
        if (!answered.isCompleted) answered.complete();
      },
    );

    client.add(utf8.encode('GET / HTTP/1.1\r\nHost: x\r\n\r\n'));
    await client.flush();

    await answered.future.timeout(const Duration(seconds: 5));
    expect(
      utf8.decode(seen.toBytes(), allowMalformed: true),
      startsWith('HTTP/1.1 405'),
    );
    expect(opened, isEmpty);

    client.destroy();
  });

  test('a tunnel that cannot be opened answers 502', () async {
    final failing = await HttpConnectProxyServer.bind(
      bindHost: '127.0.0.1',
      bindPort: 0,
      openTunnel: (host, port) async => throw const SocketException('refused'),
    );
    addTearDown(failing.close);

    final client = await Socket.connect('127.0.0.1', failing.port);
    final seen = BytesBuilder(copy: false);
    final answered = Completer<void>();
    client.listen(
      (data) {
        seen.add(data);
        if (!answered.isCompleted) answered.complete();
      },
      onDone: () {
        if (!answered.isCompleted) answered.complete();
      },
    );

    client.add(utf8.encode('CONNECT nowhere:9 HTTP/1.1\r\n\r\n'));
    await client.flush();

    await answered.future.timeout(const Duration(seconds: 5));
    expect(
      utf8.decode(seen.toBytes(), allowMalformed: true),
      startsWith('HTTP/1.1 502'),
    );

    client.destroy();
  });
}
