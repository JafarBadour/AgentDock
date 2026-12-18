import 'package:flutter/material.dart';

import '../../data/models/agent_mode.dart';

/// Mode, model and permission, above the transcript.
///
/// Horizontally scrollable because the model name comes from the agent's own
/// catalog and runs long; the three chips never wrap and never shrink the
/// transcript.
class ChatToolbarRow extends StatelessWidget {
  const ChatToolbarRow({
    super.key,
    required this.mode,
    required this.modelLabel,
    required this.modelDetail,
    required this.permission,
    required this.onPickMode,
    required this.onPickModel,
    required this.onTogglePermission,
  });

  final AgentSessionMode mode;
  final String modelLabel;

  /// Context usage when a turn has reported it, else the model's badges.
  final String? modelDetail;
  final PermissionPolicy permission;

  final VoidCallback onPickMode;
  final VoidCallback onPickModel;
  final VoidCallback onTogglePermission;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Row(
          children: [
            ToolbarChip(
              icon: Icons.tune,
              label: mode.label,
              opensMenu: true,
              onTap: onPickMode,
            ),
            const SizedBox(width: 8),
            ToolbarChip(
              icon: Icons.auto_awesome_outlined,
              label: modelLabel,
              detail: modelDetail,
              opensMenu: true,
              onTap: onPickModel,
            ),
            const SizedBox(width: 8),
            ToolbarChip(
              icon: permission == PermissionPolicy.allowAll
                  ? Icons.verified_user_outlined
                  : Icons.privacy_tip_outlined,
              label: permission.label,
              selected: permission == PermissionPolicy.allowAll,
              onTap: onTogglePermission,
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact toolbar control. Sized for a phone: icon, short label, and an
/// optional detail line that is dropped when there is no room.
class ToolbarChip extends StatelessWidget {
  const ToolbarChip({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.detail,
    this.selected = false,
    this.opensMenu = false,
  });

  final IconData icon;
  final String label;
  final String? detail;
  final bool selected;
  final bool opensMenu;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final foreground = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurface;

    return Material(
      color: selected ? scheme.secondaryContainer : scheme.surface,
      shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 7, 10, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: foreground),
              const SizedBox(width: 7),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: foreground,
                      ),
                    ),
                    if (detail != null && detail!.isNotEmpty)
                      Text(
                        detail!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              if (opensMenu)
                Icon(
                  Icons.expand_more,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
