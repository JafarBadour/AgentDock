import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../../app/app_theme.dart';
import '../../app/platform_layout.dart';
import '../../data/models/chat_message.dart';
import '../../data/models/host_notice_message.dart';
import '../../data/models/prompt_image.dart';
import '../../data/models/scheduled_job.dart';
import '../../data/models/tool_call_state.dart';
import 'agent_status_indicators.dart';
import 'chat_markdown.dart';
import 'message_body.dart';
import 'tool_call_card.dart';
import 'transcript_blocks.dart';
import 'transcript_snapshot.dart';

typedef ToolDetailsResolver = Future<List<ToolCallState>> Function(
  List<ToolCallState> summaries,
  List<String?> messageIds,
);

/// Handle for [ChatScreen] to drive a [TranscriptView].
class TranscriptController {
  _TranscriptViewState? _state;

  /// True while the viewport is glued to the live end.
  final ValueNotifier<bool> following = ValueNotifier(true);

  /// Resume following and scroll to the newest row.
  void jumpToLatest() => _state?._jumpToLatest();

  void dispose() => following.dispose();
}

/// The chat transcript: committed blocks plus the live tail.
///
/// The list is *reversed* — offset 0 is the live end — so following new
/// output costs nothing (the viewport is already anchored there), a chat
/// opens on its newest row with no scroll-to-end dance, and older history
/// prepended at the far end never moves what the user is looking at.
///
/// Scrolling up past [_unfollowPx] freezes the painted [TranscriptSnapshot]
/// like a document: the scrollbar and content stay put until the user comes
/// back to the bottom (or taps the jump button), at which point the live
/// snapshot is swapped in. That is the whole follow/freeze story.
class TranscriptView extends StatefulWidget {
  const TranscriptView({
    super.key,
    required this.snapshot,
    required this.controller,
    this.resolveToolDetails,
    this.onLoadOlder,
    this.onJumpToLatest,
    this.overlay,
    this.overlayHeight = 0,
  });

  final ValueListenable<TranscriptSnapshot> snapshot;
  final TranscriptController controller;
  final ToolDetailsResolver? resolveToolDetails;

  /// Explicit "load earlier messages" — pulls another chunk of history.
  final Future<void> Function()? onLoadOlder;

  /// Called before scrolling to the live end from the jump button.
  final VoidCallback? onJumpToLatest;

  /// Pinned over the bottom edge (activity strip); never resizes the viewport.
  final Widget? overlay;

  /// Height [overlay] takes when it is showing. Reserved in the list padding
  /// at all times — the strip is opaque, so without this the newest line hides
  /// underneath it, and reserving only while it shows would jump the scroll.
  final double overlayHeight;

  @override
  State<TranscriptView> createState() => _TranscriptViewState();
}

class _TranscriptViewState extends State<TranscriptView> {
  final _scroll = ScrollController();

  /// Snapshot painted while the user reads history; null while following.
  TranscriptSnapshot? _frozen;

  /// Rows that arrived while frozen, for the jump-button badge.
  final ValueNotifier<int> _newWhileFrozen = ValueNotifier(0);

  /// Element keys → list index for the current snapshot, so Flutter reuses
  /// elements (expanded tool groups, parsed markdown) when rows shift.
  TranscriptSnapshot? _indexedFor;
  Map<Key, int> _indexByKey = const {};

  /// Distance-from-end thresholds with hysteresis so trackpad inertia near
  /// the bottom cannot flip follow on/off every frame.
  static const double _unfollowPx = 72;
  static const double _refollowPx = 28;

  bool get _following => widget.controller.following.value;

  /// Rows built off-viewport in each direction, so a flick lands on rows that
  /// are already laid out. Deliberately a fixed bound (~2 screens): an earlier
  /// version grew this while idle until it spanned the whole chat, which made
  /// idle cost grow with history length instead of with what is on screen.
  static const double _cacheExtent = 1200;

