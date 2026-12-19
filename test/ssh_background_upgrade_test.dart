import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/services/adsm_build.g.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NoSecrets extends SecureStore {
  @override
  Future<String?> readSshPrivateKey() async => null;
  @override
  Future<String?> readSshPassphrase() async => null;
  @override
  Future<String?> readHostPassword(String hostId) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late SshService ssh;
  late List<String> ensured;
  final remote = Host(
    id: 'remote-1',
    alias: 'MiniPC',
    hostname: 'localhost',
    port: 2256,
    username: 'jafar',
    jumpHostId: 'bastion',
    createdAt: DateTime(2026, 12, 18),
  );

  setUp(() {
    ensured = [];
    ssh = SshService(_NoSecrets(), AppDatabase(overridePath: inMemoryDatabasePath))
      ..debugEnsureAdsm = (host) async => ensured.add(host.id);
  });
  tearDown(() => ssh.dispose());

  // The live-sync link speaks a backward-compatible wire, so an old daemon
  // answers it fine and nothing complained — a host whose chats were never
  // opened kept the previous payload indefinitely while the app sat attached.
  test('a remote host not yet verified is upgraded before background sync', () async {
    await ssh.ensureAdsmForBackground(remote);
    expect(ensured, ['remote-1']);
  });

  test('a host verified at this build is left alone', () async {
    ssh.debugMarkAdsmReady(remote.id, build: kAdsmPayloadDigest);
    await ssh.ensureAdsmForBackground(remote);
    expect(ensured, isEmpty);
  });

  test('a host verified at another build is upgraded', () async {
    ssh.debugMarkAdsmReady(remote.id, build: 'acc361d1475b-previous');
    await ssh.ensureAdsmForBackground(remote);
    expect(ensured, ['remote-1']);
  });
}
