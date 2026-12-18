import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileMode, IOSink;

import 'package:flutter/foundation.dart';

/// Logging helpers that never emit secrets (PEM, keys, tokens).
abstract final class SafeLog {
  static final _secretPatterns = <RegExp>[
    RegExp(
      '-----BEGIN[^-]*PRIVATE KEY-----[\\s\\S]*?-----END[^-]*PRIVATE KEY-----',
    ),
    RegExp(r'cursor_[A-Za-z0-9_\-]{20,}'),
    RegExp(r'sk-[A-Za-z0-9_\-]{20,}'),
    // Google API keys (Cloud Speech) — these used to survive redaction.
    RegExp(r'AIza[0-9A-Za-z\-_]{30,}'),
    // Deepgram keys are bare hex-40, so nothing but the shape identifies them.
    RegExp(r'\b[0-9a-f]{40}\b'),
    RegExp(r'(api[_-]?key|password|passphrase|secret)\s*[:=]\s*\S+', caseSensitive: false),
  ];

  static String redact(String input) {
    var out = input;
    for (final pattern in _secretPatterns) {
      out = out.replaceAll(pattern, '[REDACTED]');
    }
    return out;
  }

  /// Debug-only developer trace. Discarded in release by design — use [event]
  /// for anything an incident would need to reconstruct.
  static void d(String message, [Object? error, StackTrace? stack]) {
    if (!kDebugMode) return;
    final text = redact(message);
    if (error != null) {
      debugPrint('$text | error=${redact(error.toString())}');
    } else {
      debugPrint(text);
    }
    if (stack != null) {
      debugPrint(stack.toString());
    }
  }

  // ---------------------------------------------------------------------
  // Release diagnostics
  // ---------------------------------------------------------------------

  /// Roughly how much redacted event text to keep resident (bytes).
  static const int ringBudgetBytes = 2 * 1024 * 1024;

  /// Rotate the on-disk log once it passes this, keeping one previous file.
  static const int fileRotateBytes = 1024 * 1024;

  static final List<String> _ring = <String>[];
  static int _ringBytes = 0;

  static File? _file;
  static IOSink? _sink;
  static int _fileBytes = 0;

  /// Start appending events to [path] (and its `.1` rollover).
  ///
  /// Opt-in rather than automatic so unit tests and the file picker never
  /// touch the filesystem just by logging.
  static Future<void> enableFileSink(String path) async {
    if (_file?.path == path) return;
    await disableFileSink();
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      _fileBytes = await file.exists() ? await file.length() : 0;
      _file = file;
      _sink = file.openWrite(mode: FileMode.append);
    } catch (e) {
      // A diagnostics log that cannot be opened must not break the app.
      _file = null;
      _sink = null;
      d('diagnostics file sink unavailable', e);
    }
  }

  static Future<void> disableFileSink() async {
    final sink = _sink;
    _sink = null;
    _file = null;
    _fileBytes = 0;
    if (sink == null) return;
    try {
      await sink.flush();
      await sink.close();
    } catch (_) {}
  }

  /// Record one structured, redacted event. On in release builds.
  ///
  /// [code] is a short stable identifier (`ssh.connect.failed`) so a line can
  /// be grepped without matching free text that changes between releases.
  static void event(
    String code, {
    Map<String, Object?> fields = const {},
    Object? error,
  }) {
    final line = _encode(code, fields, error);
    _appendToRing(line);
    _appendToFile(line);
    if (kDebugMode) debugPrint(line);
  }

  static String _encode(
    String code,
    Map<String, Object?> fields,
    Object? error,
  ) {
    final payload = <String, Object?>{
      't': DateTime.now().toUtc().toIso8601String(),
      'c': code,
    };
    fields.forEach((key, value) {
      if (value == null) return;
      payload[key] = value is num || value is bool ? value : '$value';
    });
    if (error != null) payload['err'] = error.toString();
    String encoded;
    try {
      encoded = jsonEncode(payload);
    } catch (_) {
      // A field whose toString throws must not lose the event.
      encoded = jsonEncode({'t': payload['t'], 'c': code, 'err': 'unencodable'});
    }
    return redact(encoded);
  }

  static void _appendToRing(String line) {
    _ring.add(line);
    _ringBytes += line.length + 1;
    while (_ringBytes > ringBudgetBytes && _ring.length > 1) {
      final dropped = _ring.removeAt(0);
      _ringBytes -= dropped.length + 1;
    }
  }

  static void _appendToFile(String line) {
    final sink = _sink;
    final file = _file;
    if (sink == null || file == null) return;
    try {
      sink.writeln(line);
      _fileBytes += line.length + 1;
      if (_fileBytes > fileRotateBytes) {
        unawaited(_rotate(file));
      }
    } catch (e) {
      _sink = null;
      _file = null;
      d('diagnostics write failed', e);
    }
  }

  static Future<void> _rotate(File file) async {
    final sink = _sink;
    _sink = null;
    try {
      await sink?.flush();
      await sink?.close();
      final previous = File('${file.path}.1');
      if (await previous.exists()) await previous.delete();
      if (await file.exists()) await file.rename(previous.path);
    } catch (e) {
      d('diagnostics rotate failed', e);
    }
    try {
      _sink = file.openWrite(mode: FileMode.append);
      _fileBytes = 0;
    } catch (e) {
      _file = null;
      d('diagnostics reopen failed', e);
    }
  }

  /// Everything still in the ring, oldest first — what "Copy diagnostics" sends.
  static String diagnosticsText() => _ring.join('\n');

  static int get bufferedEventCount => _ring.length;

  static int get bufferedBytes => _ringBytes;

  @visibleForTesting
  static void resetForTest() {
    _ring.clear();
    _ringBytes = 0;
  }
}
