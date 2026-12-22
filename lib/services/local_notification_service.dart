import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../data/secure/safe_log.dart';

/// Local (not FCM) notifications when an assistant writes text.
class LocalNotificationService {
  LocalNotificationService();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  bool _ready = false;
  final Map<String, DateTime> _lastNotifyAt = {};

  Future<void> init() async {
    if (_ready) return;
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const ios = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );
    const mac = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );
    // Windows refuses to initialize without an identity; the GUID must stay
    // fixed so toasts keep grouping under the same app.
    const windows = WindowsInitializationSettings(
      appName: 'AgentHorde',
      appUserModelId: 'com.agenticphone.agentdock',
      guid: '3d43b973-853b-4f97-8894-1519e33d6976',
    );
    const init = InitializationSettings(
      android: android,
      iOS: ios,
      macOS: mac,
      windows: windows,
    );
    try {
      await _plugin.initialize(settings: init);
      if (Platform.isAndroid) {
        final androidPlugin = _plugin.resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
        await androidPlugin?.requestNotificationsPermission();
        await androidPlugin?.createNotificationChannel(
          const AndroidNotificationChannel(
            'agent_messages',
            'Agent messages',
            description: 'When an agent replies with text',
            importance: Importance.defaultImportance,
          ),
        );
        await androidPlugin?.createNotificationChannel(
          const AndroidNotificationChannel(
            'host_tunnel',
            'Browser tunnel',
            description: 'When a host browser tunnel drops or restores',
            importance: Importance.high,
          ),
        );
        // The old channel is still registered on every device that ran a
        // build with the VPN tab; left alone it keeps "VPN proxy" in the
        // system notification settings forever.
        await androidPlugin?.deleteNotificationChannel(channelId: 'vpn_proxy');
      }
      if (Platform.isIOS) {
        await _plugin
            .resolvePlatformSpecificImplementation<
                IOSFlutterLocalNotificationsPlugin>()
            ?.requestPermissions(alert: true, badge: true, sound: true);
      }
      if (Platform.isMacOS) {
        await _plugin
            .resolvePlatformSpecificImplementation<
                MacOSFlutterLocalNotificationsPlugin>()
            ?.requestPermissions(alert: true, badge: true, sound: true);
      }
      _ready = true;
    } catch (e) {
      SafeLog.d('local notifications init failed', e);
    }
  }

  /// Show a notification for assistant text (not tools / thoughts).
  Future<void> notifyAssistantText({
    required String chatId,
    required String title,
    required String snippet,
    required bool suppressBecauseFocused,
  }) async {
    if (suppressBecauseFocused) return;
    final text = snippet.trim();
    if (text.isEmpty) return;

    final now = DateTime.now();
    final last = _lastNotifyAt[chatId];
    // Coalesce streaming deltas into one alert every few seconds.
    if (last != null && now.difference(last) < const Duration(seconds: 8)) {
      return;
    }
    _lastNotifyAt[chatId] = now;

    await init();
    if (!_ready) return;

    final body = text.length > 180 ? '${text.substring(0, 180)}…' : text;
    final id = chatId.hashCode & 0x7fffffff;

    try {
      await _plugin.show(
        id: id,
        title: title.isEmpty ? 'AgentHorde' : title,
        body: body,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'agent_messages',
            'Agent messages',
            channelDescription: 'When an agent replies with text',
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
          ),
          iOS: DarwinNotificationDetails(),
          macOS: DarwinNotificationDetails(),
        ),
        payload: chatId,
      );
    } catch (e) {
      SafeLog.d('show notification failed', e);
    }
  }

  /// Host browser tunnel status (drop, restore).
  Future<void> notifyTunnelStatus({
    required String title,
    required String body,
  }) async {
    await init();
    if (!_ready) return;
    final text = body.trim();
    if (text.isEmpty) return;
    final clipped = text.length > 180 ? '${text.substring(0, 180)}…' : text;
    try {
      await _plugin.show(
        id: 2602,
        title: title,
        body: clipped,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            'host_tunnel',
            'Browser tunnel',
            channelDescription:
                'When a host browser tunnel drops or restores',
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: DarwinNotificationDetails(),
          macOS: DarwinNotificationDetails(),
        ),
        payload: 'browser',
      );
    } catch (e) {
      SafeLog.d('browser tunnel notification failed', e);
    }
  }
}
