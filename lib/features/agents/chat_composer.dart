import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/platform_layout.dart';
import '../../data/models/prompt_image.dart';
import '../../data/secure/safe_log.dart';
import '../../services/gcp_speech_service.dart';
import 'image_paste.dart';
import 'transcript_view.dart' show thumbnailImage;
import 'voice_dictation_controller.dart';

/// How the composer tells the user something (a snackbar in the app).
typedef ComposerNotice = void Function(String message);

/// What the user has typed and attached.
///
/// Owned outside the widget because three things outside the composer have to
/// put text and images back where the user left them: a send that failed, the
/// "Edit" button on the queued-message banner, and a deferred send whose
/// connect never landed. Dictation appends to it too.
///
/// Changes notify only the composer. That isolation is deliberate and
/// measured: a keystroke used to publish a copied Riverpod map and bump a
/// `_composerUiEpoch` on the chat screen, waking the whole provider graph for
/// text only the composer paints.
class ChatComposerController extends ChangeNotifier {
  ChatComposerController({
    required this.chatId,
    required this.onNotice,
    String? initialText,
  }) {
    if (initialText != null && initialText.isNotEmpty) {
      text.text = initialText;
      _hasText = initialText.trim().isNotEmpty;
      _showSlashMenu =
          initialText.startsWith('/') &&
          !initialText.contains('\n') &&
          !initialText.contains(' ');
    }
    text.addListener(_onTextChanged);
  }

  final String chatId;
  final ComposerNotice onNotice;

  /// The live text. The screen reads it for drafts, /compress and dictation.
  final TextEditingController text = TextEditingController();

  final List<ChatImageRef> _images = [];
  bool _picking = false;
  bool _hasText = false;
  bool _showSlashMenu = false;
  bool _disposed = false;

  /// Images attached to the next prompt, in attach order.
  List<ChatImageRef> get images => List.unmodifiable(_images);

  /// True while the system file picker is open.
  bool get picking => _picking;

  bool get hasText => _hasText;
  bool get showSlashMenu => _showSlashMenu;

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  void _onTextChanged() {
    final raw = text.text;
    // The controller already owns the live text. Publishing a copied Riverpod
    // map on every keystroke needlessly woke the whole provider graph; the
    // draft is captured when the chat screen is disposed (and when Send
    // clears it).
    final has = raw.trim().isNotEmpty;
    final slash =
        raw.startsWith('/') && !raw.contains('\n') && !raw.contains(' ');
    if (has != _hasText || slash != _showSlashMenu) {
      _hasText = has;
      _showSlashMenu = slash;
      _notify();
    } else if (slash) {
      _notify(); // refresh slash-command filtering only
    }
  }

  /// Hide the slash menu without touching the text (a command was dispatched).
  void closeSlashMenu() {
    if (!_showSlashMenu) return;
    _showSlashMenu = false;
    _notify();
  }

  /// Everything the user staged is on its way — empty the composer.
  void clearForSend() {
    text.clear();
    _images.clear();
    _showSlashMenu = false;
    _notify();
  }

  /// A slash command consumed the text. Attachments stay staged: the command
  /// is not the message they were attached to.
  void clearText() {
    text.clear();
    _showSlashMenu = false;
    _notify();
  }

  /// Hand the staged message over and empty the composer.
  ///
  /// Lives here rather than in the widget because Archon's voice bar fills the
  /// field and submits for you, from outside the composer's subtree.
  Future<void> submit({
    required Future<void> Function(String text, List<ChatImageRef> images)
    onSubmit,
    required Future<void> Function(String raw) onSlashCommand,
    required bool enabled,
  }) async {
    final body = text.text.trim();
    if (body.startsWith('/')) {
      await onSlashCommand(body);
      return;
    }
    final staged = List<ChatImageRef>.from(_images);
    if ((body.isEmpty && staged.isEmpty) || !enabled) return;

    // Composer stays usable while a turn runs — messages go on the outbound
    // queue. Never hold the send button across SSH/ADSM bring-up.
    clearForSend();
    await onSubmit(body, staged);
  }

  /// Put a message back: a failed send, or one parked for a connect that
  /// never finished.
  void restore({String? text, List<ChatImageRef> images = const []}) {
    if (text != null) this.text.text = text;
    _images
      ..clear()
      ..addAll(images);
    _notify();
  }

