import 'package:agenthorde/services/ssh_host_keys.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// dartssh2 treats a null `onVerifyHostKey` as "verified", so until this
/// existed a spoofed endpoint got the host password, every command, and the
/// transcript. These cover the decision and the store it reads, with no sshd.
void main() {
  const edKey = 'ssh-ed25519';
  const fpA = 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
  const fpB = 'SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';

  group('verify decision', () {
    test('first connect pins and accepts', () async {
      final store = InMemorySshHostKeyStore();
      final verifier = SshHostKeyVerifier(store);

      final decision = await verifier.decide(
        hostId: 'h1',
        keyType: edKey,
        fingerprint: fpA,
      );

      expect(decision, SshHostKeyDecision.pinned);
      expect(store.pins['h1']!.fingerprint, fpA);
      expect(store.pins['h1']!.keyType, edKey);
    });

    test('the same key later is accepted without rewriting the pin', () async {
      final store = InMemorySshHostKeyStore()
        ..pins['h1'] = const SshHostKeyPin(keyType: edKey, fingerprint: fpA);
      final verifier = SshHostKeyVerifier(store);

      expect(
        await verifier.decide(hostId: 'h1', keyType: edKey, fingerprint: fpA),
        SshHostKeyDecision.matched,
      );
      expect(store.pins['h1']!.fingerprint, fpA);
    });

    test('a different fingerprint is a mismatch, and does not overwrite', () async {
      final store = InMemorySshHostKeyStore()
        ..pins['h1'] = const SshHostKeyPin(keyType: edKey, fingerprint: fpA);
      final verifier = SshHostKeyVerifier(store);

      expect(
        await verifier.decide(hostId: 'h1', keyType: edKey, fingerprint: fpB),
        SshHostKeyDecision.mismatch,
      );
      // Trust-on-first-use only: a mismatch must never become the new pin.
      expect(store.pins['h1']!.fingerprint, fpA);
    });

    test('a different key type for the same host is a mismatch', () async {
      final store = InMemorySshHostKeyStore()
        ..pins['h1'] = const SshHostKeyPin(keyType: edKey, fingerprint: fpA);
      final verifier = SshHostKeyVerifier(store);

      expect(
        await verifier.decide(
          hostId: 'h1',
          keyType: 'rsa-sha2-512',
          fingerprint: fpA,
        ),
        SshHostKeyDecision.mismatch,
      );
    });

    test('a jump host is pinned separately from its target', () async {
      // Each hop of a ProxyJump chain connects under its own host id, so the
      // bastion cannot be impersonated behind a target that still matches.
      final store = InMemorySshHostKeyStore();
      final verifier = SshHostKeyVerifier(store);

      await verifier.decide(hostId: 'jump', keyType: edKey, fingerprint: fpA);
      await verifier.decide(hostId: 'target', keyType: edKey, fingerprint: fpB);

      expect(store.pins['jump']!.fingerprint, fpA);
      expect(store.pins['target']!.fingerprint, fpB);
      expect(
        await verifier.decide(
          hostId: 'target',
          keyType: edKey,
          fingerprint: fpA,
        ),
        SshHostKeyDecision.mismatch,
      );
    });

    test('clearing a pin lets the next connect pin again', () async {
      final store = InMemorySshHostKeyStore();
      final verifier = SshHostKeyVerifier(store);
      await verifier.decide(hostId: 'h1', keyType: edKey, fingerprint: fpA);

      await verifier.clear('h1');

      expect(
        await verifier.decide(hostId: 'h1', keyType: edKey, fingerprint: fpB),
        SshHostKeyDecision.pinned,
      );
      expect(store.pins['h1']!.fingerprint, fpB);
    });
  });

  group('mismatch error', () {
    test('names the host and both fingerprints, and how to reset', () {
      final e = SshHostKeyMismatchException(
        hostLabel: 'gpu-box',
        expected: const SshHostKeyPin(keyType: edKey, fingerprint: fpA),
        actual: const SshHostKeyPin(keyType: edKey, fingerprint: fpB),
      );

      final text = e.toString();
      expect(text, contains('gpu-box'));
      expect(text, contains(fpA));
      expect(text, contains(fpB));
      expect(text, contains('Reset host key'));
    });

    test('classifies as a fatal hostKey failure, so nothing retries it', () {
      final e = SshHostKeyMismatchException(
        hostLabel: 'gpu-box',
        expected: const SshHostKeyPin(keyType: edKey, fingerprint: fpA),
        actual: const SshHostKeyPin(keyType: edKey, fingerprint: fpB),
      );

      expect(classifySshFailure(e), SshFailureKind.hostKey);
      expect(classifySshFailure(e).isFatal, isTrue);
      // A changed host key must not read as a reconnectable blip.
      expect(isTransientBridgeError(e), isFalse);
    });
  });

  group('SharedPreferences store', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
    });

    test('round-trips a pin and survives a fresh store instance', () async {
      await SharedPreferencesSshHostKeyStore().write(
        'h1',
        const SshHostKeyPin(keyType: edKey, fingerprint: fpA),
      );

      final reread = await SharedPreferencesSshHostKeyStore().read('h1');
      expect(reread, isNotNull);
      expect(reread!.keyType, edKey);
      expect(reread.fingerprint, fpA);
    });

    test('remove deletes only the named host', () async {
      final store = SharedPreferencesSshHostKeyStore();
      await store.write(
        'h1',
        const SshHostKeyPin(keyType: edKey, fingerprint: fpA),
      );
      await store.write(
        'h2',
        const SshHostKeyPin(keyType: edKey, fingerprint: fpB),
      );

      await store.remove('h1');

      expect(await store.read('h1'), isNull);
      expect((await store.read('h2'))!.fingerprint, fpB);
      expect(await SharedPreferencesSshHostKeyStore().read('h1'), isNull);
    });

    test('a corrupt blob re-pins instead of locking every host out', () async {
      SharedPreferences.setMockInitialValues({
        SharedPreferencesSshHostKeyStore.prefsKey: 'not json',
      });
      final store = SharedPreferencesSshHostKeyStore();

      expect(await store.read('h1'), isNull);
      expect(
        await SshHostKeyVerifier(store).decide(
          hostId: 'h1',
          keyType: edKey,
          fingerprint: fpA,
        ),
        SshHostKeyDecision.pinned,
      );
    });
  });
}