  /// Rough height for a row that has not been laid out yet: header/meta
  /// chrome plus wrapped lines. Only used until the row is reached.
  double _estimateExtent(TranscriptSnapshot snap, int index, double width) {
    final tail = snap.tailCount;
    String text;
    if (index < tail) {
      text = snap.liveAssistant;
    } else if (index - tail < snap.blocks.length) {
      final b = snap.blocks[snap.blocks.length - 1 - (index - tail)];
      if (b.tools != null || b.entry?.tool != null) return 32;
      text = b.entry?.message?.content ?? b.thinkingOnly ?? '';
    } else {
      return 40;
    }
    final charsPerLine = (width / 7.5).clamp(20, 200);
    var lines = 0;
    for (final l in text.split('\n')) {
      lines += 1 + l.length ~/ charsPerLine;
    }
    return 56 + lines * 22.0;
  }

  @override
  void initState() {
    super.initState();
    widget.controller._state = this;
    widget.snapshot.addListener(_onSnapshot);
    _warmMarkdown(widget.snapshot.value);
  }

  /// Committed block list last handed to [warmChatMarkdown].
  List<ChatBlock>? _warmedBlocks;

  /// Block keys already warmed, for the blocks currently resident.
  ///
  /// Rebuilt from each snapshot rather than grown forever, so it stays the
  /// size of the transcript window and history paged back in is re-warmed
  /// (the parse cache is LRU and may have dropped it).
  Set<String> _warmedKeys = const {};

  /// Parse newly committed messages on a background isolate, so rows only
  /// pay for text layout when they scroll in.
  ///
  /// Only the blocks this snapshot added are warmed. Rescanning all of
  /// history — `displayText`'s `replaceAll`, `listRefs`' `allMatches` and the
  /// auto-run prefix match, per message — ran on *every* committed message,
  /// so a long chat paid O(history) regex work per reply; the parse cache then
  /// threw almost all of it away as already-present.
  void _warmMarkdown(TranscriptSnapshot snap) {
    if (identical(_warmedBlocks, snap.blocks)) return;
    _warmedBlocks = snap.blocks;
    final nextKeys = <String>{};
    final texts = <String>[];
    for (final b in snap.blocks) {
      final key = b.key;
      final fresh = nextKeys.add(key) && !_warmedKeys.contains(key);
      if (!fresh) continue;
      final m = b.entry?.message;
      if (m == null) continue;
      texts.add(ChatBubble.bodyTextFor(m.role, m.content, id: m.id));
    }
    _warmedKeys = nextKeys;
    if (texts.isEmpty) return;
    unawaited(warmChatMarkdown(texts));
  }

