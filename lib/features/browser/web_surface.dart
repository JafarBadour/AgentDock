import 'package:flutter/widgets.dart';

/// Drives the page: what the back / forward / reload buttons call.
abstract class WebSurfaceController {
  Future<void> load(String url);
  Future<void> goBack();
  Future<void> goForward();
  Future<void> reload();
}

/// What the page tells the screen.
class WebSurfaceEvents {
  const WebSurfaceEvents({
    required this.onReady,
    required this.onNavigated,
    required this.onTitle,
    required this.onProgress,
    required this.onNavState,
    required this.onError,
  });

  /// The controller, once the platform view exists.
  final void Function(WebSurfaceController controller) onReady;

  /// A *committed* navigation: this is what moves the URL bar and what gets
  /// written to history. Not called for a request that never loaded.
  final void Function(String url) onNavigated;

  final void Function(String title) onTitle;

  /// 0-100. The screen shows a bar until it reaches 100.
  final void Function(int percent) onProgress;

  final void Function({required bool canGoBack, required bool canGoForward})
      onNavState;

  final void Function(String message) onError;
}

/// Builds the platform web view.
///
/// Behind an interface because `flutter_inappwebview` registers a platform
/// view and cannot be built under `flutter test` — every widget test of the
/// browser screen substitutes a fake through [webSurfaceFactoryProvider].
abstract class WebSurfaceFactory {
  /// True when pages built here really do leave via the host's tunnel.
  ///
  /// Android only: `setProxyOverride` has no macOS/Windows/Linux equivalent,
  /// so on desktop the browser can only hand URLs to the system browser.
  bool get canProxyThroughHost;

  Widget build(
    BuildContext context, {
    required String initialUrl,
    required WebSurfaceEvents events,
  });
}

/// Points every WebView in the app at a host's local proxy port.
///
/// **The override is global to the process, not per view.** Android's
/// `ProxyController` configures the whole app's WebView stack, so only one
/// host can be live at a time: opening a browser on another host re-points
/// the proxy, and leaving the Browser tab clears it so nothing else in the
/// app quietly keeps routing through a host.
abstract class HostProxyBinder {
  /// True when this platform can route WebView traffic through the tunnel.
  bool get supported;

  /// The host whose tunnel the app's WebViews are currently using.
  String? get activeHostId;

  /// Route the app's WebViews through `127.0.0.1:[port]`; false if refused.
  Future<bool> pointAt({required String hostId, required int port});

  /// Stop routing through any host.
  Future<void> clear();
}

/// Desktop and tests: nothing to point anywhere.
class NoHostProxyBinder implements HostProxyBinder {
  const NoHostProxyBinder();

  @override
  bool get supported => false;

  @override
  String? get activeHostId => null;

  @override
  Future<bool> pointAt({required String hostId, required int port}) async =>
      false;

  @override
  Future<void> clear() async {}
}
