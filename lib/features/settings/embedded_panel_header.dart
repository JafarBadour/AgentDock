import 'package:flutter/material.dart';

/// Back arrow + title (+ actions) for a Settings page embedded in the desktop
/// panel, where there is no AppBar to carry them.
///
/// Four screens had hand-rolled copies of this row with drifting padding.
class EmbeddedPanelHeader extends StatelessWidget {
  const EmbeddedPanelHeader({
    super.key,
    required this.title,
    required this.onBack,
    this.actions = const [],
    this.showDivider = true,
  });

  final String title;
  final VoidCallback onBack;
  final List<Widget> actions;
  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back),
                onPressed: onBack,
              ),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ...actions,
            ],
          ),
        ),
        if (showDivider) const Divider(height: 1),
      ],
    );
  }
}