  @override
  void didUpdateWidget(covariant TranscriptView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.snapshot != widget.snapshot) {
      oldWidget.snapshot.removeListener(_onSnapshot);
      widget.snapshot.addListener(_onSnapshot);
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller._state = null;
      widget.controller._state = this;
    }
  }

  @override
  void dispose() {
    widget.snapshot.removeListener(_onSnapshot);
    if (widget.controller._state == this) widget.controller._state = null;
    _newWhileFrozen.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onSnapshot() {
    if (!mounted) return;
    _warmMarkdown(widget.snapshot.value);
    final frozen = _frozen;
    if (frozen == null) {
      setState(() {});
      return;
    }
    // Reading history: keep the document still. Only rows *prepended* by a
    // "load earlier" (which never move a reversed viewport) are merged in;
    // everything new at the live end waits behind the jump badge.
    final live = widget.snapshot.value;
    var next = frozen;
    if (frozen.blocks.isNotEmpty && live.blocks.isNotEmpty) {
      final firstKey = frozen.blocks.first.key;
      var k = -1;
      for (var i = 0; i < live.blocks.length; i++) {
        if (live.blocks[i].key == firstKey) {
          k = i;
          break;
        }
      }
      if (k > 0) {
        next = next.copyWith(
          blocks: [...live.blocks.sublist(0, k), ...frozen.blocks],
        );
      }
    }
    if (live.loadingOlder != next.loadingOlder ||
        live.hasMoreOlder != next.hasMoreOlder) {
      next = next.copyWith(
        loadingOlder: live.loadingOlder,
        hasMoreOlder: live.hasMoreOlder,
      );
    }
    // Rows merged in by a "load earlier" are painted, so they are seen, not
    // new — recording them silently first is what keeps a prepend from
    // cancelling out the badge.
    _recordRows(next, count: false);
    _recordRows(live, count: true);
    if (!identical(next, frozen)) setState(() => _frozen = next);
  }

  /// Row identities the reader has already been shown (or already counted).
  Set<String> _seenRows = const {};

  /// Row identity for the badge: the id, without the row-kind prefix.
  ///
  /// A queued prompt and the user bubble it is promoted into are one row to
  /// the reader (`queued:<id>` → `entry:<id>`); counting both reported two new
  /// messages for one.
  static String _rowIdentity(Key key) {
    final s = key is ValueKey<String> ? key.value : key.toString();
    final colon = s.indexOf(':');
    return colon < 0 ? s : s.substring(colon + 1);
  }

  /// Fold [snap]'s rows into [_seenRows], bumping the badge for rows that are
  /// new when [count].
  ///
  /// Counting by identity rather than by `blocks.length + tailCount` is the
  /// whole fix: a streamed reply *moves* from the tail into the block list
  /// when it commits, so the arithmetic difference was zero and the badge read
  /// 0 for a reply that had fully landed. An identity, once counted, stays
  /// counted until the reader comes back to the live end.
  void _recordRows(TranscriptSnapshot snap, {required bool count}) {
    final rows = snap.tailCount + snap.blocks.length;
    if (rows == 0) return;
    final seen = _seenRows.isEmpty ? <String>{} : _seenRows;
    var added = 0;
    for (var i = 0; i < rows; i++) {
      if (seen.add(_rowIdentity(_keyAt(snap, i))) && count) added++;
    }
    _seenRows = seen;
    if (added > 0) _newWhileFrozen.value += added;
  }

  void _setFollowing(bool follow) {
    if (follow == _following) return;
    widget.controller.following.value = follow;
    setState(() {
      // Freezing keeps the live rows' text fixed (no re-parse); shimmer and
      // auto-expand are driven by [_following] instead.
      final frozen = follow ? null : widget.snapshot.value;
      _frozen = frozen;
      _newWhileFrozen.value = 0;
      _seenRows = const {};
      if (frozen != null) _recordRows(frozen, count: false);
    });
  }

  /// True while our own animateTo(0) runs — its intermediate offsets must not
  /// read as the user scrolling away.
  bool _animatingToLatest = false;

  void _jumpToLatest() {
    widget.onJumpToLatest?.call();
    _setFollowing(true);
    if (!_scroll.hasClients || _scroll.position.pixels <= 0) return;
    _animatingToLatest = true;
    _scroll
        .animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        )
        .whenComplete(() => _animatingToLatest = false);
  }

  bool _onScroll(ScrollNotification n) {
    if (n.depth != 0) return false;
    if (n is! ScrollUpdateNotification &&
        n is! ScrollEndNotification &&
        n is! UserScrollNotification) {
      return false;
    }
    if (_animatingToLatest) {
      // A user gesture interrupts the animation and ends it; let the next
      // notification be judged normally.
      if (n is UserScrollNotification || n is ScrollEndNotification) {
        _animatingToLatest = false;
      }
      return false;
    }
    final px = n.metrics.pixels;
    if (_following) {
      if (px > _unfollowPx) _setFollowing(false);
    } else if (px <= _refollowPx && n is! UserScrollNotification) {
      _setFollowing(true);
    }
    return false;
  }

  Map<Key, int> _indexFor(TranscriptSnapshot snap) {
    if (identical(_indexedFor, snap)) return _indexByKey;
    final map = <Key, int>{};
    final total = _itemCount(snap);
    for (var i = 0; i < total; i++) {
      map[_keyAt(snap, i)] = i;
    }
    _indexedFor = snap;
    _indexByKey = map;
    return map;
  }

  int _itemCount(TranscriptSnapshot snap) =>
      snap.tailCount + snap.blocks.length + (snap.hasMoreOlder ? 1 : 0);

  static const _loadEarlierKey = ValueKey('transcript-load-earlier');

  /// List index → stable key. Index 0 is the newest row.
  Key _keyAt(TranscriptSnapshot snap, int index) {
    final tail = snap.tailCount;
    if (index < tail) {
      // Tail in chronological order: thinking, live answer, queued prompts.
      final chrono = tail - 1 - index;
      var cursor = 0;
      if (snap.hasLiveThinking) {
        if (chrono == cursor) return const ValueKey('live-thinking');
        cursor++;
      }
      if (snap.hasLiveAssistant) {
        if (chrono == cursor) {
          return ValueKey('entry:${snap.liveAssistantId ?? 'live-assistant'}');
        }
        cursor++;
      }
      return ValueKey('queued:${snap.queued[chrono - cursor].id}');
    }
    final b = index - tail;
    if (b < snap.blocks.length) {
      return ValueKey(snap.blocks[snap.blocks.length - 1 - b].key);
    }
    return _loadEarlierKey;
  }

  @override
  Widget build(BuildContext context) {
    final snap = _frozen ?? widget.snapshot.value;
    final index = _indexFor(snap);
    final desktop = useDesktopShell(context);
    final sidePad = desktop ? 40.0 : 16.0;

    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: SuperListView.custom(
              controller: _scroll,
              reverse: true,
              physics: const AlwaysScrollableScrollPhysics(),
              // Reversed: `bottom` is the edge nearest the composer.
              padding: EdgeInsets.fromLTRB(
                sidePad,
                12,
                sidePad,
                16 + widget.overlayHeight,
              ),
              cacheExtent: _cacheExtent,
              // First frame builds only what is visible; the cache area (and
              // its markdown parsing) fills in on following frames.
              delayPopulatingCacheArea: true,
              extentEstimation: (index, crossAxisExtent) =>
                  _estimateExtent(snap, index ?? 0, crossAxisExtent),
              childrenDelegate: SliverChildBuilderDelegate(
                (context, i) => _buildRow(context, snap, i),
                childCount: _itemCount(snap),
                findChildIndexCallback: (key) => index[key],
                // Rows recycle. Keeping every row ever seen alive made each
                // rebuild O(history) instead of O(viewport):
                // [SliverChildBuilderDelegate.shouldRebuild] is unconditionally
                // true, so a new snapshot rebuilt every retained row — at
                // streaming's ~3 Hz, on the whole chat. Re-entry is cheap
                // without it because parsed markdown is LRU-cached.
                addAutomaticKeepAlives: false,
                addRepaintBoundaries: false,
                addSemanticIndexes: false,
              ),
          ),
        ),
        // Both sit on the bottom edge, so stack them in one column rather than
        // pinning each to it — the jump button used to land inside the
        // activity strip's band and get painted over by it.
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: widget.controller.following,
                builder: (context, following, _) {
                  if (following) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Center(
                      child: _JumpToLatestButton(
                        newCount: _newWhileFrozen,
                        onTap: _jumpToLatest,
                      ),
                    ),
                  );
                },
              ),
              if (widget.overlay != null) widget.overlay!,
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildRow(BuildContext context, TranscriptSnapshot snap, int i) {
    final key = _keyAt(snap, i);
    final tail = snap.tailCount;
    final Widget body;
    if (i < tail) {
      body = _buildTailRow(snap, tail - 1 - i);
    } else if (i - tail < snap.blocks.length) {
      final c = snap.blocks.length - 1 - (i - tail);
      body = _buildBlockRow(snap, c);
    } else {
      body = _LoadEarlierRow(
        loading: snap.loadingOlder,
        onTap: widget.onLoadOlder,
      );
    }
    // Who is speaking is the one thing a screen reader could not recover from
    // this list: user and agent bubbles differ only by fill colour and inset,
    // so the whole transcript read as one undifferentiated stream of text.
    final label = _rowSemanticsLabel(snap, i);
    return KeyedSubtree(
      key: key,
      child: RepaintBoundary(
        child: label == null
            ? body
            : Semantics(container: true, label: label, child: body),
      ),
    );
  }

  /// "You said" / "Agent said" / … for the row at list [index].
  ///
  /// Null where the row's own widget already announces itself — [ThinkingFold]
  /// and [ToolCallGroupCard] carry a `button` + expanded state, and a second
  /// container label over them would just be read twice.
  String? _rowSemanticsLabel(TranscriptSnapshot snap, int index) {
    final tail = snap.tailCount;
    if (index < tail) {
      final chrono = tail - 1 - index;
      var cursor = 0;
      if (snap.hasLiveThinking) {
        if (chrono == cursor) return null;
        cursor++;
      }
      if (snap.hasLiveAssistant) {
        if (chrono == cursor) {
          return snap.streaming ? 'Agent is replying' : 'Agent said';
        }
        cursor++;
      }
      return 'You said, queued';
    }
    final b = index - tail;
    if (b >= snap.blocks.length) return null; // "load earlier" button
    final block = snap.blocks[snap.blocks.length - 1 - b];
    if (block.thinkingOnly != null) return null;
    if (block.tools != null) return null;
    final entry = block.entry;
    if (entry?.tool != null) return null;
    return switch (entry?.message?.role) {
      MessageRole.user => 'You said',
      MessageRole.assistant => 'Agent said',
      MessageRole.system => 'Note',
      _ => null,
    };
  }

  Widget _buildTailRow(TranscriptSnapshot snap, int chrono) {
    var cursor = 0;
    if (snap.hasLiveThinking) {
      if (chrono == cursor) {
        return ThinkingFold(
          text: snap.liveThinking,
          streaming: snap.streaming && !snap.hasLiveAssistant,
          animate: _following,
          initiallyExpanded: snap.streaming,
        );
      }
      cursor++;
    }
    if (snap.hasLiveAssistant) {
      if (chrono == cursor) {
        return ChatBubble(
          role: MessageRole.assistant,
          text: snap.liveAssistant,
          streaming: snap.streaming,
        );
      }
      cursor++;
    }
    final m = snap.queued[chrono - cursor];
    return ChatBubble(
      role: MessageRole.user,
      text: m.content,
      at: m.createdAt,
      messageId: m.id,
      queued: true,
    );
  }

  Widget _buildBlockRow(TranscriptSnapshot snap, int c) {
    final blocks = snap.blocks;
    final block = blocks[c];
    final prevAt = c > 0 ? blocks[c - 1].createdAt : null;
    final at = block.createdAt;
    final showDate = at != null &&
        (prevAt == null ||
            prevAt.year != at.year ||
            prevAt.month != at.month ||
            prevAt.day != at.day);

    final Widget body;
    final tools = block.tools;
    if (block.thinkingOnly != null) {
      body = ThinkingFold(text: block.thinkingOnly!);
    } else if (tools != null) {
      body = ToolCallGroupCard(
        tools: [for (final e in tools) e.tool!],
        messageIds: [for (final e in tools) e.messageId],
        resolveDetails: widget.resolveToolDetails,
        animate: _following,
      );
    } else if (block.entry!.tool != null) {
      final entry = block.entry!;
      body = ToolCallGroupCard(
        tools: [entry.tool!.withoutPayloads()],
        messageIds: [entry.messageId],
        resolveDetails: widget.resolveToolDetails,
        animate: _following,
      );
    } else {
      final m = block.entry!.message!;
      final bubble = ChatBubble(
        role: m.role,
        text: m.content,
        at: m.createdAt,
        messageId: m.id,
      );
      final thinking = block.thinking;
      body = (thinking != null && thinking.isNotEmpty)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [ThinkingFold(text: thinking), bubble],
            )
          : bubble;
    }

    final stats = block.turnStats;
    final withStats = (stats != null && stats.isNotEmpty)
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              body,
              Padding(
                padding: const EdgeInsets.only(left: 6, top: 2, bottom: 4),
                child: TurnMetricsLabel(
                  added: stats.added,
                  removed: stats.removed,
                  files: stats.files,
                ),
              ),
            ],
          )
        : body;
    if (!showDate) return withStats;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [DateChip(at), withStats],
    );
  }
}

