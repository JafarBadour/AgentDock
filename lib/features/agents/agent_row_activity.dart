import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../data/models/chat.dart';
import '../../services/chat_session_runtime.dart';

/// Everything an agents-list row paints about one agent.
///
/// A handful of values, all cheap to compare — which is the point: a row only
/// needs to rebuild when one of them moves, not when the agent emits another
/// token.
@immutable
class AgentRowActivity {
  const AgentRowActivity({
    this.working = false,
    this.live = false,
    this.reconnecting = false,
    this.exploreFiles = 0,
    this.exploreSearches = 0,
    this.hostStatusAge,
  });

  /// Nothing running, and nothing said otherwise.
  static const idle = AgentRowActivity();

  final bool working;
  final bool live;
  final bool reconnecting;

  /// Distinct files opened this turn (the `8 φ` chip).
  final int exploreFiles;

  /// Search/grep/glob calls this turn (the `7 🔍` chip).
  final int exploreSearches;

  /// How old the host's word is, when this row is painted from the stored
  /// status rather than a live runtime and that status is no longer fresh.
  ///
  /// Null while a runtime is driving the row, or while the host's last push
  /// is recent enough to present as current.
  final Duration? hostStatusAge;

  bool get hasExplore => exploreFiles > 0 || exploreSearches > 0;

  /// Row state for [runtime], falling back to what the host last said about
  /// [chat] when this device has no live runtime for it.
  ///
  /// Deriving "working" from the in-memory runtime alone is why the fleet view
  /// could not be trusted: a chat nobody had opened here read idle while its
  /// agent was running, and so did every chat whose bridge had just died. A
  /// runtime that is still open wins — it sees a turn start before the next
  /// host push — but a closed one is no better informed than the database.
  static AgentRowActivity of(ChatSessionRuntime? runtime, {Chat? chat}) {
    if (runtime == null || runtime.closed) {
      return fromHost(chat, reconnecting: runtime?.reconnecting ?? false);
    }
    final working = runtime.isWorking;
    // The counters only show while working, so don't walk the tool list — and
    // don't let their churn wake a row — when it isn't.
    final explore = working ? runtime.turnExploreStats : null;
    return AgentRowActivity(
      working: working,
      live: !runtime.reconnecting,
      reconnecting: runtime.reconnecting,
      exploreFiles: explore?.fileCount ?? 0,
      exploreSearches: explore?.searchCount ?? 0,
    );
  }

