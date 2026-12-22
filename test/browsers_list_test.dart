// The Browser tab, and the browser screen's wiring to a web view.
//
// flutter_inappwebview cannot be built under `flutter test`, so the screen
// talks to a WebSurfaceFactory and this substitutes a fake for it — that is
// the only way the "a committed navigation is persisted and remembered" path
// is testable at all.
import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/features/browser/browser_providers.dart';
import 'package:agenthorde/features/browser/browser_screen.dart';
import 'package:agenthorde/features/browser/browsers_screen.dart';
import 'package:agenthorde/features/browser/web_surface.dart';
import 'package:agenthorde/services/browser_tunnel_manager.dart';
import 'package:agenthorde/services/ssh_tunnel_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeSurfaceFactory implements WebSurfaceFactory {
  WebSurfaceEvents? events;
  final loads = <String>[];
  String? initialUrl;

  @override
  bool get canProxyThroughHost => true;

  @override
  Widget build(
    BuildContext context, {
    required String initialUrl,
    required WebSurfaceEvents events,
  }) {
    this.initialUrl = initialUrl;
    this.events = events;
    // onReady fires from the real view when the platform view exists.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => events.onReady(_FakeController(loads)),
    );
    return const Center(child: Text('fake-web-surface'));
  }
}

class _FakeController implements WebSurfaceController {
  _FakeController(this.loads);

  final List<String> loads;

  @override
  Future<void> load(String url) async => loads.add(url);

  @override
  Future<void> goBack() async {}

  @override
  Future<void> goForward() async {}

  @override
  Future<void> reload() async {}
}

class _FakeBinder implements HostProxyBinder {
  String? _hostId;
  final pointed = <String>[];

  @override
  bool get supported => true;

  @override
  String? get activeHostId => _hostId;

  @override
  Future<bool> pointAt({required String hostId, required int port}) async {
    _hostId = hostId;
    pointed.add('$hostId:$port');
    return true;
  }

  @override
  Future<void> clear() async => _hostId = null;
}

class _FakeEngine extends ChangeNotifier implements HostTunnelEngine {
  _FakeEngine(this.port);

  final int port;
  HostTunnel? _active;

  @override
  HostTunnel? get active => _active;

  @override
  bool get isRunning => _active != null;

  @override
  String? get lastError => null;

  @override
  bool get busy => false;

  @override
  Future<HostTunnel> start(Host host, {int? preferredPort}) async {
    _active = HostTunnel(
      hostId: host.id,
      hostLabel: host.displayLabel,
      bindHost: '127.0.0.1',
      port: port,
      kind: HostProxyKind.socks5,
    );
    notifyListeners();
    return _active!;
  }

  @override
  Future<void> stop() async {
    _active = null;
    notifyListeners();
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    // No isolate: a widget test's fake clock never lets the isolate-backed
    // factory's futures complete, so every pumpAndSettle times out.
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  late AppDatabase db;

  final colibri = Host(
    id: 'h1',
    alias: 'Colibri',
    hostname: 'colibri.example',
    username: 'jafar',
    createdAt: DateTime(2026),
  );
  final kestrel = Host(
    id: 'h2',
    alias: 'Kestrel',
    hostname: 'kestrel.example',
    username: 'jafar',
    createdAt: DateTime(2026),
  );

  setUp(() async {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    await db.upsertHost(colibri);
    await db.upsertHost(kestrel);
  });

  /// [scaffold] for the embedded list, which relies on the desktop panel
  /// above it for its Material ancestor; the browser screen brings its own.
  Widget wrap(
    Widget child, {
    List<Override> overrides = const [],
    bool scaffold = false,
  }) =>
      ProviderScope(
        overrides: [appDatabaseProvider.overrideWithValue(db), ...overrides],
        child: MaterialApp(
          home: scaffold ? Scaffold(body: child) : child,
        ),
      );

  testWidgets('browsers are listed under the host they belong to',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final docs = await db.createBrowser(hostId: 'h1', title: 'Docs');
    await db.setBrowserPage(docs.id, url: 'https://docs.example/start');
    await db.createBrowser(hostId: 'h2', title: 'Grafana');

    await tester.pumpWidget(
      wrap(const BrowsersScreen(embedded: true), scaffold: true),
    );
    await tester.pumpAndSettle();

    expect(find.text('Colibri'), findsOneWidget);
    expect(find.text('Kestrel'), findsOneWidget);
    expect(find.text('Docs'), findsOneWidget);
    expect(find.text('Grafana'), findsOneWidget);
    // Hostname, not the whole URL — the full address is for the URL bar.
    expect(find.textContaining('docs.example'), findsOneWidget);
    // Every host offers a new browser, including one with none yet.
    expect(find.text('New browser'), findsNWidgets(2));
  });

  testWidgets('a host with no browsers still offers to make one',
      (tester) async {
    await tester.pumpWidget(
      wrap(const BrowsersScreen(embedded: true), scaffold: true),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('New browser').first);
    await tester.pumpAndSettle();

    final made = await db.listBrowsers(hostId: 'h1');
    expect(made, hasLength(1));
  });

  testWidgets('a committed navigation is saved and remembered', (tester) async {
    final browser = await db.createBrowser(hostId: 'h1', title: 'Docs');
    await db.setBrowserPage(browser.id, url: 'https://docs.example/start');

    final surface = _FakeSurfaceFactory();
    final binder = _FakeBinder();
    final manager = BrowserTunnelManager(
      createEngine: (host) => _FakeEngine(4711),
    );

    await tester.pumpWidget(
      wrap(
        BrowserScreen(browserId: browser.id),
        overrides: [
          webSurfaceFactoryProvider.overrideWithValue(surface),
          hostProxyBinderProvider.overrideWithValue(binder),
          browserTunnelManagerProvider.overrideWith((ref) => manager),
        ],
      ),
    );
    await tester.pumpAndSettle();

    // The proxy is pointed at this host's port *before* the view exists, so
    // the first request cannot leave the phone's own network.
    expect(binder.pointed, ['h1:4711']);
    expect(surface.initialUrl, 'https://docs.example/start');
    expect(find.text('fake-web-surface'), findsOneWidget);

    // What the real view reports once a page commits.
    surface.events!.onTitle('Getting started');
    surface.events!.onNavigated('https://docs.example/start');
    await tester.pumpAndSettle();
    surface.events!.onNavigated('https://docs.example/guide');
    await tester.pumpAndSettle();

    final saved = await db.getBrowser(browser.id);
    expect(saved!.url, 'https://docs.example/guide');
    expect(saved.title, 'Getting started');

    final history = await db.listBrowserHistory('h1');
    expect(
      history.map((v) => v.url),
      ['https://docs.example/guide', 'https://docs.example/start'],
      reason: 'newest first',
    );
    // The other host never sees it.
    expect(await db.listBrowserHistory('h2'), isEmpty);
  });

  testWidgets('a browser whose host is gone says so instead of hanging',
      (tester) async {
    final browser = await db.createBrowser(hostId: 'h1');
    await db.deleteHost('h1');

    await tester.pumpWidget(
      wrap(
        BrowserScreen(browserId: browser.id),
        overrides: [
          webSurfaceFactoryProvider.overrideWithValue(_FakeSurfaceFactory()),
          hostProxyBinderProvider.overrideWithValue(_FakeBinder()),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('is gone'), findsOneWidget);
  });
}
