import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import '../../data/models/browser.dart';
import '../../data/models/browser_visit.dart';
import '../../data/models/host.dart';
import '../../data/secure/safe_log.dart';
import '../../services/browser_tunnel_manager.dart';
import 'browser_providers.dart';
import 'browser_url_bar.dart';
import 'browsers_screen.dart' show HostTunnelChip;
import 'web_surface.dart';

/// One browser: a page that loads through its host's SSH tunnel.
class BrowserScreen extends ConsumerStatefulWidget {
  const BrowserScreen({super.key, required this.browserId});

  final String browserId;

  @override
  ConsumerState<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends ConsumerState<BrowserScreen> {
  Browser? _browser;
  Host? _host;
  WebSurfaceController? _controller;

  /// Held rather than read in [dispose], where `ref` is already gone.
  late final BrowserTunnelManager _manager;
  late final HostProxyBinder _binder;

  /// False until the proxy is pointed at this host. The web view is not
  /// built before then, so the very first request cannot leave the phone's
  /// own network while the user believes they are browsing from the host.
  bool _proxyReady = false;
  String? _setupError;
  String _url = '';
  String _title = '';
  int _progress = 100;
  bool _canGoBack = false;
  bool _canGoForward = false;
  String? _pageError;

  @override
  void initState() {
    super.initState();
    _manager = ref.read(browserTunnelManagerProvider);
    _binder = ref.read(hostProxyBinderProvider);
    unawaited(_open());
  }

  Future<void> _open() async {
    final db = ref.read(appDatabaseProvider);
    final browser = await db.getBrowser(widget.browserId);
    if (browser == null) {
      if (mounted) setState(() => _setupError = 'This browser is gone.');
      return;
    }
    final host = await db.getHost(browser.hostId);
    if (host == null) {
      if (mounted) {
        setState(() => _setupError = 'The host this browser belongs to is '
            'gone. Delete it from the Browser tab.');
      }
      return;
    }
    await db.touchBrowserOpened(browser.id);
    if (!mounted) return;
    setState(() {
      _browser = browser;
      _host = host;
      _url = browser.url;
      _title = browser.title;
    });

    try {
      final tunnel = await _manager.ensure(host);
      final ok = await _binder.pointAt(hostId: host.id, port: tunnel.port);
      if (!mounted) return;
      if (!ok) {
        setState(() => _setupError =
            'This device\'s WebView cannot be pointed at a proxy, so pages '
            'would load from the phone rather than ${host.displayLabel}. '
            'Needs Android 10 or a newer Android System WebView.');
        return;
      }
      setState(() => _proxyReady = true);
    } catch (e) {
      SafeLog.d('browser open failed', e);
      if (!mounted) return;
      setState(() => _setupError = '$e');
    }
  }

  @override
  void dispose() {
    final host = _host;
    if (host != null) {
      // The tunnel stays up for the manager's idle window — coming back to a
      // page should not cost another SSH login — but nothing else in the app
      // should keep routing through this host once the page is closed.
      _manager.release(host.id);
      unawaited(_binder.clear());
    }
    super.dispose();
  }

  Future<void> _navigate(String url) async {
    setState(() {
      _url = url;
      _pageError = null;
    });
    final controller = _controller;
    if (controller == null) return;
    await controller.load(url);
  }

  /// A navigation the web view says actually committed.
  Future<void> _onNavigated(String url) async {
    final browser = _browser;
    final host = _host;
    if (browser == null || host == null) return;
    if (url.isEmpty || url == 'about:blank') return;
    final changed = url != _url;
    if (mounted && changed) setState(() => _url = url);
    final db = ref.read(appDatabaseProvider);
    await db.setBrowserPage(browser.id, url: url, title: _title);
    await db.recordBrowserVisit(hostId: host.id, url: url, title: _title);
    ref.read(browsersTickProvider.notifier).state++;
  }

  Future<void> _onTitle(String title) async {
    final browser = _browser;
    if (browser == null || title == _title) return;
    if (mounted) setState(() => _title = title);
    if (_url.isEmpty) return;
    await ref
        .read(appDatabaseProvider)
        .setBrowserPage(browser.id, url: _url, title: title);
    ref.read(browsersTickProvider.notifier).state++;
  }

  @override
  Widget build(BuildContext context) {
    final host = _host;
    final status = host == null
        ? HostTunnelStatus.idle
        : ref.watch(browserTunnelManagerProvider).statusFor(host.id);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _title.isEmpty ? (host?.displayLabel ?? 'Browser') : _title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(3),
          child: _progress >= 100
              ? const SizedBox(height: 3)
              : LinearProgressIndicator(
                  value: _progress / 100,
                  minHeight: 3,
                ),
        ),
        actions: [
          if (host != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Center(
                child: HostTunnelChip(
                  status: status,
                  hostLabel: host.displayLabel,
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          BrowserUrlBar(
            url: _url,
            suggest: _suggest,
            onSubmit: _navigate,
            onOpenExternally: _url.isEmpty ? null : _openExternally,
          ),
          Expanded(child: _page()),
          _controls(),
        ],
      ),
    );
  }

  /// This host's history, filtered by what is in the URL field.
  Future<List<BrowserVisit>> _suggest(String query) async {
    final host = _host;
    if (host == null) return const [];
    return ref.read(appDatabaseProvider).listBrowserHistory(
          host.id,
          query: query,
          limit: 30,
        );
  }

  Widget _page() {
    final error = _setupError;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(error, textAlign: TextAlign.center),
        ),
      );
    }
    if (!_proxyReady) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_url.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('Tap the address bar to load a page.'),
        ),
      );
    }
    final factory = ref.watch(webSurfaceFactoryProvider);
    return Stack(
      children: [
        factory.build(
          context,
          initialUrl: _url,
          events: WebSurfaceEvents(
            onReady: (c) => _controller = c,
            onNavigated: (url) => unawaited(_onNavigated(url)),
            onTitle: (title) => unawaited(_onTitle(title)),
            onProgress: (p) {
              if (mounted && p != _progress) setState(() => _progress = p);
            },
            onNavState: ({required canGoBack, required canGoForward}) {
              if (!mounted) return;
              setState(() {
                _canGoBack = canGoBack;
                _canGoForward = canGoForward;
              });
            },
            onError: (message) {
              if (mounted) setState(() => _pageError = message);
            },
          ),
        ),
        if (_pageError != null)
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: Material(
              color: Theme.of(context).colorScheme.errorContainer,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Text(
                  _pageError!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _controls() {
    return SafeArea(
      top: false,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          IconButton(
            tooltip: 'Back',
            icon: const Icon(Icons.arrow_back),
            onPressed:
                _canGoBack ? () => unawaited(_controller!.goBack()) : null,
          ),
          IconButton(
            tooltip: 'Forward',
            icon: const Icon(Icons.arrow_forward),
            onPressed: _canGoForward
                ? () => unawaited(_controller!.goForward())
                : null,
          ),
          IconButton(
            tooltip: 'Reload',
            icon: const Icon(Icons.refresh),
            onPressed: _controller == null
                ? null
                : () => unawaited(_controller!.reload()),
          ),
        ],
      ),
    );
  }

  Future<void> _openExternally() async {
    try {
      await launchUrl(Uri.parse(_url), mode: LaunchMode.externalApplication);
    } catch (e) {
      SafeLog.d('open in system browser failed', e);
    }
  }
}