  void removeImage(int index) {
    if (index < 0 || index >= _images.length) return;
    _images.removeAt(index);
    _notify();
  }

  void _showImageLimitSnack() {
    onNotice(
      'You can attach up to ${ChatImageCodec.maxImagesPerPrompt} images.',
    );
  }

  Future<void> pickImages() async {
    if (_picking) return;
    final room = ChatImageCodec.maxImagesPerPrompt - _images.length;
    if (room <= 0) {
      _showImageLimitSnack();
      return;
    }
    _picking = true;
    _notify();
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.image,
        allowMultiple: true,
        withData: false,
      );
      if (result == null || result.files.isEmpty || _disposed) return;
      final added = <ChatImageRef>[];
      for (final f in result.files.take(room)) {
        final path = f.path;
        if (path == null) continue;
        try {
          added.add(
            await ChatImageCodec.storePickedFile(
              chatId: chatId,
              sourcePath: path,
              fileName: f.name,
            ),
          );
        } catch (e) {
          SafeLog.d('store image failed', e);
          if (!_disposed) onNotice('$e');
        }
      }
      if (_disposed || added.isEmpty) return;
      _images.addAll(added);
      _notify();
    } catch (e) {
      SafeLog.d('pick images failed', e);
      if (!_disposed) onNotice('Could not pick images: $e');
    } finally {
      if (!_disposed) {
        _picking = false;
        _notify();
      }
    }
  }

  /// Attach pasted / dropped / keyboard-inserted images as pending images.
  Future<void> attachPastedImages(List<PastedImage> images) async {
    if (images.isEmpty) return;
    final room = ChatImageCodec.maxImagesPerPrompt - _images.length;
    if (room <= 0) {
      _showImageLimitSnack();
      return;
    }
    final added = <ChatImageRef>[];
    for (final img in images.take(room)) {
      try {
        added.add(
          await ChatImageCodec.storeBytes(
            chatId: chatId,
            bytes: img.bytes,
            fileName: img.name,
          ),
        );
      } catch (e) {
        SafeLog.d('store pasted image failed', e);
        if (!_disposed) onNotice('$e');
      }
    }
    if (_disposed || added.isEmpty) return;
    _images.addAll(added);
    _notify();
    if (images.length > room) _showImageLimitSnack();
  }

  /// Cmd/Ctrl+V and "Paste image": attach clipboard images when there are
  /// any, otherwise paste text as usual (unless [imagesOnly]).
  Future<void> paste({bool imagesOnly = false}) async {
    final images = await readClipboardImages(
      max: ChatImageCodec.maxImagesPerPrompt,
    );
    if (_disposed) return;
    if (images.isNotEmpty) {
      await attachPastedImages(images);
      return;
    }
    if (imagesOnly) {
      onNotice('No image on the clipboard');
      return;
    }
    final clip = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (_disposed || clip == null || clip.isEmpty) return;
    final value = text.value;
    final sel = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    text.value = TextEditingValue(
      text: value.text.replaceRange(sel.start, sel.end, clip),
      selection: TextSelection.collapsed(offset: sel.start + clip.length),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    text.removeListener(_onTextChanged);
    text.dispose();
    super.dispose();
  }
}

/// The bottom of the chat screen: attachments, slash menu, text field, mic
/// and send.
///
/// Stateless on purpose — every piece of state it paints lives in
/// [ChatComposerController], [VoiceDictationController] or the runtime
/// notifier, so a streaming turn rebuilds the composer only when something
/// the composer shows actually changed.
class ChatComposer extends StatelessWidget {
  const ChatComposer({
    super.key,
    required this.controller,
    required this.voice,
    required this.runtimeState,
    required this.enabled,
    required this.busy,
    required this.providerLabel,
    required this.connecting,
    required this.onSubmit,
    required this.onSlashCommand,
    required this.onStop,
    this.header,
    this.footer,
    this.holdToTalkOnSend,
  });

  final ChatComposerController controller;
  final VoiceDictationController voice;

