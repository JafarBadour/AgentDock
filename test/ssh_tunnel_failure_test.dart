import 'dart:io';

import 'package:agenthorde/services/ssh_service.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

/// The bastion storm: a refused tunnel port says "open failed" too, so it was
/// reported as "too many sessions on this host" and retried — two bastion
/// logins per attempt, and `classifySshFailure` called it `network`, so the
/// per-chat loop never stopped.
void main() {
  group('tunnel open failures are distinct from channel pressure', () {
    test('a refused direct-tcpip port is a tunnel failure', () {
      // OpenSSH: reason 2 (CONNECT_FAILED) with the OS error as description.
      final e = SSHChannelOpenError(
        kSshOpenConnectFailed,
        'connect failed: Connection refused',
      );

      expect(isSshTunnelOpenFailure(e), isTrue);
      expect(classifySshFailure(e), SshFailureKind.tunnel);
      expect(classifySshFailure(e).isFatal, isTrue);
    });

    test('forwarding disabled on the bastion is a tunnel failure', () {
      final e = SSHChannelOpenError(
        kSshOpenAdministrativelyProhibited,
        'administratively prohibited',
      );

      expect(isSshTunnelOpenFailure(e), isTrue);
      expect(classifySshFailure(e), SshFailureKind.tunnel);
    });

    test('MaxSessions is still channel pressure, not a tunnel failure', () {
      // Same reason code as above, but OpenSSH's wording for "no session slots
      // left" — this one a retry does fix.
      final e = SSHChannelOpenError(
        kSshOpenAdministrativelyProhibited,
        'open failed',
      );

      expect(isSshTunnelOpenFailure(e), isFalse);
      expect(classifySshFailure(e), isNot(SshFailureKind.tunnel));
    });

    test('a plain refused TCP connect stays a network failure', () {
      // No jump host involved: this is the target being down, and the app's
      // ordinary reconnect handles it.
      const e = SocketException('Connection refused');

      expect(isSshTunnelOpenFailure(e), isFalse);
      expect(classifySshFailure(e), SshFailureKind.network);
      expect(classifySshFailure(e).isFatal, isFalse);
    });

    test('the friendly rewrite still classifies as a tunnel failure', () {
      // _tunnelError produces this; it must survive its own rewrite or the
      // retry loop sees "unknown" and tries again.
      final rewritten = StateError(
        'Cannot reach gpu-box:22 through bastion — the jump host answered but '
        'the connection to the target was refused. '
        '(SSHChannelOpenError(2: connect failed: Connection refused))',
      );

      expect(isSshTunnelOpenFailure(rewritten), isTrue);
      expect(classifySshFailure(rewritten), SshFailureKind.tunnel);
    });

    test('a tunnel failure is not a transient bridge drop', () {
      // Otherwise the chat hides it and reconnects on a timer forever.
      final e = SSHChannelOpenError(kSshOpenConnectFailed, 'connect failed');

      expect(isTransientBridgeError(e), isFalse);
    });
  });

  group('existing classifications are unchanged', () {
    test('auth, host key and tooling stay fatal', () {
      expect(classifySshFailure(SSHAuthFailError('bad')).isFatal, isTrue);
      expect(classifySshFailure(SSHHostkeyError('changed')).isFatal, isTrue);
      expect(
        classifySshFailure(MissingToolException('tmux', 'install')).isFatal,
        isTrue,
      );
    });

    test('ADSM channel drops stay retryable', () {
      expect(
        classifySshFailure(StateError('ADSM channel closed')),
        SshFailureKind.network,
      );
    });
  });
}
