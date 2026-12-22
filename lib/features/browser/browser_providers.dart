import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show immutable, kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/models/browser.dart';
import '../../data/models/browser_visit.dart';
import '../../data/models/host.dart';
import 'inapp_web_surface.dart';
import 'web_surface.dart';

/// True where the in-app browser can actually exit through a host.
///
/// Android only: the WebView proxy override has no macOS/Windows/Linux
/// equivalent, so those platforms get the list and the history and hand the
/// page to the system browser.
bool get hostBrowsingSupported => !kIsWeb && Platform.isAndroid;

/// The web view implementation. Overridden with a fake in widget tests.
final webSurfaceFactoryProvider = Provider<WebSurfaceFactory>(
  (ref) => const InAppWebSurfaceFactory(),
);

/// The app-wide WebView proxy override — one host live at a time.
final hostProxyBinderProvider = Provider<HostProxyBinder>((ref) {
  if (!hostBrowsingSupported) return const NoHostProxyBinder();
  return AndroidHostProxyBinder();
});

/// Every browser, grouped by the host it belongs to.
///
/// Hosts with no browsers are still listed: the Browser tab is where you go
/// to make one, so an empty host needs its "+ New browser" row.
final browsersByHostProvider =
    FutureProvider.autoDispose<List<HostBrowsers>>((ref) async {
  final db = ref.watch(appDatabaseProvider);
  ref.watch(browsersTickProvider);
  final hosts = await db.listHosts();
  final browsers = await db.listBrowsers();
  return [
    for (final host in hosts)
      HostBrowsers(
        host: host,
        browsers: browsers.where((b) => b.hostId == host.id).toList(),
      ),
  ];
});

/// One host and the browsers on it.
class HostBrowsers {
  const HostBrowsers({required this.host, required this.browsers});

  final Host host;
  final List<Browser> browsers;
}

/// Bumped when a browser is created, renamed, navigated or deleted.
final browsersTickProvider = StateProvider<int>((ref) => 0);

/// Per-host history, newest first, filtered by what is typed in the URL bar.
final browserHistoryProvider = FutureProvider.autoDispose
    .family<List<BrowserVisit>, BrowserHistoryQuery>((ref, query) {
  ref.watch(browsersTickProvider);
  return ref
      .watch(appDatabaseProvider)
      .listBrowserHistory(query.hostId, query: query.text, limit: 30);
});

@immutable
class BrowserHistoryQuery {
  const BrowserHistoryQuery(this.hostId, this.text);

  final String hostId;
  final String text;

  @override
  bool operator ==(Object other) =>
      other is BrowserHistoryQuery &&
      other.hostId == hostId &&
      other.text == text;

  @override
  int get hashCode => Object.hash(hostId, text);
}
