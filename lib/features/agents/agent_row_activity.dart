import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../services/chat_session_runtime.dart';

/// Everything an agents-list row paints from a live runtime.
///
/// Five values, all cheap to compare — which is the point: a row only needs to
/// rebuild when one of them moves, not when the agent emits another token.
@immutable
class AgentRowActivity {
  const AgentRowActivity({
    this.working = false,
    this.live = false,
    this.reconnecting = false,
    this.exploreFiles = 0,
    this.exploreSearches = 0,
  });

  /// No runtime attached on this device.
  static const idle = AgentRowActivity();

  final bool working;
  final bool live;
  final bool reconnecting;

  /// Distinct files opened this turn (the `8 φ` chip).
  final int exploreFiles;

  /// Search/grep/glob calls this turn (the `7 🔍` chip).
  final int exploreSearches;

  bool get hasExplore => exploreFiles > 0 || exploreSearches > 0;

  static AgentRowActivity of(ChatSessionRuntime? runtime) {
    if (runtime == null) return idle;
    final working = runtime.isWorking;
    // The counters only show while working, so don't walk the tool list — and
    // don't let their churn wake a row — when it isn't.
    final explore = working ? runtime.turnExploreStats : null;
    return AgentRowActivity(
      working: working,
      live: !runtime.closed && !runtime.reconnecting,
      reconnecting: runtime.reconnecting,
      exploreFiles: explore?.fileCount ?? 0,
      exploreSearches: explore?.searchCount ?? 0,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentRowActivity &&
      other.working == working &&
      other.live == live &&
      other.reconnecting == reconnecting &&
      other.exploreFiles == exploreFiles &&
      other.exploreSearches == exploreSearches;

  @override
  int get hashCode =>
      Object.hash(working, live, reconnecting, exploreFiles, exploreSearches);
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
  factory AgentRowActivityNotifier.of(ChatSessionRuntime runtime) =>
      AgentRowActivityNotifier(
        source: runtime,
        read: () => AgentRowActivity.of(runtime),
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
  });

  final ChatSessionRuntime? runtime;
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
    if (runtime != null) _notifier = AgentRowActivityNotifier.of(runtime);
  }

  @override
  void dispose() {
    _notifier?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final notifier = _notifier;
    if (notifier == null) {
      return widget.builder(context, AgentRowActivity.idle);
    }
    return ValueListenableBuilder<AgentRowActivity>(
      valueListenable: notifier,
      builder: (context, activity, _) => widget.builder(context, activity),
    );
  }
}
