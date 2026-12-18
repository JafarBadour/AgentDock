import 'dart:convert';

import 'package:agenthorde/data/secure/safe_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(SafeLog.resetForTest);

  group('redaction', () {
    test('strips key shapes that used to survive', () {
      final out = SafeLog.redact(
        'google=AIzaSyA1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7 '
        'deepgram=0123456789abcdef0123456789abcdef01234567 '
        'cursor=cursor_abcdefghijklmnopqrstuvwxyz0123 '
        'openai=sk-abcdefghijklmnopqrstuvwxyz0123',
      );
      expect(out, isNot(contains('AIzaSy')));
      expect(out, isNot(contains('0123456789abcdef')));
      expect(out, isNot(contains('cursor_abc')));
      expect(out, isNot(contains('sk-abc')));
    });

    test('a private key never reaches the log', () {
      const pem = '-----BEGIN OPENSSH PRIVATE KEY-----\n'
          'b3BlbnNzaC1rZXktdjEAAAAA\n'
          '-----END OPENSSH PRIVATE KEY-----';
      expect(SafeLog.redact('key=$pem'), isNot(contains('b3BlbnNz')));
    });
  });

  group('event ring', () {
    test('events are redacted JSON lines', () {
      SafeLog.event(
        'ssh.connect.failed',
        fields: {
          'host': 'h1',
          'port': 2255,
          'token': 'sk-abcdefghijklmnopqrstuvwxyz0123',
        },
        error: Exception('refused'),
      );
      final line = SafeLog.diagnosticsText();
      final decoded = jsonDecode(line) as Map<String, dynamic>;
      expect(decoded['c'], 'ssh.connect.failed');
      expect(decoded['host'], 'h1');
      expect(decoded['port'], 2255);
      expect(decoded['token'], '[REDACTED]');
      expect(decoded['err'], contains('refused'));
      expect(decoded['t'], isNotNull);
    });

    test('the ring stays inside its byte budget and keeps the newest', () {
      // ~3x the budget, so the oldest entries must have been dropped.
      final filler = 'x' * 20000;
      for (var i = 0; i < 300; i++) {
        SafeLog.event('bulk', fields: {'i': i, 'pad': filler});
      }
      expect(SafeLog.bufferedBytes, lessThanOrEqualTo(SafeLog.ringBudgetBytes));
      expect(SafeLog.bufferedEventCount, lessThan(300));
      expect(SafeLog.diagnosticsText(), contains('"i":299'));
      expect(SafeLog.diagnosticsText(), isNot(contains('"i":0,')));
    });
  });
}