class _JumpToLatestButton extends StatelessWidget {
  const _JumpToLatestButton({required this.newCount, required this.onTap});

  final ValueListenable<int> newCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ValueListenableBuilder<int>(
      valueListenable: newCount,
      builder: (context, n, _) {
        return Material(
          elevation: 3,
          color: theme.colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(20),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.fromLTRB(n > 0 ? 12 : 8, 6, n > 0 ? 8 : 8, 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (n > 0) ...[
                    Text(
                      n == 1 ? '1 new' : '$n new',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Icon(
                    Icons.keyboard_arrow_down_rounded,
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LoadEarlierRow extends StatelessWidget {
  const _LoadEarlierRow({required this.loading, this.onTap});

  final bool loading;
  final Future<void> Function()? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: TextButton.icon(
          onPressed: loading || onTap == null ? null : () => onTap!(),
          icon: loading
              ? const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                )
              : const Icon(Icons.history_rounded, size: 14),
          label: Text(
            loading ? 'Loading earlier…' : 'Load earlier messages',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}

/// Collapsible "Thinking" section above an assistant reply.
class ThinkingFold extends StatefulWidget {
  const ThinkingFold({
    super.key,
    required this.text,
    this.streaming = false,
    this.animate = true,
    this.initiallyExpanded = false,
  });

  final String text;

  /// More reasoning may still arrive (renders live, auto-expands).
  final bool streaming;

  /// Run the shimmer ticker (off while the user reads history).
  final bool animate;

  final bool initiallyExpanded;

  @override
  State<ThinkingFold> createState() => _ThinkingFoldState();
}

class _ThinkingFoldState extends State<ThinkingFold> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  void didUpdateWidget(covariant ThinkingFold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.streaming && !oldWidget.streaming) _expanded = true;
    if (!widget.streaming && oldWidget.streaming) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final labelColor = theme.colorScheme.onSurface.withValues(alpha: 0.72);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 2),
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.88,
          ),
          child: Material(
            color: theme.colorScheme.surfaceContainerHigh.withValues(
              alpha: 0.55,
            ),
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    button: true,
                    expanded: _expanded,
                    label: widget.streaming
                        ? 'Agent reasoning, in progress'
                        : 'Agent reasoning',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() => _expanded = !_expanded),
                      child: Row(
                        children: [
                          Icon(
                            Icons.psychology_alt_outlined,
                            size: 16,
                            color: labelColor,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Shimmer(
                              enabled: widget.streaming && widget.animate,
                              child: Text(
                                widget.streaming ? 'Thinking…' : 'Thinking',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: labelColor,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                          Icon(
                            _expanded
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 18,
                            color: labelColor,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_expanded) ...[
                    const SizedBox(height: 8),
                    MessageBody(
                      text: widget.text,
                      dense: true,
                      live: widget.streaming,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontStyle: FontStyle.italic,
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One message. Cursor-style: user = soft raised pill; agent = bare text.
class ChatBubble extends StatelessWidget {
  const ChatBubble({
    super.key,
    required this.role,
    required this.text,
    this.streaming = false,
    this.queued = false,
    this.at,
    this.messageId,
  });

  final MessageRole role;
  final String text;
  final bool streaming;
  final bool queued;
  final DateTime? at;

  /// Memo key for [derive]. Null for the streaming tail, whose text grows on
  /// every flush and would otherwise fill the cache with its own prefixes.
  final String? messageId;

  /// Everything a bubble derives from raw message content.
  ///
  /// `build` used to run `listRefs` (a regex `allMatches`), `displayText` (a
  /// `replaceAll` of the same regex), the auto-run prefix match *and*
  /// `bodyTextFor` — which repeats the last two — on every row build, i.e.
  /// on every scroll frame that recycled the row. One pass now, memoized by
  /// message id.
  static ({String body, List<ChatImageRef> images, int? autoNumber}) derive(
    MessageRole role,
    String text, {
    String? id,
  }) {
    if (id == null) return _derive(role, text);
    // Length is part of the key so a streamed segment that grows under one id
    // is not served its own prefix.
    final key = '$id|${text.length}';
    final hit = _deriveCache[key];
    if (hit != null) return hit;
    final value = _derive(role, text);
    // Plain bound, not LRU: this is a parse of the resident window, and the
    // markdown AST cache behind it is what actually costs memory.
    if (_deriveCache.length > 600) _deriveCache.clear();
    return _deriveCache[key] = value;
  }

  static final _deriveCache =
      <String, ({String body, List<ChatImageRef> images, int? autoNumber})>{};

  static ({String body, List<ChatImageRef> images, int? autoNumber}) _derive(
    MessageRole role,
    String text,
  ) {
    if (role == MessageRole.system) {
      return (
        body: HostNoticeMessage.display(text),
        images: const <ChatImageRef>[],
        autoNumber: null,
      );
    }
    final stripped = ChatImageCodec.displayText(text);
    if (role != MessageRole.user) {
      return (body: stripped, images: const <ChatImageRef>[], autoNumber: null);
    }
    return (
      body: AutoRunTag.displayBody(stripped),
      images: ChatImageCodec.listRefs(text),
      autoNumber: AutoRunTag.parseNumber(stripped),
    );
  }

  /// Exactly the markdown this bubble renders for [text] — also what
  /// [TranscriptView] pre-parses in the background.
  static String bodyTextFor(MessageRole role, String text, {String? id}) =>
      derive(role, text, id: id).body;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isUser = role == MessageRole.user;
    final derived = derive(role, text, id: messageId);
    final imageRefs = derived.images;
    final autoNumber = derived.autoNumber;
    final bodyText = derived.body;

    if (role == MessageRole.system) {
      // A host notice is the host speaking, not the agent thinking — give it
      // its own mark so it does not read as more of the agent's muttering.
      final notice = HostNoticeMessage.isNotice(text);
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              notice ? Icons.info_outline : Icons.psychology_alt,
              size: 14,
              color: notice
                  ? theme.colorScheme.tertiary
                  : theme.colorScheme.outline,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: MessageBody(
                text: bodyText,
                dense: true,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontStyle: FontStyle.italic,
                  color: theme.colorScheme.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final desktop = useDesktopShell(context);
    final onText = isUser ? AppColors.onBubbleUser : AppColors.chatAgentText;
    // The user pill is lighter than the canvas, so the shared meta grey fell
    // to 4.17:1 inside it.
    final metaColor =
        isUser ? AppColors.chatMetaOnBubble : AppColors.chatMeta;
    final bodyStyle = theme.textTheme.bodyMedium?.copyWith(
      color: onText,
      height: 1.45,
      fontSize: 15,
    );

    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: desktop ? MainAxisSize.max : MainAxisSize.min,
      children: [
        if (autoNumber != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: AutoNumberBadge(number: autoNumber, compact: false),
          ),
        if (queued)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.schedule, size: 14, color: metaColor),
                const SizedBox(width: 6),
                Text(
                  'Queued',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: metaColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        if (imageRefs.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(bottom: bodyText.trim().isEmpty ? 0 : 8),
            child: _BubbleImages(refs: imageRefs),
          ),
        if (bodyText.isNotEmpty || streaming)
          MessageBody(
            text: bodyText,
            style: bodyStyle,
            live: streaming,
          ),
        if (!streaming && (at != null || bodyText.trim().isNotEmpty))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              // Desktop: meta hugs the trailing edge of a full-width pill.
              // Phone: keep meta with the text so it does not look
              // right-justified across the screen.
              mainAxisAlignment:
                  desktop ? MainAxisAlignment.end : MainAxisAlignment.start,
              mainAxisSize: desktop ? MainAxisSize.max : MainAxisSize.min,
              children: [
                if (!queued && bodyText.trim().isNotEmpty) ...[
                  _MetaIconButton(
                    tooltip: 'Copy text for Teams',
                    icon: Icons.copy_rounded,
                    size: 14,
                    color: metaColor,
                    onPressed: () => copyMessageForTeams(context, bodyText),
                  ),
                  _MetaIconButton(
                    tooltip: 'Copy HTML for Teams',
                    icon: Icons.html,
                    size: 15,
                    color: metaColor,
                    onPressed: () =>
                        copyMessageHtmlForTeams(context, bodyText),
                  ),
                ],
                if (at != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Text(
                      formatClock(at!),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: metaColor,
                        fontWeight: FontWeight.w500,
                        fontSize: 11,
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );

    if (isUser) {
      return Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth:
                MediaQuery.sizeOf(context).width * (desktop ? 0.92 : 0.88),
          ),
          child: Container(
            // Full-width pill on desktop; shrink-wrap on phone so short
            // messages don't stretch timestamps to the screen's right edge.
            width: desktop ? double.infinity : null,
            margin: const EdgeInsets.only(top: 10, bottom: 6),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            decoration: BoxDecoration(
              color: AppColors.bubbleUser,
              borderRadius: BorderRadius.circular(14),
              border: queued
                  ? Border.all(
                      color: theme.colorScheme.primary.withValues(alpha: 0.45),
                    )
                  : null,
            ),
            child: column,
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 10, left: 4, right: 4),
      child: column,
    );
  }
}

class _MetaIconButton extends StatelessWidget {
  const _MetaIconButton({
    required this.tooltip,
    required this.icon,
    required this.size,
    required this.color,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final double size;
  final Color color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    // 28 px is under the minimum touch target on both phone platforms, and
    // these sit directly under the message text where a mis-hit lands on the
    // transcript instead. Desktop keeps the dense version.
    final min = useDesktopShell(context) ? 28.0 : 44.0;
    return IconButton(
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: BoxConstraints(minWidth: min, minHeight: min),
      onPressed: onPressed,
      icon: Icon(icon, size: size, color: color.withValues(alpha: 0.85)),
    );
  }
}

/// [file] decoded to fit a [logicalSize] square at 2× headroom, so
/// `BoxFit.cover` stays sharp for aspect ratios up to 2:1.
ImageProvider thumbnailImage(
  File file, {
  required double logicalSize,
  required double devicePixelRatio,
}) {
  final px = (logicalSize * devicePixelRatio * 2).round();
  return ResizeImage(
    FileImage(file),
    width: px,
    height: px,
    policy: ResizeImagePolicy.fit,
  );
}

class _BubbleImages extends StatefulWidget {
  const _BubbleImages({required this.refs});

  final List<ChatImageRef> refs;

  @override
  State<_BubbleImages> createState() => _BubbleImagesState();
}

/// The app documents directory, resolved once per process.
///
/// Every bubble with an attachment used to `await
/// getApplicationDocumentsDirectory()` — a platform-channel round trip — and
/// then `setState` with the answer, on each row that scrolled in. The path
/// cannot change while the app runs, so the first row pays for it and the
/// rest read it synchronously in `build`.
abstract final class ChatDocumentsDir {
  static String? _path;
  static Future<String>? _inFlight;

  /// Null until [ensure] has completed at least once.
  static String? get path => _path;

  static Future<String> ensure() {
    final known = _path;
    if (known != null) return Future<String>.value(known);
    return _inFlight ??= getApplicationDocumentsDirectory().then((dir) {
      _inFlight = null;
      return _path = dir.path;
    });
  }

  @visibleForTesting
  static set debugPath(String? value) {
    _path = value;
    _inFlight = null;
  }
}

class _BubbleImagesState extends State<_BubbleImages> {
  List<String?> _paths = const [];

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant _BubbleImages oldWidget) {
    super.didUpdateWidget(oldWidget);
    // [ChatImageCodec.listRefs] returns a new list on every bubble build, so
    // compare by value — identity re-resolved (platform call + setState) on
    // every rebuild.
    final old = oldWidget.refs;
    final now = widget.refs;
    final same = old.length == now.length &&
        [
          for (var i = 0; i < now.length; i++)
            old[i].relativePath == now[i].relativePath,
        ].every((e) => e);
    if (!same) _resolve();
  }

  List<String?> _pathsFor(String docs) => [
        for (final r in widget.refs)
          r.absolutePath ?? p.join(docs, r.relativePath),
      ];

  void _resolve() {
    final known = ChatDocumentsDir.path;
    if (known != null) {
      // No await, no setState: the row lays out with its thumbnails on the
      // first frame instead of flashing a placeholder.
      _paths = _pathsFor(known);
      return;
    }
    unawaited(
      ChatDocumentsDir.ensure().then((docs) {
        if (!mounted) return;
        setState(() => _paths = _pathsFor(docs));
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.refs.isEmpty) return const SizedBox.shrink();
    final paths = _paths.length == widget.refs.length
        ? _paths
        : List<String?>.filled(widget.refs.length, null);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < widget.refs.length; i++)
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: paths[i] == null
                ? Container(
                    width: 120,
                    height: 120,
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    child: const Icon(Icons.image_outlined),
                  )
                : Image(
                    // Decode near display size, not the full photo (a 12 MP
                    // image is ~48 MB decoded and thrashed the image cache).
                    image: thumbnailImage(
                      File(paths[i]!),
                      logicalSize: 140,
                      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                    ),
                    width: 140,
                    height: 140,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => Container(
                      width: 120,
                      height: 120,
                      color:
                          Theme.of(context).colorScheme.surfaceContainerHigh,
                      child: const Icon(Icons.broken_image_outlined),
                    ),
                  ),
          ),
      ],
    );
  }
}

String formatClock(DateTime at) {
  final local = at.toLocal();
  final h = local.hour.toString().padLeft(2, '0');
  final m = local.minute.toString().padLeft(2, '0');
  return '$h:$m';
}

class DateChip extends StatelessWidget {
  const DateChip(this.day, {super.key});

  final DateTime day;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final that = DateTime(day.year, day.month, day.day);
    final label = switch (today.difference(that).inDays) {
      0 => 'Today',
      1 => 'Yesterday',
      _ => '${_month(that.month)} ${that.day}, ${that.year}',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  static String _month(int m) => _months[m - 1];
}

