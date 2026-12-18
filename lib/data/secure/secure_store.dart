import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../services/local_host_bootstrap.dart';
import 'safe_log.dart';

/// Secrets storage.
///
/// - **Android / iOS:** platform keystore / keychain.
/// - **Windows:** DPAPI, **Linux:** libsecret — both via `FlutterSecureStorage`.
/// - **macOS only:** mode-0600 files under Application Support. Unsigned macOS
///   builds spam Keychain password dialogs (-128 / -34018 / -25308), so that
///   one platform never touches Keychain and the OS never asks.
///
/// The file fallback used to cover all three desktops, which left SSH private
/// keys and host passwords as plaintext files on Windows and Linux even though
/// both have a working OS keystore in the dependency tree.
class SecureStore {
  SecureStore({FlutterSecureStorage? storage})
    : _storage =
          storage ??
          const FlutterSecureStorage(
            aOptions: AndroidOptions(encryptedSharedPreferences: true),
            iOptions: IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            ),
          );

  static const _sshPrivateKey = 'ssh_private_key';
  static const _sshPassphrase = 'ssh_key_passphrase';
  static const _cursorApiKey = 'cursor_api_key';
  static const _anthropicApiKey = 'anthropic_api_key';
  static const _openAiApiKey = 'openai_api_key';
  static const _gcpSpeechApiKey = 'gcp_speech_api_key';
  static const _gcpSpeechLanguage = 'gcp_speech_language';
  static const _deepgramApiKey = 'deepgram_api_key';
  static const _deepgramSttModel = 'deepgram_stt_model';
  static const _deepgramTtsModel = 'deepgram_tts_model';
  static const _deepgramLanguage = 'deepgram_language';
  static const _archonMicDevice = 'archon_mic_device';
  static const _hostPasswordPrefix = 'host_password_';
  static const _mcpEnvPrefix = 'mcp_env_';

  /// Storage key for one MCP server's `env` value.
  ///
  /// The env key is base64url-encoded because on desktop this becomes a
  /// filename, and an MCP env key is free-form user input.
  static String mcpEnvKey(String mcpId, String envKey) =>
      '$_mcpEnvPrefix${mcpId}_${base64Url.encode(utf8.encode(envKey))}';

  /// API tokens live in MCP `env` far more often than not, and `env_json` is
  /// plaintext in `~/Documents/agentic_phone.db`. Only the *keys* stay there.
  Future<void> saveMcpEnvValue(String mcpId, String envKey, String value) =>
      _write(mcpEnvKey(mcpId, envKey), value);

  Future<String?> readMcpEnvValue(String mcpId, String envKey) =>
      _read(mcpEnvKey(mcpId, envKey));

  Future<void> deleteMcpEnvValue(String mcpId, String envKey) =>
      _delete(mcpEnvKey(mcpId, envKey));

  final FlutterSecureStorage _storage;

  /// macOS and web use files. Everything else uses the OS keystore unless a
  /// write fails once.
  bool? _useFileFallback = prefersFileBackend(
    isWeb: kIsWeb,
    isMacOS: !kIsWeb && Platform.isMacOS,
  )
      ? true
      : null;

  /// Which platforms store secrets as files rather than in the OS keystore.
  ///
  /// Only macOS: its Keychain refuses an ad-hoc-signed build with -25308 and
  /// prompts on every access. Windows (DPAPI) and Linux (libsecret) work.
  @visibleForTesting
  static bool prefersFileBackend({
    required bool isWeb,
    required bool isMacOS,
  }) => isWeb || isMacOS;

  Future<void> saveSshPrivateKey(String pem) =>
      _write(_sshPrivateKey, pem.trim());

  Future<String?> readSshPrivateKey() => _read(_sshPrivateKey);

  Future<void> clearSshPrivateKey() async {
    await _delete(_sshPrivateKey);
    await _delete(_sshPassphrase);
  }

  Future<void> saveSshPassphrase(String? passphrase) async {
    if (passphrase == null || passphrase.isEmpty) {
      await _delete(_sshPassphrase);
      return;
    }
    await _write(_sshPassphrase, passphrase);
  }

  Future<String?> readSshPassphrase() => _read(_sshPassphrase);

  Future<bool> hasSshPrivateKey() async {
    final value = await readSshPrivateKey();
    return value != null && value.trim().isNotEmpty;
  }

  static String _hostPasswordKey(String hostId) =>
      '$_hostPasswordPrefix$hostId';

  /// Per-host SSH password (never stored in SQLite).
  Future<void> saveHostPassword(String hostId, String? password) async {
    final key = _hostPasswordKey(hostId);
    if (password == null || password.isEmpty) {
      await _delete(key);
      return;
    }
    await _write(key, password);
  }

  Future<String?> readHostPassword(String hostId) =>
      _read(_hostPasswordKey(hostId));

  Future<bool> hasHostPassword(String hostId) async {
    final value = await readHostPassword(hostId);
    return value != null && value.isNotEmpty;
  }

  Future<void> clearHostPassword(String hostId) =>
      _delete(_hostPasswordKey(hostId));

  /// True when we can open SSH to [hostId]: either a global key or a host password.
  Future<bool> canAuthenticateToHost(String? hostId) async {
    if (hostId != null && await hasHostPassword(hostId)) return true;
    if (await hasSshPrivateKey()) return true;
    // Local this-computer host can use ~/.ssh/id_* without Connect.
    if (hostId == kLocalThisComputerHostId) {
      final pem = await readDefaultSshPrivateKeyPem();
      return pem != null && pem.trim().isNotEmpty;
    }
    return false;
  }

  Future<void> saveCursorApiKey(String? key) async {
    if (key == null || key.trim().isEmpty) {
      await _delete(_cursorApiKey);
      return;
    }
    await _write(_cursorApiKey, key.trim());
  }

  Future<String?> readCursorApiKey() => _read(_cursorApiKey);

  Future<bool> hasCursorApiKey() async {
    final value = await readCursorApiKey();
    return value != null && value.trim().isNotEmpty;
  }

  Future<void> saveAnthropicApiKey(String? key) async {
    if (key == null || key.trim().isEmpty) {
      await _delete(_anthropicApiKey);
      return;
    }
    await _write(_anthropicApiKey, key.trim());
  }

  Future<String?> readAnthropicApiKey() => _read(_anthropicApiKey);

  Future<bool> hasAnthropicApiKey() async {
    final value = await readAnthropicApiKey();
    return value != null && value.trim().isNotEmpty;
  }

  Future<void> saveOpenAiApiKey(String? key) async {
    if (key == null || key.trim().isEmpty) {
      await _delete(_openAiApiKey);
      return;
    }
    await _write(_openAiApiKey, key.trim());
  }

  Future<String?> readOpenAiApiKey() => _read(_openAiApiKey);

  Future<bool> hasOpenAiApiKey() async {
    final value = await readOpenAiApiKey();
    return value != null && value.trim().isNotEmpty;
  }

  Future<void> saveGcpSpeechApiKey(String? key) async {
    if (key == null || key.trim().isEmpty) {
      await _delete(_gcpSpeechApiKey);
      return;
    }
    await _write(_gcpSpeechApiKey, key.trim());
  }

  /// Gemini key from Connect, else `GEMINI_API_KEY` env / project `.env` (dev).
  Future<String?> readGcpSpeechApiKey() async {
    final stored = await _read(_gcpSpeechApiKey);
    if (stored != null && stored.trim().isNotEmpty) return stored.trim();
    return _devFallbackKey('GEMINI_API_KEY');
  }

  /// A key from the process environment or a project `.env`, **debug only**.
  ///
  /// A release build has no business reading `.env` out of its working
  /// directory: on desktop that is wherever the user launched the app from, so
  /// any folder could feed it a key — and a shipped app that silently picks up
  /// an environment variable makes "which key am I billing?" unanswerable.
  Future<String?> _devFallbackKey(String name) async {
    if (!kDebugMode) return null;
    final fromEnv = Platform.environment[name]?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
    return _readDotEnvValue(name);
  }

  Future<bool> hasGcpSpeechApiKey() async {
    final value = await readGcpSpeechApiKey();
    return value != null && value.trim().isNotEmpty;
  }

  /// Best-effort `KEY=value` from a local `.env` (flutter run / tests only).
  /// Reached through [_devFallbackKey], which gates it on [kDebugMode].
  Future<String?> _readDotEnvValue(String key) async {
    try {
      for (final path in ['.env', '../.env']) {
        final f = File(path);
        if (!await f.exists()) continue;
        for (final line in await f.readAsLines()) {
          final t = line.trim();
          if (t.isEmpty || t.startsWith('#')) continue;
          final i = t.indexOf('=');
          if (i <= 0) continue;
          if (t.substring(0, i).trim() != key) continue;
          var v = t.substring(i + 1).trim();
          if ((v.startsWith('"') && v.endsWith('"')) ||
              (v.startsWith("'") && v.endsWith("'"))) {
            v = v.substring(1, v.length - 1);
          }
          if (v.isNotEmpty) return v;
        }
      }
    } catch (e) {
      SafeLog.d('dotenv read failed', e);
    }
    return null;
  }

  Future<void> saveDeepgramApiKey(String? key) async {
    if (key == null || key.trim().isEmpty) {
      await _delete(_deepgramApiKey);
      return;
    }
    await _write(_deepgramApiKey, key.trim());
  }

  /// Deepgram key from Archon settings, else `DEEPGRAM_API_KEY` env / `.env`.
  Future<String?> readDeepgramApiKey() async {
    final stored = await _read(_deepgramApiKey);
    if (stored != null && stored.trim().isNotEmpty) return stored.trim();
    return _devFallbackKey('DEEPGRAM_API_KEY');
  }

  Future<bool> hasDeepgramApiKey() async {
    final value = await readDeepgramApiKey();
    return value != null && value.trim().isNotEmpty;
  }

  Future<void> saveDeepgramSttModel(String? model) =>
      _writeOrClear(_deepgramSttModel, model);
  Future<String?> readDeepgramSttModel() => _read(_deepgramSttModel);

  Future<void> saveDeepgramTtsModel(String? model) =>
      _writeOrClear(_deepgramTtsModel, model);
  Future<String?> readDeepgramTtsModel() => _read(_deepgramTtsModel);

  /// BCP-47 tag Deepgram transcribes in; null lets Deepgram detect.
  Future<void> saveDeepgramLanguage(String? code) =>
      _writeOrClear(_deepgramLanguage, code);
  Future<String?> readDeepgramLanguage() => _read(_deepgramLanguage);

  /// The microphone Archon records from; null records from the system default.
  Future<void> saveArchonMicDevice(String? id) =>
      _writeOrClear(_archonMicDevice, id);
  Future<String?> readArchonMicDevice() => _read(_archonMicDevice);

  Future<void> _writeOrClear(String key, String? value) async {
    if (value == null || value.trim().isEmpty) {
      await _delete(key);
      return;
    }
    await _write(key, value.trim());
  }

  Future<void> saveGcpSpeechLanguage(String? code) async {
    if (code == null || code.trim().isEmpty) {
      await _delete(_gcpSpeechLanguage);
      return;
    }
    await _write(_gcpSpeechLanguage, code.trim());
  }

  Future<String> readGcpSpeechLanguage() async {
    final v = await _read(_gcpSpeechLanguage);
    if (v == null || v.trim().isEmpty) return 'en-US';
    return v.trim();
  }

  Future<void> _write(String key, String value) async {
    if (await _shouldUseFileFallback()) {
      await _fileWrite(key, value);
      return;
    }
    try {
      await _storage.write(key: key, value: value);
    } catch (e) {
      SafeLog.d('Keystore write failed, switching to file fallback', e);
      _useFileFallback = true;
      await _fileWrite(key, value);
    }
  }

  Future<String?> _read(String key) async {
    if (await _shouldUseFileFallback()) {
      return _fileRead(key);
    }
    try {
      final value = await _storage.read(key: key);
      if (value != null) return value;
      return await _adoptLegacyFileSecret(key);
    } catch (e) {
      SafeLog.d('Keystore read failed, switching to file fallback', e);
      _useFileFallback = true;
      return _fileRead(key);
    }
  }

  /// Move a Windows/Linux secret written by the old file fallback into the OS
  /// keystore, once, on first read.
  ///
  /// Without this, switching those platforms to DPAPI/libsecret would read as
  /// "your SSH key is gone" to everyone who already had one.
  Future<String?> _adoptLegacyFileSecret(String key) async {
    if (kIsWeb || !(Platform.isWindows || Platform.isLinux)) return null;
    try {
      final file = await _secretFile(key);
      if (!await file.exists()) return null;
      final value = await file.readAsString();
      if (value.isEmpty) return null;
      await _storage.write(key: key, value: value);
      await file.delete();
      SafeLog.d('Moved a file-stored secret into the OS keystore');
      return value;
    } catch (e) {
      SafeLog.d('legacy file secret adoption failed', e);
      return null;
    }
  }

  Future<void> _delete(String key) async {
    if (await _shouldUseFileFallback()) {
      await _fileDelete(key);
      return;
    }
    try {
      await _storage.delete(key: key);
    } catch (e) {
      SafeLog.d('Keystore delete ignored', e);
      _useFileFallback = true;
      await _fileDelete(key);
    }
  }

  Future<bool> _shouldUseFileFallback() async {
    if (_useFileFallback != null) return _useFileFallback!;
    if (kIsWeb) {
      _useFileFallback = true;
      return true;
    }
    // Phone OS, Windows, Linux: keystore. macOS and web are decided in the
    // field initializer ([prefersFileBackend]).
    _useFileFallback = false;
    return false;
  }

  Future<File> _secretFile(String key) async {
    final dir = await getApplicationSupportDirectory();
    final secretsDir = Directory(p.join(dir.path, 'secrets'));
    if (!await secretsDir.exists()) {
      await secretsDir.create(recursive: true);
      if (!Platform.isWindows) {
        await Process.run('chmod', ['700', secretsDir.path]);
      }
    }
    await (_legacyMigration ??= migrateLegacyWindowsSecrets(dir, secretsDir));
    return File(p.join(secretsDir.path, key));
  }

  Future<void>? _legacyMigration;

  /// Windows keys Application Support by the exe's ProductName, so renaming
  /// `agent_dock` to AgentHorde moved it to a new, empty folder and the
  /// app lost its SSH key and host passwords. Copy them across once; files
  /// already in the new folder win.
  @visibleForTesting
  static Future<void> migrateLegacyWindowsSecrets(
    Directory supportDir,
    Directory secretsDir,
  ) async {
    if (!Platform.isWindows) return;
    final marker = File(p.join(secretsDir.path, '.migrated_from_agent_dock'));
    final legacy = Directory(
      p.join(p.dirname(supportDir.path), 'agent_dock', 'secrets'),
    );
    try {
      if (await marker.exists() || !await legacy.exists()) return;
      await for (final entity in legacy.list()) {
        if (entity is! File) continue;
        final target = File(p.join(secretsDir.path, p.basename(entity.path)));
        if (await target.exists()) continue;
        await entity.copy(target.path);
      }
      await marker.writeAsString('');
      SafeLog.d('Copied secrets from the pre-rename agent_dock folder');
    } catch (e) {
      SafeLog.d('legacy secrets migration failed', e);
    }
  }

  Future<void> _fileWrite(String key, String value) async {
    final file = await _secretFile(key);
    await file.writeAsString(value, flush: true);
    if (!Platform.isWindows) {
      // An unchecked chmod left the file at the umask default (0644) and
      // reported success — every other account on the machine could read the
      // SSH private key. Fail the write instead of lying about it.
      final result = await Process.run('chmod', ['600', file.path]);
      if (result.exitCode != 0) {
        await file.delete().catchError((_) => file);
        throw StateError(
          'Could not restrict permissions on the secrets file; '
          'nothing was stored (chmod exit ${result.exitCode}).',
        );
      }
    }
  }

  Future<String?> _fileRead(String key) async {
    final file = await _secretFile(key);
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  Future<void> _fileDelete(String key) async {
    final file = await _secretFile(key);
    if (await file.exists()) {
      await file.delete();
    }
  }
}
