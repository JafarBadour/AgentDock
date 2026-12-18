// The chrome around the transcript: title bar, connection banner, queued
// send banner, toolbar row.
//
// All four came out of one 600-line `build`, where the only way to see any of
// them was to connect to a host.
import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/data/models/agent_mode.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/features/agents/chat_connection_banner.dart';
import 'package:agenthorde/features/agents/chat_title_bar.dart';
import 'package:agenthorde/features/agents/chat_toolbar_row.dart';
import 'package:agenthorde/services/remote_setup_guide.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child, {double width = 390}) => MaterialApp(
  theme: buildAppTheme(),
  home: Scaffold(
    backgroundColor: AppColors.deep,
    body: Center(
      child: SizedBox(width: width, child: child),
    ),
  ),
);

Widget _scaffold(PreferredSizeWidget bar) => MaterialApp(
  theme: buildAppTheme(),
  home: Scaffold(appBar: bar, body: const SizedBox.shrink()),
);

void main() {
  group('title bar', () {
    late ValueNotifier<int> chrome;
    late ValueNotifier<bool> connecting;
    var renames = 0;
    var connectTaps = 0;
    var statusLabel = ' · live';

    setUp(() {
      chrome = ValueNotifier(0);
      connecting = ValueNotifier(false);
      renames = 0;
      connectTaps = 0;
      statusLabel = ' · live';
      addTearDown(() {
        chrome.dispose();
        connecting.dispose();
      });
    });

    ChatTitleBar bar({
      bool connected = true,
      bool reconnecting = false,
      bool forking = false,
      VoidCallback? onFork,
      bool archon = false,
      VoidCallback? onProjectFiles,
    }) => ChatTitleBar(
      title: 'refactor the composer',
      subtitle: () => 'agentic-phone · Claude$statusLabel',
      chromeEpoch: chrome,
      onRename: () => renames++,
      connectState: connecting,
      connecting: () => connecting.value,
      connectStatus: () => 'Claude ACP ready',
      reconnecting: reconnecting,
      reconnectAttempts: 3,
      connected: connected,
      hasHostStatus: false,
      onConnectTap: () => connectTaps++,
      onFork: onFork,
      forking: forking,
      archon: archon,
      onProjectFiles: onProjectFiles,
    );

    testWidgets('shows the name and what it is attached to', (tester) async {
      await tester.pumpWidget(_scaffold(bar()));
      await tester.pump();
      expect(find.text('refactor the composer'), findsOneWidget);
      expect(find.text('agentic-phone · Claude · live'), findsOneWidget);
    });

    testWidgets('a status change repaints the subtitle, not the title',
        (tester) async {
      await tester.pumpWidget(_scaffold(bar()));
      await tester.pump();

      statusLabel = ' · working · 2 tools';
      chrome.value++;
      await tester.pump();
      expect(
        find.text('agentic-phone · Claude · working · 2 tools'),
        findsOneWidget,
      );
    });

    testWidgets('tapping the title asks for a rename', (tester) async {
      await tester.pumpWidget(_scaffold(bar()));
      await tester.pump();
      await tester.tap(find.text('refactor the composer'));
      await tester.pump();
      expect(renames, 1);
    });

    testWidgets('the connect icon follows the session', (tester) async {
      await tester.pumpWidget(_scaffold(bar(connected: false)));
      await tester.pump();
      expect(find.byIcon(Icons.link), findsOneWidget);

      await tester.pumpWidget(_scaffold(bar()));
      await tester.pump();
      expect(find.byIcon(Icons.sensors), findsOneWidget);

      await tester.pumpWidget(_scaffold(bar(reconnecting: true)));
      await tester.pump();
      expect(find.byIcon(Icons.power_settings_new), findsOneWidget);
      // Reconnecting shows its attempt count while it waits.
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await tester.tap(find.byIcon(Icons.power_settings_new));
      await tester.pump();
      expect(connectTaps, 1);
    });

    testWidgets('bring-up progress spins without rebuilding the bar',
        (tester) async {
      await tester.pumpWidget(_scaffold(bar(connected: false)));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);

      connecting.value = true;
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('fork is hidden without one, and spins while it runs',
        (tester) async {
      await tester.pumpWidget(_scaffold(bar()));
      await tester.pump();
      expect(find.byIcon(Icons.call_split), findsNothing);

      var forks = 0;
      await tester.pumpWidget(_scaffold(bar(onFork: () => forks++)));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.call_split));
      expect(forks, 1);

      await tester.pumpWidget(
        _scaffold(bar(onFork: () => forks++, forking: true)),
      );
      await tester.pump();
      expect(find.byIcon(Icons.call_split), findsNothing);
      expect(
        tester.widget<IconButton>(find.byType(IconButton).first).onPressed,
        isNull,
      );
    });

    testWidgets('Archon gets its own three controls', (tester) async {
      await tester.pumpWidget(_scaffold(bar(archon: true)));
      await tester.pump();
      expect(find.byIcon(Icons.history), findsOneWidget);
      expect(find.byIcon(Icons.checklist_outlined), findsOneWidget);
      expect(find.byIcon(Icons.settings_outlined), findsOneWidget);
    });

    testWidgets('project controls appear only with a project', (tester) async {
      await tester.pumpWidget(_scaffold(bar()));
      await tester.pump();
      expect(find.byIcon(Icons.folder_open_outlined), findsNothing);

      await tester.pumpWidget(_scaffold(bar(onProjectFiles: () {})));
      await tester.pump();
      expect(find.byIcon(Icons.folder_open_outlined), findsOneWidget);
    });
  });

  group('connection banner', () {
    var retries = 0;
    var dismisses = 0;
    var reauths = 0;
    var controls = 0;
    final full = <String>[];

    setUp(() {
      retries = 0;
      dismisses = 0;
      reauths = 0;
      controls = 0;
      full.clear();
    });

    Widget banner(
      String message, {
      bool showSetupGuide = false,
      bool connected = false,
      bool connecting = false,
      bool reauthInFlight = false,
    }) => _host(
      ChatConnectionBanner(
        message: message,
        provider: AgentProvider.claude,
        setupGuide: kRemoteTmuxSetupGuide,
        showSetupGuide: showSetupGuide,
        connected: connected,
        connecting: connecting,
        reauthInFlight: reauthInFlight,
        onShowFull: full.add,
        onRetry: () => retries++,
        onConnectionControls: () => controls++,
        onReauth: () => reauths++,
        onDismiss: () => dismisses++,
      ),
    );

    testWidgets('a connect failure is one tappable line', (tester) async {
      await tester.pumpWidget(banner('Exception: ssh: connect failed'));
      await tester.pump();

      // The whole text is one tap away — a red half-screen over the
      // conversation helps nobody.
      await tester.tap(find.byType(InkWell).first);
      await tester.pump();
      expect(full.single, 'Exception: ssh: connect failed');

      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(retries, 1);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      expect(dismisses, 1);
    });

    testWidgets('a live session is not offered Retry', (tester) async {
      await tester.pumpWidget(banner('something odd', connected: true));
      await tester.pump();
      expect(find.text('Retry'), findsNothing);
      expect(find.byIcon(Icons.close), findsOneWidget);
    });

    testWidgets('Retry is dead while a connect is already running',
        (tester) async {
      await tester.pumpWidget(banner('ssh failed', connecting: true));
      await tester.pump();
      expect(
        tester.widget<TextButton>(find.widgetWithText(TextButton, 'Retry'))
            .onPressed,
        isNull,
      );
    });

    testWidgets('an auth failure offers Reauth', (tester) async {
      await tester.pumpWidget(
        banner('Error: OAuth token has expired, please run /login'),
      );
      await tester.pump();
      await tester.tap(find.text('Reauth'));
      await tester.pump();
      expect(reauths, 1);

      // Not twice: the sheet is already up.
      await tester.pumpWidget(
        banner(
          'Error: OAuth token has expired, please run /login',
          reauthInFlight: true,
        ),
      );
      await tester.pump();
      expect(
        tester.widget<TextButton>(find.widgetWithText(TextButton, 'Reauth'))
            .onPressed,
        isNull,
      );
    });

    testWidgets('a plain failure has no Reauth button', (tester) async {
      await tester.pumpWidget(banner('ssh: connection refused'));
      await tester.pump();
      expect(find.text('Reauth'), findsNothing);
    });

    testWidgets('the power icon opens the connection controls',
        (tester) async {
      await tester.pumpWidget(banner('ssh failed'));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.power_settings_new));
      await tester.pump();
      expect(controls, 1);
    });

    testWidgets('a setup failure gets the whole guide instead', (tester) async {
      await tester.pumpWidget(
        banner('tmux is not installed on the host', showSetupGuide: true),
      );
      await tester.pump();
      // The user has to go and do something on the host, so the instructions
      // are on screen rather than one line with a tap.
      expect(find.textContaining('tmux'), findsWidgets);
      expect(find.text('Retry'), findsNothing);
    });

    test('a host setup failure is recognised from its text', () {
      expect(
        ChatConnectionBanner.looksLikeSetupFailure('no tmux on PATH'),
        isTrue,
      );
      expect(
        ChatConnectionBanner.looksLikeSetupFailure('claude is not installed'),
        isTrue,
      );
      expect(
        ChatConnectionBanner.looksLikeSetupFailure('Connection refused'),
        isFalse,
      );
    });
  });

  group('queued send banner', () {
    testWidgets('it takes no room at all with nothing parked', (tester) async {
      final connecting = ValueNotifier(false);
      addTearDown(connecting.dispose);
      await tester.pumpWidget(
        _host(
          QueuedSendBanner(
            connectState: connecting,
            connecting: () => connecting.value,
            connectStatus: () => null,
            queued: () => false,
            onEdit: () {},
          ),
        ),
      );
      await tester.pump();
      expect(tester.getSize(find.byType(QueuedSendBanner)).height, 0);
    });

    testWidgets('it follows bring-up progress and hands the message back',
        (tester) async {
      final connecting = ValueNotifier(false);
      addTearDown(connecting.dispose);
      var edits = 0;
      await tester.pumpWidget(
        _host(
          QueuedSendBanner(
            connectState: connecting,
            connecting: () => connecting.value,
            connectStatus: () => 'opening SSH…',
            queued: () => true,
            onEdit: () => edits++,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Message queued — waiting for host'), findsOneWidget);

      connecting.value = true;
      await tester.pump();
      expect(find.text('Message queued — opening SSH…'), findsOneWidget);

      await tester.tap(find.text('Edit'));
      await tester.pump();
      expect(edits, 1);
    });
  });

  group('toolbar row', () {
    testWidgets('the three chips report their taps', (tester) async {
      final tapped = <String>[];
      await tester.pumpWidget(
        _host(
          ChatToolbarRow(
            mode: AgentSessionMode.agent,
            modelLabel: 'Sonnet 4.5',
            modelDetail: '41% of 200k',
            permission: PermissionPolicy.ask,
            onPickMode: () => tapped.add('mode'),
            onPickModel: () => tapped.add('model'),
            onTogglePermission: () => tapped.add('permission'),
          ),
          // Wide enough that all three chips are on screen; the row scrolls
          // horizontally on a phone rather than shrinking them.
          width: 900,
        ),
      );
      await tester.pump();

      expect(find.text('Sonnet 4.5'), findsOneWidget);
      expect(find.text('41% of 200k'), findsOneWidget);
      expect(find.byIcon(Icons.privacy_tip_outlined), findsOneWidget);

      await tester.tap(find.text('Sonnet 4.5'));
      await tester.tap(find.text(AgentSessionMode.agent.label));
      await tester.tap(find.text(PermissionPolicy.ask.label));
      await tester.pump();
      expect(tapped, ['model', 'mode', 'permission']);
    });

    testWidgets('allow-all is the selected, shielded state', (tester) async {
      await tester.pumpWidget(
        _host(
          ChatToolbarRow(
            mode: AgentSessionMode.agent,
            modelLabel: 'Model',
            modelDetail: null,
            permission: PermissionPolicy.allowAll,
            onPickMode: () {},
            onPickModel: () {},
            onTogglePermission: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.byIcon(Icons.verified_user_outlined), findsOneWidget);
    });
  });
}