  /// Phone: no separate mic — holding the send button dictates, and the
  /// circle shows a mic while there is nothing to send. Desktop keeps the
  /// mic button; holding a mouse button down to talk is nobody's habit.
  /// Null means "decide from the platform"; tests pass it explicitly because
  /// [useDesktopShell] reads the real `Platform`.
  final bool? holdToTalkOnSend;

  bool _holdToTalk(BuildContext context) =>
      holdToTalkOnSend ?? debugHoldToTalkOverride ?? !useDesktopShell(context);

  /// Forces the phone layout for tests that mount the whole [ChatScreen],
  /// which builds this widget without [holdToTalkOnSend]; [useDesktopShell]
  /// reads the real `Platform`, so nothing else can.
  @visibleForTesting
  static bool? debugHoldToTalkOverride;

  /// Live session shape — drives the hint and the Send/Queue/Stop button.
  final ValueListenable<({bool streaming, bool connected, int queuedCount})>
  runtimeState;

  /// False for a provider this build cannot talk to at all.
  final bool enabled;

  /// A send or /compress is in flight.
  final bool busy;
  final String providerLabel;

  /// Read at paint time, not watched: SSH bring-up must not rebuild the
  /// composer on every progress line.
  final bool Function() connecting;

  final Future<void> Function(String text, List<ChatImageRef> images) onSubmit;
  final Future<void> Function(String raw) onSlashCommand;
  final Future<void> Function() onStop;

  /// Archon's voice bar, when this chat is Archon. A builder, not a widget:
  /// it is rebuilt with the composer, not with the screen.
  final Widget Function(ThemeData theme)? header;

  /// Model + context footer — the live context reading belongs to the turn,
  /// so it refreshes whenever the composer does.
  final Widget Function(ThemeData theme)? footer;

  static const _slashCommands = [
    (cmd: 'compress', hint: 'Summarize this conversation for later schedules'),
    (cmd: 'schedule', hint: 'Schedule a prompt on the host'),
  ];

  Future<void> _submit() => controller.submit(
    onSubmit: onSubmit,
    onSlashCommand: onSlashCommand,
    enabled: enabled,
  );

  void _pickSlashCommand(String cmd) {
    if (cmd == 'compress') {
      controller.text.text = '/compress';
      unawaited(onSlashCommand('/compress'));
      return;
    }
    if (cmd == 'schedule') {
      controller.text.text = '/schedule ';
      controller.text.selection = const TextSelection.collapsed(offset: 10);
      controller.closeSlashMenu();
    }
  }

