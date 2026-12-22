import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../data/secure/safe_log.dart';
import 'web_surface.dart';

/// The real web view, on top of `flutter_inappwebview`.
class InAppWebSurfaceFactory implements WebSurfaceFactory {
  const InAppWebSurfaceFactory();

  @override
  bool get canProxyThroughHost => Platform.isAndroid;

  @override
  Widget build(
    BuildContext context, {
    required String initialUrl,
    required WebSurfaceEvents events,
  }) {
    return _InAppWebSurface(initialUrl: initialUrl, events: events);
  }
}

class _InAppWebSurface extends StatefulWidget {
  const _InAppWebSurface({required this.initialUrl, required this.events});

  final String initialUrl;
  final WebSurfaceEvents events;

  @override
  State<_InAppWebSurface> createState() => _InAppWebSurfaceState();
}

class _InAppWebSurfaceState extends State<_InAppWebSurface> {
  @override
  Widget build(BuildContext context) {
    final uri = WebUri(widget.initialUrl);
    return InAppWebView(
      initialUrlRequest: URLRequest(url: uri),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        transparentBackground: true,
        useShouldOverrideUrlLoading: false,
        mediaPlaybackRequiresUserGesture: true,
        supportZoom: true,
      ),
      onWebViewCreated: (controller) =>
          widget.events.onReady(_InAppController(controller)),
      onLoadStart: (_, _) => widget.events.onProgress(0),
      // onLoadStop / onUpdateVisitedHistory, not onLoadStart: only a
      // navigation that actually committed belongs in the URL bar and in the
      // host's history. A typo that never resolved is not a place you went.
      onLoadStop: (controller, url) async {
        if (url != null) widget.events.onNavigated(url.toString());
        widget.events.onProgress(100);
        await _reportNavState(controller);
      },
      onUpdateVisitedHistory: (controller, url, _) async {
        // Single-page apps change the address without a page load; without
        // this the URL bar would still show the page you arrived on.
        if (url != null) widget.events.onNavigated(url.toString());
        await _reportNavState(controller);
      },
      onTitleChanged: (_, title) {
        if (title != null && title.trim().isNotEmpty) {
          widget.events.onTitle(title.trim());
        }
      },
      onProgressChanged: (_, progress) => widget.events.onProgress(progress),
      onReceivedError: (_, request, error) {
        // Sub-resource failures are noise; only the page itself is worth a
        // message the user has to read.
        if (request.isForMainFrame != true) return;
        widget.events.onError(error.description);
      },
    );
  }

  Future<void> _reportNavState(InAppWebViewController controller) async {
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      if (!mounted) return;
      widget.events.onNavState(canGoBack: back, canGoForward: forward);
    } catch (e) {
      SafeLog.d('webview nav state failed', e);
    }
  }
}

class _InAppController implements WebSurfaceController {
  _InAppController(this._controller);

  final InAppWebViewController _controller;

  @override
  Future<void> load(String url) =>
      _controller.loadUrl(urlRequest: URLRequest(url: WebUri(url)));

  @override
  Future<void> goBack() => _controller.goBack();

  @override
  Future<void> goForward() => _controller.goForward();

  @override
  Future<void> reload() => _controller.reload();
}

/// Android's app-wide WebView proxy override.
///
/// One override for the whole process — see [HostProxyBinder]. Needs
/// WebView's PROXY_OVERRIDE feature (API 29+ / a recent WebView); where it is
/// missing we refuse rather than silently browse from the phone's own
/// network, which is the one thing this feature must never do.
class AndroidHostProxyBinder implements HostProxyBinder {
  String? _hostId;
  int? _port;

  @override
  bool get supported => Platform.isAndroid;

  @override
  String? get activeHostId => _hostId;

  @override
  Future<bool> pointAt({required String hostId, required int port}) async {
    if (!supported) return false;
    if (_hostId == hostId && _port == port) return true;
    try {
      final ok = await WebViewFeature.isFeatureSupported(
        WebViewFeature.PROXY_OVERRIDE,
      );
      if (!ok) return false;
      await ProxyController.instance().setProxyOverride(
        settings: ProxySettings(
          // socks5, not socks: Chromium reads a bare "socks://" as SOCKS4,
          // which dartssh2's dynamic forward does not speak — the page would
          // simply never load. SOCKS5 also resolves DNS at the host, so
          // names leave from there too.
          proxyRules: [ProxyRule(url: 'socks5://127.0.0.1:$port')],
          // Loopback is implicitly direct, which is what we want: the proxy
          // address itself must not be proxied.
          bypassRules: const [],
        ),
      );
      _hostId = hostId;
      _port = port;
      return true;
    } catch (e) {
      SafeLog.d('webview proxy override failed', e);
      return false;
    }
  }

  @override
  Future<void> clear() async {
    if (_hostId == null) return;
    _hostId = null;
    _port = null;
    if (!supported) return;
    try {
      await ProxyController.instance().clearProxyOverride();
    } catch (e) {
      SafeLog.d('webview proxy clear failed', e);
    }
  }
}
