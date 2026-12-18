import 'package:agentplantation/services/ssh_service.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

/// Only [close] matters here; every other member is unreachable.
class _FakeSftp implements SftpClient {
  int closes = 0;
  bool failClose = false;

  @override
  Future<void> close() async {
    closes++;
    if (failClose) throw StateError('channel already gone');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

void main() {
  test('the session is closed after the body returns', () async {
    final sftp = _FakeSftp();
    final out = await SshService.withSftpSession(
      () async => sftp,
      (s) async => 'listing',
    );
    expect(out, 'listing');
    expect(sftp.closes, 1);
  });

  test('the session is closed when the body throws', () async {
    final sftp = _FakeSftp();
    await expectLater(
      SshService.withSftpSession<void>(
        () async => sftp,
        (s) async => throw StateError('no such file'),
      ),
      throwsStateError,
    );
    expect(sftp.closes, 1);
  });

  test('a failing close does not hide the body result', () async {
    final sftp = _FakeSftp()..failClose = true;
    final out = await SshService.withSftpSession(
      () async => sftp,
      (s) async => 7,
    );
    expect(out, 7);
    expect(sftp.closes, 1);
  });

  test('nothing to close when the session never opened', () async {
    await expectLater(
      SshService.withSftpSession<void>(
        () async => throw StateError('open failed'),
        (s) async {},
      ),
      throwsStateError,
    );
  });
}
