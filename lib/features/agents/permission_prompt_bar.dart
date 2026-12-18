import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_theme.dart';
import '../../app/platform_layout.dart';
import '../../services/cursor_acp_service.dart';

/// Ask-mode approval strip — compact card above the composer.
///
/// "Always" is the most consequential button in the app: it widens this
/// agent's permissions for the rest of the session. This bar used to elide the
/// title *and* the command to one line each with nothing tappable but the
/// buttons, so the only way to find out what was being approved was to approve
/// it. Tapping the text expands it in place; long-press opens the whole
/// request (and the same buttons) in a sheet.
@visibleForTesting
class PermissionPromptBar extends StatefulWidget {
  const PermissionPromptBar({
    super.key,
    required this.request,
    required this.onSelect,
  });

  final PendingPermissionRequest request;
  final void Function(String optionId) onSelect;

  /// Minimum height of an option button.
  ///
  /// 28 px with `shrinkWrap` put the most consequential button in the app
  /// under every platform's minimum touch target. Phone gets 44; desktop,
  /// where the pointer is precise, keeps the compact strip.
  ///
  /// Split out because [useDesktopShell] reads the real `Platform`, which no
  /// test can override — the rule is testable even where the shell is not.
  @visibleForTesting
  static double buttonMinHeight({required bool desktop}) => desktop ? 30 : 44;


  @override
  State<PermissionPromptBar> createState() => _PermissionPromptBarState();
}

class _PermissionPromptBarState extends State<PermissionPromptBar> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant PermissionPromptBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A different request is a different decision — never let the previous
    // one's expanded state make this one look already-read.
    if (oldWidget.request.requestId != widget.request.requestId) {
      _expanded = false;
    }
  }

  static String _shortLabel(PermissionOption o) {
    if (o.isAllowAlways) return 'Always';
    if (o.isReject) return 'Deny';
    if (o.isAllowOnce) return 'Allow';
    final n = o.name.trim();
    final lower = n.toLowerCase();
    if (lower.startsWith('allow once')) return 'Allow';
    if (lower.startsWith('allow always')) return 'Always';
    if (lower.startsWith('reject') || lower.startsWith('deny')) return 'Deny';
    return n.length > 14 ? '${n.substring(0, 13)}…' : n;
  }

  /// Allow → Always → Deny, so the primary action sits first.
  static List<PermissionOption> _sortedOptions(
    PendingPermissionRequest request,
  ) {
    final options = request.options.isNotEmpty
        ? request.options
        : const [
            PermissionOption(
              optionId: 'allow-once',
              name: 'Allow once',
              kind: 'allow_once',
            ),
            PermissionOption(
              optionId: 'reject-once',
              name: 'Reject',
              kind: 'reject_once',
            ),
          ];
    return [...options]..sort((a, b) {
      int rank(PermissionOption o) {
        if (o.isAllowOnce) return 0;
        if (o.isAllowAlways) return 1;
        if (o.isReject) return 2;
        return 3;
      }

      return rank(a).compareTo(rank(b));
    });
  }

  /// The whole request, unelided, with the same choices.
  Future<void> _showDetails() async {
    final request = widget.request;
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final desc = request.description?.trim();
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 18,
                      color: AppColors.accent,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Permission request',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SelectableText(
                          request.title.trim().isEmpty
                              ? 'Allow this action?'
                              : request.title.trim(),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (desc != null && desc.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          SelectableText(
                            desc,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontFamily: 'monospace',
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                for (final o in _sortedOptions(request))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 48),
                          backgroundColor: o.isReject
                              ? theme.colorScheme.surfaceContainerHighest
                              : o.isAllowAlways
                              ? AppColors.accent.withValues(alpha: 0.2)
                              : AppColors.accent,
                          foregroundColor: o.isReject
                              ? theme.colorScheme.onSurfaceVariant
                              : o.isAllowAlways
                              ? AppColors.accent
                              : AppColors.deep,
                        ),
                        onPressed: () => Navigator.pop(ctx, o.optionId),
                        child: Text(o.name.trim().isEmpty
                            ? _shortLabel(o)
                            : o.name.trim()),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (chosen != null) widget.onSelect(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final desktop = useDesktopShell(context);
    final sorted = _sortedOptions(widget.request);

    final title = widget.request.title.trim();
    final desc = widget.request.description?.trim();
    final hasDesc = desc != null && desc.isNotEmpty;

    final double minHeight = PermissionPromptBar.buttonMinHeight(
      desktop: desktop,
    );
    ButtonStyle filled(Color background, Color foreground, double hPad) =>
        FilledButton.styleFrom(
          visualDensity: desktop ? VisualDensity.compact : null,
          padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 5),
          minimumSize: Size(0, minHeight),
          backgroundColor: background,
          foregroundColor: foreground,
          textStyle: theme.textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        );
    final allowStyle = filled(AppColors.accent, AppColors.deep, 14);
    final alwaysStyle = filled(
      AppColors.accent.withValues(alpha: 0.2),
      AppColors.accent,
      12,
    );
    final denyStyle = TextButton.styleFrom(
      visualDensity: desktop ? VisualDensity.compact : null,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      minimumSize: Size(0, minHeight),
      foregroundColor: scheme.onSurfaceVariant,
      textStyle: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w600,
      ),
    );

    Widget optionButton(PermissionOption o) {
      final label = _shortLabel(o);
      if (o.isAllowOnce) {
        return FilledButton(
          style: allowStyle,
          onPressed: () => widget.onSelect(o.optionId),
          child: Text(label),
        );
      }
      if (o.isAllowAlways) {
        return FilledButton(
          style: alwaysStyle,
          onPressed: () => widget.onSelect(o.optionId),
          child: Text(label),
        );
      }
      return TextButton(
        style: denyStyle,
        onPressed: () => widget.onSelect(o.optionId),
        child: Text(label),
      );
    }

    final text = InkWell(
      onTap: () => setState(() => _expanded = !_expanded),
      onLongPress: () => unawaited(_showDetails()),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title.isEmpty ? 'Allow this action?' : title,
                    maxLines: _expanded ? null : 1,
                    overflow: _expanded
                        ? TextOverflow.clip
                        : TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      height: 1.25,
                    ),
                  ),
                  // The command preview is the whole point of the prompt, so
                  // it stays on screen under the title rather than being the
                  // first thing dropped.
                  if (hasDesc)
                    Text(
                      desc,
                      maxLines: _expanded ? null : 2,
                      overflow: _expanded
                          ? TextOverflow.clip
                          : TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontFamily: 'monospace',
                        height: 1.3,
                      ),
                    ),
                  if (!_expanded)
                    Text(
                      'Tap to read it all · long-press for details',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                        fontSize: 10,
                      ),
                    ),
                ],
              ),
            ),
            Icon(
              _expanded
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );

    return Material(
      color: scheme.surfaceContainerHigh,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: AppColors.accent.withValues(alpha: 0.35)),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final header = Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Icon(
                      Icons.shield_outlined,
                      size: 14,
                      color: AppColors.accent.withValues(alpha: 0.95),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: text),
                ],
              );
              final buttons = [
                for (var i = 0; i < sorted.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  optionButton(sorted[i]),
                ],
              ];
              // Wide shells keep the one-line strip; a phone gets the buttons
              // on their own row so neither the text nor the targets shrink.
              if (constraints.maxWidth >= 520) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: header),
                    const SizedBox(width: 8),
                    ...buttons,
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  header,
                  const SizedBox(height: 6),
                  Row(mainAxisAlignment: MainAxisAlignment.end, children: buttons),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