  Widget _buildSlashMenu(ThemeData theme) {
    final filter = controller.text.text
        .trimLeft()
        .replaceFirst('/', '')
        .toLowerCase();
    final matches = _slashCommands
        .where((c) => filter.isEmpty || c.cmd.startsWith(filter))
        .toList();
    if (matches.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        elevation: 2,
        borderRadius: BorderRadius.circular(8),
        color: theme.colorScheme.surfaceContainerHighest,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final c in matches)
              ListTile(
                dense: true,
                leading: Icon(
                  c.cmd == 'compress' ? Icons.compress : Icons.schedule,
                  size: 20,
                ),
                title: Text('/${c.cmd}'),
                subtitle: Text(c.hint),
                onTap: () => _pickSlashCommand(c.cmd),
              ),
          ],
        ),
      ),
    );
  }

  Widget _composerContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: [
        ...editableTextState.contextMenuButtonItems,
        ContextMenuButtonItem(
          label: 'Paste image',
          onPressed: () {
            ContextMenuController.removeAny();
            unawaited(controller.paste(imagesOnly: true));
          },
        ),
      ],
    );
  }

  void _onKeyboardInsertedContent(KeyboardInsertedContent content) {
    final bytes = content.data;
    if (bytes == null || bytes.isEmpty) return;
    unawaited(
      controller.attachPastedImages([
        (bytes: bytes, name: 'inserted.${extForImageMime(content.mimeType)}'),
      ]),
    );
  }

  Widget _buildVoiceHintBar(ThemeData theme) {
    if (voice.starting && !voice.recording) {
      // The hold has registered and the recogniser is coming up. Said out
      // loud, because on a phone this can take a second or two and a hold
      // that shows nothing for that long reads as broken.
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Starting microphone…',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }
    if (voice.transcribing) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Finishing speech…',
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }
    if (!voice.recording) return const SizedBox.shrink();

    final cancel = voice.cancelArmed;
    final locked = voice.locked;
    final lockHint = voice.lockArmed && !locked;
    final label = cancel
        ? 'Release to cancel'
        : locked
        ? 'Locked — tap stop when done'
        : lockHint
        ? 'Release to lock'
        : 'Slide left to cancel · up to lock';

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              AnimatedBuilder(
                animation: voice.pulse,
                builder: (context, child) {
                  final t = voice.pulse.value;
                  return Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: (cancel ? theme.colorScheme.error : Colors.red)
                          .withValues(alpha: 0.45 + 0.55 * t),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.red.withValues(alpha: 0.25 + 0.35 * t),
                          blurRadius: 6 + 8 * t,
                          spreadRadius: 1 + 2 * t,
                        ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(width: 8),
              Text(
                voice.elapsedLabel,
                style: theme.textTheme.labelLarge?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: cancel
                        ? theme.colorScheme.error
                        : theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (!locked && !cancel)
                Opacity(
                  opacity:
                      (voice.dragDx / VoiceDictationController.cancelThreshold)
                          .clamp(0.0, 1.0),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.chevron_left,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                      Text(
                        'Cancel',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                  ),
                ),
              if (lockHint || locked)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Icon(
                    Icons.lock,
                    size: 16,
                    color: theme.colorScheme.primary,
                  ),
                ),
            ],
          ),
          _liveWordsPreview(theme),
        ],
      ),
    );
  }

  /// The words recognised so far, under the recording row while the mic is
  /// held. Without this nothing showed until release, so a long dictation
  /// was a leap of faith — and a misheard opening went unnoticed until the
  /// whole thing landed in the composer.
  Widget _liveWordsPreview(ThemeData theme) {
    return ValueListenableBuilder<String>(
      valueListenable: voice.liveWords,
      builder: (context, words, _) {
        final tail = GcpSpeechService.tailForPreview(words);
        if (tail.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(top: 6, left: 18),
          child: Text(
            tail,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        );
      },
    );
  }

  /// Desktop: Enter sends, Shift+Enter inserts a newline.
  /// Cmd/Ctrl+V on any hardware keyboard; Enter-to-send on desktop only.
  KeyEventResult _composerKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.keyV) {
      final keyboard = HardwareKeyboard.instance;
      final apple = Platform.isMacOS || Platform.isIOS;
      final primary = apple
          ? keyboard.isMetaPressed
          : keyboard.isControlPressed;
      final other = apple ? keyboard.isControlPressed : keyboard.isMetaPressed;
      if (primary &&
          !other &&
          !keyboard.isShiftPressed &&
          !keyboard.isAltPressed) {
        unawaited(controller.paste());
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (!useDesktopShell()) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.enter &&
        event.logicalKey != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    // Let IME finish composition.
    if (controller.text.value.isComposingRangeValid) {
      return KeyEventResult.ignored;
    }
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    final shift =
        pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight);
    if (shift) return KeyEventResult.ignored;
    if (!busy) {
      unawaited(_submit());
    }
    return KeyEventResult.handled;
  }

  Widget _buildComposerField({
    required BuildContext context,
    required ThemeData theme,
    required bool streaming,
    required bool connected,
    int queuedCount = 0,
  }) {
    const fieldRadius = 26.0;
    final fill = theme.colorScheme.surfaceContainerHighest.withValues(
      alpha: 0.55,
    );
    final outline = theme.colorScheme.outlineVariant;

    final hint = () {
      if (connecting()) return 'Connecting agent…';
      if (queuedCount > 0) {
        return queuedCount == 1
            ? '1 follow-up waiting — Force run is above…'
            : '$queuedCount follow-ups waiting — Force run is above…';
      }
      if (streaming) {
        return 'Agent is busy — send to queue a follow-up…';
      }
      if (connected) return 'Message $providerLabel agent…';
      return 'Message agent…';
    }();

    // Row-inside-pill (not a Stack overlay) so mic/send stay inside the
    // rounded chrome on desktop density — the old bottomRight Stack let the
    // send circle hang past the curve.
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(fieldRadius),
        border: Border.all(color: outline),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 4, 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Focus(
                onKeyEvent: _composerKey,
                child: TextField(
                  controller: controller.text,
                  contextMenuBuilder: _composerContextMenu,
                  contentInsertionConfiguration: ContentInsertionConfiguration(
                    allowedMimeTypes: kInsertableImageMimeTypes,
                    onContentInserted: _onKeyboardInsertedContent,
                  ),
                  minLines: 1,
                  maxLines: 5,
                  textInputAction: useDesktopShell()
                      ? TextInputAction.newline
                      : TextInputAction.send,
                  enabled: enabled,
                  decoration: InputDecoration(
                    hintText: hint,
                    filled: false,
                    isDense: true,
                    contentPadding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                  ),
                  onSubmitted: useDesktopShell()
                      ? null
                      : (_) {
                          if (!busy) {
                            unawaited(_submit());
                          }
                        },
                ),
              ),
            ),
            if (!_holdToTalk(context)) ...[
              _buildInlineMicButton(context: context, theme: theme),
              const SizedBox(width: 2),
            ],
            _buildInlinePrimaryButton(
              context: context,
              theme: theme,
              streaming: streaming,
            ),
          ],
        ),
      ),
    );
  }

  /// Diameter of the composer's circular buttons (send / mic).
  ///
  /// 36 px is below every platform's minimum touch target, and these two sit
  /// side by side at the very bottom of a phone screen where the thumb is
  /// least accurate — a mis-hit sends instead of recording. Desktop keeps the
  /// compact circle: the pointer is exact and the composer row is short.
  ///
  /// Split out because [useDesktopShell] reads the real `Platform`, which no
  /// test can override — the rule is testable even where the shell is not.
  @visibleForTesting
  static double buttonSizeFor({required bool desktop}) => desktop ? 36 : 44;

  double _buttonSize(BuildContext context) =>
      buttonSizeFor(desktop: useDesktopShell(context));

  /// Filled circle inside the composer: Send, Queue, or Stop.
  Widget _buildInlinePrimaryButton({
    required BuildContext context,
    required ThemeData theme,
    required bool streaming,
  }) {
    // Only block on an in-flight send/compress. `connecting` used to freeze
    // the button as a spinner for the whole SSH/ADSM bring-up (often stuck on
    // a misleading "Claude ACP ready"), so users could type but never send.
    // The send path still awaits bring-up before delivering.
    final hasPayload = controller.hasText || controller.images.isNotEmpty;
    final isStop = streaming && !hasPayload;
    final isQueue = streaming && hasPayload;
    final isEnabled = !busy && enabled && (streaming || hasPayload);
    final holdToTalk = _holdToTalk(context);
    final canRecord = holdToTalk && enabled && !busy;
    final size = _buttonSize(context);

    if (holdToTalk && voice.locked && voice.recording) {
      // Locked recording: the one button is Stop & transcribe.
      return _buildLockedStopButton(theme: theme, size: size);
    }

    // With nothing to send the circle is the mic: still lit, so it reads as
    // something you can act on, and a tap explains the hold.
    final showsMic = holdToTalk && !streaming && !hasPayload && !busy;
    final tooltip = isStop
        ? 'Stop'
        : isQueue
        ? 'Queue message'
        : showsMic
        ? 'Hold to dictate'
        : 'Send';
    final lit = isEnabled || (showsMic && canRecord);

    Future<void> onTap() async {
      if (isStop) {
        await onStop();
        return;
      }
      if (isEnabled) {
        unawaited(_submit());
        return;
      }
      if (showsMic && canRecord) {
        controller.onNotice('Hold the button to dictate.');
      }
    }

    final button = Tooltip(
      message: tooltip,
      // A Tooltip owns a long-press recognizer of its own, and being deeper
      // in the tree it won the arena: the hold showed "Hold to dictate" and
      // never reached the recorder. Hold-to-talk keeps the label for
      // semantics only.
      triggerMode: holdToTalk ? TooltipTriggerMode.manual : null,
      child: Material(
        color: lit
            ? theme.colorScheme.onSurface
            : theme.colorScheme.onSurface.withValues(alpha: 0.35),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          // Hold-to-talk needs the tap and the long press on one surface, so
          // the gestures are arbitrated by the GestureDetector below; InkWell
          // here only paints the ripple.
          onTap: holdToTalk ? null : (!isEnabled ? null : onTap),
          child: SizedBox(
            width: size,
            height: size,
            child: Center(
              child: busy
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: theme.colorScheme.surface,
                      ),
                    )
                  : Icon(
                      isStop
                          ? Icons.stop_rounded
                          : isQueue
                          ? Icons.playlist_add
                          : showsMic
                          ? Icons.mic_none_outlined
                          : Icons.arrow_upward_rounded,
                      size: isStop ? 20 : 22,
                      color: theme.colorScheme.surface,
                    ),
            ),
          ),
        ),
      ),
    );
    if (!holdToTalk) return button;

    // Tap = the button's action; hold = dictate, with the same slide-left to
    // cancel and slide-up to lock as the old mic. Release is always wired
    // and never gated on the recording flag — the controller decides, and a
    // release that lands while the recorder is still starting is deferred
    // rather than dropped (see [VoiceDictationController.release]).
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: (isEnabled || (showsMic && canRecord) || isStop)
          ? () => unawaited(onTap())
          : null,
      onLongPressStart: canRecord
          ? (_) {
              // Release-mode breadcrumb: "nothing happens when I hold" needs
              // to be answerable from the Diagnostics tile.
              SafeLog.event('voice.hold', fields: {'showsMic': showsMic});
              unawaited(voice.press());
            }
          : null,
      child: Listener(
        // The long press fires half a second in; the recogniser's own
        // start-up is longer still on a phone. Warm it the moment the finger
        // lands so the hold records at once (see [VoiceDictationController.prewarm]).
        onPointerDown: canRecord ? (_) => voice.prewarm() : null,
        onPointerMove: (e) => voice.dragBy(e.delta),
        onPointerUp: (_) => unawaited(voice.release()),
        onPointerCancel: (_) => unawaited(voice.release()),
        child: AnimatedBuilder(
          animation: voice.pulse,
          builder: (context, _) {
            if (!voice.recording) return button;
            return _buildRecordingCircle(theme: theme, size: size);
          },
        ),
      ),
    );
  }

  /// The red, pulsing circle while a hold is recording: the finger's drag
  /// moves it, a lock glyph rises as the slide-up arms, and the icon turns
  /// into a bin once the slide-left has armed cancel.
  Widget _buildRecordingCircle({required ThemeData theme, required double size}) {
    final pulse = voice.pulse.value;
    final cancel = voice.cancelArmed;
    return Transform.translate(
      offset: Offset(voice.dragDx * 0.25, voice.dragDy * 0.2),
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            if (!cancel)
              Positioned(
                top: -22,
                child: Opacity(
                  opacity: (-voice.dragDy / 56).clamp(0.0, 1.0),
                  child: Icon(
                    Icons.lock_outline,
                    size: 16,
                    color: theme.colorScheme.primary,
                  ),
                ),
              ),
            Material(
              color: cancel
                  ? theme.colorScheme.error
                  : Color.lerp(
                      theme.colorScheme.error,
                      const Color(0xFFE53935),
                      pulse,
                    )!,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: size,
                height: size,
                child: Icon(
                  cancel ? Icons.delete_outline : Icons.mic_none_outlined,
                  size: 22,
                  color: theme.colorScheme.onError,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLockedStopButton({
    required ThemeData theme,
    required double size,
  }) {
    return Tooltip(
      message: 'Stop & transcribe',
      child: Material(
        color: theme.colorScheme.primary,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: busy ? null : () => unawaited(voice.finish()),
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(
              Icons.stop_rounded,
              size: 20,
              color: theme.colorScheme.onPrimary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInlineMicButton({
    required BuildContext context,
    required ThemeData theme,
  }) {
    final size = _buttonSize(context);

    if (voice.locked && voice.recording) {
      return Tooltip(
        message: 'Stop & transcribe',
        child: Material(
          color: theme.colorScheme.primary,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: busy ? null : () => unawaited(voice.finish()),
            child: SizedBox(
              width: size,
              height: size,
              child: Icon(
                Icons.stop_rounded,
                size: 20,
                color: theme.colorScheme.onPrimary,
              ),
            ),
          ),
        ),
      );
    }

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: busy || !enabled
          ? null
          : (_) => unawaited(voice.press()),
      // Release is always wired, never gated on the recording flag. Gating it
      // here meant a quick tap — up before the recorder finished starting —
      // had no handler to run, so recording latched on with no Stop button;
      // [VoiceDictationController.release] does the gating (and defers a
      // release that lands mid-startup).
      onPointerMove: (e) => voice.dragBy(e.delta),
      onPointerUp: (_) => unawaited(voice.release()),
      onPointerCancel: (_) => unawaited(voice.release()),
      child: AnimatedBuilder(
        animation: voice.pulse,
        builder: (context, _) {
          final pulse = voice.recording ? voice.pulse.value : 0.0;
          final cancel = voice.cancelArmed;
          final recording = voice.recording;

          return Transform.translate(
            offset: recording
                ? Offset(voice.dragDx * 0.25, voice.dragDy * 0.2)
                : Offset.zero,
            child: SizedBox(
              width: size,
              height: size,
              child: Stack(
                alignment: Alignment.center,
                clipBehavior: Clip.none,
                children: [
                  if (recording && !cancel)
                    Positioned(
                      top: -22,
                      child: Opacity(
                        opacity: (-voice.dragDy / 56).clamp(0.0, 1.0),
                        child: Icon(
                          Icons.lock_outline,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                    ),
                  Material(
                    color: cancel
                        ? theme.colorScheme.error
                        : recording
                        ? Color.lerp(
                            theme.colorScheme.error,
                            const Color(0xFFE53935),
                            pulse,
                          )!
                        : Colors.transparent,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: SizedBox(
                      width: size,
                      height: size,
                      child: Icon(
                        cancel ? Icons.delete_outline : Icons.mic_none_outlined,
                        size: 22,
                        color: cancel || recording
                            ? theme.colorScheme.onError
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildAttachmentStrip(BuildContext context, ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: SizedBox(
        height: 72,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: controller.images.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (context, i) {
            final img = controller.images[i];
            final path = img.absolutePath;
            return Stack(
              clipBehavior: Clip.none,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: path == null
                      ? Container(
                          width: 72,
                          height: 72,
                          color: theme.colorScheme.surfaceContainerHighest,
                          child: const Icon(Icons.image),
                        )
                      : Image(
                          image: thumbnailImage(
                            File(path),
                            logicalSize: 72,
                            devicePixelRatio: MediaQuery.devicePixelRatioOf(
                              context,
                            ),
                          ),
                          width: 72,
                          height: 72,
                          fit: BoxFit.cover,
                        ),
                ),
                Positioned(
                  top: -6,
                  right: -6,
                  child: IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    onPressed: () => controller.removeImage(i),
                    icon: const Icon(Icons.close, size: 14),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<
      ({bool streaming, bool connected, int queuedCount})
    >(
      valueListenable: runtimeState,
      builder: (context, runtime, _) {
        // One builder for both controllers: dictation state used to arrive as
        // `setState` on the chat screen, rebuilding the transcript for a 1 Hz
        // elapsed-second tick.
        return ListenableBuilder(
          listenable: Listenable.merge([controller, voice]),
          builder: (context, _) {
            final theme = Theme.of(context);
            return RepaintBoundary(
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (voice.starting ||
                          voice.recording ||
                          voice.transcribing)
                        _buildVoiceHintBar(theme),
                      if (controller.images.isNotEmpty)
                        _buildAttachmentStrip(context, theme),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          IconButton(
                            tooltip: 'Attach image',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 40,
                              minHeight: 36,
                            ),
                            onPressed: controller.picking || !enabled
                                ? null
                                : () => unawaited(controller.pickImages()),
                            icon: controller.picking
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.add_photo_alternate_outlined,
                                  ),
                          ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (controller.showSlashMenu)
                                  _buildSlashMenu(theme),
                                // Archon is the one chat you can hold a
                                // conversation with out loud.
                                if (header != null) header!(theme),
                                _buildComposerField(
                                  context: context,
                                  theme: theme,
                                  streaming: runtime.streaming,
                                  connected: runtime.connected,
                                  queuedCount: runtime.queuedCount,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      if (footer != null) footer!(theme),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