  /// Row state from the host's last pushed status (see
  /// `AppDatabase.updateChatStatus`), for a chat with no runtime here.
  static AgentRowActivity fromHost(Chat? chat, {bool reconnecting = false}) {
    if (chat == null) return reconnecting ? const AgentRowActivity(reconnecting: true) : idle;
    if (chat.status != ChatStatus.running) {
      return reconnecting ? const AgentRowActivity(reconnecting: true) : idle;
    }
    final at = chat.statusAt;
    final age = at == null ? null : DateTime.now().difference(at);
    return AgentRowActivity(
      working: true,
      reconnecting: reconnecting,
      // Working, but on somebody else's word: the row says so rather than
      // presenting a reading from ten minutes ago as the current state.
      hostStatusAge: age != null && age >= chatStatusStaleAfter ? age : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentRowActivity &&
      other.working == working &&
      other.live == live &&
      other.reconnecting == reconnecting &&
      other.exploreFiles == exploreFiles &&
      other.exploreSearches == exploreSearches &&
      other.hostStatusAge == hostStatusAge;

  @override
  int get hashCode => Object.hash(
    working,
    live,
    reconnecting,
    exploreFiles,
    exploreSearches,
    hostStatusAge,
  );
}

/// "as of 2m ago" — how old the host's word is, for a row painting it.
///
/// Shown only past [chatStatusStaleAfter]: a fleet view that presents a ten
/// minute old reading as the current state is the thing this was built to
/// fix, so when it cannot be current it says when it was.
String hostStatusAsOf(Duration age) {
  if (age.inMinutes < 1) return 'as of ${age.inSeconds}s ago';
  if (age.inHours < 1) return 'as of ${age.inMinutes}m ago';
  if (age.inDays < 1) return 'as of ${age.inHours}h ago';
  return 'as of ${age.inDays}d ago';
}

/// [ChatSessionRuntime] coalesced down to what a list row shows, at ≤3 Hz.
///
/// A row cannot listen to the runtime directly: it notifies on every raw ACP
/// delta, dozens a second through a turn. On desktop the agents sidebar sits
/// beside the open chat, so one streaming reply rebuilt every visible row at
/// the agent's token rate — and almost always to paint exactly the same five
/// values. Republishes on a trailing timer, and only on a real change.
class AgentRowActivityNotifier extends ValueNotifier<AgentRowActivity> {
  AgentRowActivityNotifier({required this.source, required this.read})
      : super(read()) {
    source.addListener(_onSource);
  }

  /// Takes a [Listenable] + a reader rather than the runtime itself, so the
  /// coalescing can be exercised without standing up a session and a database.
  factory AgentRowActivityNotifier.of(
    ChatSessionRuntime runtime, {
    Chat? Function()? chat,
  }) => AgentRowActivityNotifier(
    source: runtime,
    read: () => AgentRowActivity.of(runtime, chat: chat?.call()),
  );

  final Listenable source;
  final AgentRowActivity Function() read;

  /// Trailing window. A sidebar chip is ambient information; a third of a
  /// second late is invisible, and it caps the rebuild rate at 3 Hz per row
  /// however fast the agent talks.
  static const window = Duration(milliseconds: 333);

  Timer? _coalesce;

  void _onSource() {
    if (_coalesce?.isActive ?? false) return;
    _coalesce = Timer(window, () {
      _coalesce = null;
      value = read();
    });
  }

  @override
  void dispose() {
    _coalesce?.cancel();
    _coalesce = null;
    source.removeListener(_onSource);
    super.dispose();
  }
}

/// Rebuilds [builder] when [runtime]'s row state changes, at ≤3 Hz.
///
/// With no runtime there is no listenable at all — the old
/// `ListenableBuilder(listenable: runtime ?? Listenable.merge(const []))`
/// allocated a throwaway merge object per build for every offline agent in the
/// list.
class AgentRowActivityBuilder extends StatefulWidget {
  const AgentRowActivityBuilder({
    super.key,
    required this.runtime,
    required this.builder,
    this.chat,
  });

  final ChatSessionRuntime? runtime;

  /// The stored row, for the host's word when no runtime is driving this one.
  final Chat? chat;

  final Widget Function(BuildContext context, AgentRowActivity activity)
      builder;

  @override
  State<AgentRowActivityBuilder> createState() =>
      _AgentRowActivityBuilderState();
}

class _AgentRowActivityBuilderState extends State<AgentRowActivityBuilder> {
  AgentRowActivityNotifier? _notifier;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(covariant AgentRowActivityBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.runtime != widget.runtime) {
      _notifier?.dispose();
      _notifier = null;
      _attach();
    }
  }

  void _attach() {
    final runtime = widget.runtime;
    if (runtime != null) {
      _notifier = AgentRowActivityNotifier.of(
        runtime,
        // Read through the State so a row repainted with a newer stored
        // status does not keep answering from the one captured at attach.
        chat: () => widget.chat,
      );
    }
  }

  @override
  void dispose() {
    _notifier?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final notifier = _notifier;
    final runtime = widget.runtime;
    if (notifier == null || runtime == null || runtime.closed) {
      // No runtime, or one whose bridge is down: the host's stored word is
      // the better answer, and it is read here rather than from the coalesced
      // value so a list reload picks it up straight away.
      return widget.builder(
        context,
        AgentRowActivity.of(runtime, chat: widget.chat),
      );
    }
    return ValueListenableBuilder<AgentRowActivity>(
      valueListenable: notifier,
      builder: (context, activity, _) => widget.builder(context, activity),
    );
  }
}
