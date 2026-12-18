import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A store with a real, unencrypted key and nothing else.
class _KeyOnlyStore extends SecureStore {
  _KeyOnlyStore(this.pem);
  final String pem;
  @override
  Future<String?> readSshPrivateKey() async => pem;
  @override
  Future<String?> readSshPassphrase() async => null;
  @override
  Future<String?> readHostPassword(String hostId) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  // Loading the identity happens inside _createClient, next to closures that
  // reference the service itself. Isolate.run refuses a closure whose captured
  // context includes `this`, and the service used to report that as a bad
  // key — so every remote host read "Could not parse SSH private key" while
  // the key was fine. Connecting to a port nothing listens on proves the
  // identity got past parsing: the failure must be the socket's, not the key's.
  test('identity parsing survives the closures around it', () async {
    SharedPreferences.setMockInitialValues({});
    final pem = SSHKeyPair.fromPem(_freshEd25519Pem()).isNotEmpty
        ? _freshEd25519Pem()
        : throw StateError('fixture key does not parse');
    final db = AppDatabase(overridePath: inMemoryDatabasePath);
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final refusedPort = server.port;
    await server.close(); // Nothing listens here any more.
    final host = Host(
      id: 'h1',
      alias: 'nobody',
      hostname: '127.0.0.1',
      port: refusedPort,
      username: 'u',
      createdAt: DateTime.now(),
    );
    await db.upsertHost(host);
    final ssh = SshService(_KeyOnlyStore(pem), db);
    Object? failure;
    try {
      await ssh.exec(host, 'true', timeout: const Duration(seconds: 10));
    } catch (e) {
      failure = e;
    }
    ssh.dispose();
    expect(failure, isNotNull);
    expect(
      failure.toString(),
      isNot(contains('Could not parse SSH private key')),
      reason: 'the key is valid; a refused port must not be reported as a bad key',
    );
  });
}

/// An ed25519 key generated for this test, never used anywhere.
String _freshEd25519Pem() => '''
-----BEGIN OPENSSH PRIVATE KEY-----
b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
QyNTUxOQAAACB/+iqSOXS8xrx7s/mqh6B5xa1J8Rjdz6Do8/25pA4M6wAAAJgT5Xs+E+V7
PgAAAAtzc2gtZWQyNTUxOQAAACB/+iqSOXS8xrx7s/mqh6B5xa1J8Rjdz6Do8/25pA4M6w
AAAEAH96kZbH5rmOXFp8svAj2mZRoqf730+tEyEihCnxEZgn/6KpI5dLzGvHuz+aqHoHnF
rUnxGN3PoOjz/bmkDgzrAAAAD3Rlc3RAYWdlbnRob3JkZQECAwQFBg==
-----END OPENSSH PRIVATE KEY-----
''';
