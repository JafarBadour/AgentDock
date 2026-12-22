import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/secure/safe_log.dart';

/// Top-level entry for the Android/iOS foreground-task isolate.
@pragma('vm:entry-point')
void agentDockForegroundCallback() {
  FlutterForegroundTask.setTaskHandler(_AgentDockKeepAliveHandler());
}

class _AgentDockKeepAliveHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  /// Periodic tick — keeps OEMs from freezing a "silent" foreground service.
  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}

  @override
  void onNotificationPressed() {
    FlutterForegroundTask.launchApp('/');
  }
}

/// Pedometer-style background stay-alive for agent SSH bridges.
///
/// Runs a persistent foreground notification (like fitness trackers) so Android
/// does not freeze the process when you leave the app. Default: on for phones.
class BackgroundKeepAlive {
  static const prefKey = 'run_in_background';

  bool _initialized = false;
  bool _holding = false;
  int _sessionCount = 0;

  /// Live browser tunnels by host id — see [setTunnelActive].
  final Map<String, String> _tunnelLabels = {};

  /// One line for the notification, or null when no tunnel is up.
  String? get _tunnelLabel {
    if (_tunnelLabels.isEmpty) return null;
    if (_tunnelLabels.length == 1) return _tunnelLabels.values.first;
    return '${_tunnelLabels.length} host tunnels';
  }

  /// True when lifecycle pause should leave SSH/ACP bridges alone.
  bool get canSurviveBackground {
    if (kIsWeb) return false;
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      return true;
    }
    return _holding;
  }

  bool get isHolding => _holding;

  bool get isMobile =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// Default on for phones — same idea as a pedometer always tracking.
  Future<bool> isEnabled() async {
    if (!isMobile) return true;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(prefKey) ?? true;
  }

  /// Apply the "Run in background" setting; true when it is really in effect.
  ///
  /// Turning it on can fail — a denied notification permission or an OEM that
  /// refuses the foreground service. The Settings switch used to flip to On
  /// regardless, so the user believed agents would survive a home-button press
  /// when nothing was holding the process.
  Future<bool> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKey, enabled);
    if (enabled) {
      return ensureRunning();
    }
    if (_tunnelLabel == null) {
      await release();
    } else {
      // A live browser tunnel still needs the foreground service.
      await hold(sessionCount: _sessionCount);
    }
    return true;
  }

  /// True when the OS will let us show the persistent notification.
  Future<bool> hasNotificationPermission() async {
    if (!isMobile) return true;
    try {
      final permission =
          await FlutterForegroundTask.checkNotificationPermission();
      return permission == NotificationPermission.granted;
    } catch (e) {
      SafeLog.d('notification permission check failed', e);
      return false;
    }
  }

  /// Ask for the notification permission the foreground service needs.
  Future<bool> requestNotificationPermission() async {
    if (!isMobile) return true;
    try {
      final result = await FlutterForegroundTask.requestNotificationPermission();
      return result == NotificationPermission.granted;
    } catch (e) {
      SafeLog.d('notification permission request failed', e);
      return false;
    }
  }

  /// Keep the process alive while a host's browser tunnel is listening.
  ///
  /// Keyed by host so several tunnels can be up at once without the last one
  /// to report clearing the hold the others still need.
  Future<bool> setTunnelActive(String hostId, String? endpointLabel) async {
    if (endpointLabel == null) {
      _tunnelLabels.remove(hostId);
    } else {
      _tunnelLabels[hostId] = endpointLabel;
    }
    if (_tunnelLabel != null) {
      // Force hold even if the user turned "Run in background" off — otherwise
      // Android kills the proxy listener the moment the screen goes off and
      // the page the user is reading stops loading.
      return hold(sessionCount: _sessionCount, force: true);
    }
    if (!await isEnabled() && _sessionCount <= 0) {
      await release();
      return false;
    }
    return hold(sessionCount: _sessionCount);
  }

  Future<void> init() async {
    if (_initialized || kIsWeb) return;
    if (!isMobile) {
      _initialized = true;
      return;
    }

    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'agent_dock_bridge',
        channelName: 'Background agent bridge',
        channelDescription:
            'Keeps AgentHorde running so agents stay connected when you leave the app.',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        // Heartbeat so aggressive OEMs treat us like a fitness tracker, not idle.
        eventAction: ForegroundTaskEventAction.repeat(30000),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    _initialized = true;
  }

  /// Start on launch when the setting is on (does not wait for an agent).
  Future<bool> ensureRunning() async {
    if (_tunnelLabel != null) {
      return hold(sessionCount: _sessionCount, force: true);
    }
    if (!await isEnabled()) return false;
    return hold(sessionCount: _sessionCount);
  }

  /// Refresh the notification for the current agent count; keep running even at 0.
  Future<bool> sync({required int sessionCount}) async {
    _sessionCount = sessionCount;
    if (_tunnelLabel != null) {
      return hold(sessionCount: sessionCount, force: true);
    }
    if (!await isEnabled()) {
      await release();
      return false;
    }
    return hold(sessionCount: sessionCount);
  }

  Future<bool> hold({required int sessionCount, bool force = false}) async {
    _sessionCount = sessionCount;
    if (kIsWeb) return false;
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      _holding = true;
      return true;
    }
    if (!isMobile) return false;
    if (!force && !await isEnabled() && _tunnelLabel == null) {
      return false;
    }

    await init();
    await _requestPermissions();

    final (title, text) = _copyFor(sessionCount);

    try {
      final ServiceRequestResult result;
      if (await FlutterForegroundTask.isRunningService) {
        result = await FlutterForegroundTask.updateService(
          notificationTitle: title,
          notificationText: text,
        );
      } else {
        result = await FlutterForegroundTask.startService(
          serviceTypes: const [ForegroundServiceTypes.dataSync],
          serviceId: 2601,
          notificationTitle: title,
          notificationText: text,
          callback: agentDockForegroundCallback,
        );
      }
      if (result is ServiceRequestFailure) {
        // Why "Run in background" can read Off right after the user set it.
        SafeLog.event(
          'keepalive.refused',
          fields: {'sessions': sessionCount, 'tunnels': _tunnelLabels.length},
          error: result.error,
        );
        _holding = false;
        return false;
      }
      _holding = true;
      return true;
    } catch (e) {
      SafeLog.event(
        'keepalive.start.failed',
        fields: {'sessions': sessionCount},
        error: e,
      );
      _holding = false;
      return false;
    }
  }

  (String, String) _copyFor(int sessionCount) {
    final tunnel = _tunnelLabel;
    if (tunnel != null) {
      return (
        'AgentHorde · browser tunnel',
        tunnel,
      );
    }
    if (sessionCount <= 0) {
      return (
        'AgentHorde is running',
        'Background mode on — agents reconnect instantly',
      );
    }
    if (sessionCount == 1) {
      return (
        'AgentHorde · 1 agent live',
        'Connected in the background',
      );
    }
    return (
      'AgentHorde · $sessionCount agents live',
      'Connected in the background',
    );
  }

  Future<void> release() async {
    _holding = false;
    if (kIsWeb) return;
    if (!isMobile) return;
    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
    } catch (e) {
      SafeLog.d('foreground keep-alive stop error', e);
    }
  }

  Future<void> _requestPermissions() async {
    final permission =
        await FlutterForegroundTask.checkNotificationPermission();
    if (permission != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }
    if (Platform.isAndroid) {
      if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
        await FlutterForegroundTask.requestIgnoreBatteryOptimization();
      }
    }
  }
}
