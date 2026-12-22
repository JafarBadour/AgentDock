import 'package:flutter/material.dart';

import '../../data/models/browser_visit.dart';
import 'browser_url.dart';

/// Looks up this host's history for what is typed so far.
typedef BrowserSuggest = Future<List<BrowserVisit>> Function(String query);

/// The address row: the current URL until you tap it, then a field with the
/// host's history underneath.
///
/// Suggestions come in through [suggest] rather than from a provider so a
/// widget test can drive the whole interaction with a plain list.
class BrowserUrlBar extends StatefulWidget {
  const BrowserUrlBar({
    super.key,
    required this.url,
    required this.suggest,
    required this.onSubmit,
    this.onOpenExternally,
  });

  /// The page currently shown; what the field starts with when tapped.
  final String url;

  final BrowserSuggest suggest;

  /// Called with a loadable URL — already normalized.
  final ValueChanged<String> onSubmit;

  /// Hand this page to the system browser, if the platform has one.
  final VoidCallback? onOpenExternally;

  @override
  State<BrowserUrlBar> createState() => BrowserUrlBarState();
}

class BrowserUrlBarState extends State<BrowserUrlBar> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  bool _editing = false;
  List<BrowserVisit> _suggestions = const [];

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _startEditing() {
    setState(() {
      _editing = true;
      _controller.text = widget.url;
      _controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _controller.text.length,
      );
    });
    _focus.requestFocus();
    // The whole address is selected and about to be replaced, so suggest
    // from the full history rather than filtering by a URL the user is on
    // their way out of — filtering by it finds nothing but itself.
    _refreshSuggestions('');
  }

  void _stopEditing() {
    setState(() {
      _editing = false;
      _suggestions = const [];
    });
  }

  Future<void> _refreshSuggestions(String query) async {
    final results = await widget.suggest(query);
    // The field may have closed, or moved on to a later keystroke.
    if (!mounted || !_editing) return;
    setState(() => _suggestions = results);
  }

  void _submit(String raw) {
    final url = normalizeBrowserUrl(raw);
    if (url == null) return;
    _stopEditing();
    widget.onSubmit(url);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // One TapRegion around the field *and* its suggestions: with
    // `onTapOutside` on the field alone, tapping a suggestion counted as
    // outside, closed the list mid-gesture, and the row's onTap never fired.
    return TapRegion(
      onTapOutside: (_) {
        if (_editing) _stopEditing();
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
            child: _editing ? _field() : _display(theme),
          ),
          if (_editing && _suggestions.isNotEmpty)
            // A bounded box, not Flexible: this Column sits inside another
            // one and gets unbounded height, which a flex child cannot take.
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: ListView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: _suggestions.length,
                itemBuilder: (context, index) {
                  final visit = _suggestions[index];
                  return ListTile(
                    dense: true,
                    leading: const Icon(Icons.history, size: 18),
                    title: Text(
                      visit.title.isEmpty ? visit.url : visit.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      visit.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => _submit(visit.url),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _display(ThemeData theme) {
    final label = widget.url.isEmpty ? 'Enter an address' : widget.url;
    return Row(
      children: [
        Expanded(
          child: InkWell(
            key: const Key('browser-url-display'),
            borderRadius: BorderRadius.circular(20),
            onTap: _startEditing,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest
                    .withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                children: [
                  Icon(
                    widget.url.startsWith('https://')
                        ? Icons.lock_outline
                        : Icons.public,
                    size: 15,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (widget.onOpenExternally != null)
          IconButton(
            tooltip: 'Open in system browser',
            icon: const Icon(Icons.open_in_new, size: 20),
            onPressed: widget.onOpenExternally,
          ),
      ],
    );
  }

  Widget _field() {
    return TextField(
      key: const Key('browser-url-field'),
      controller: _controller,
      focusNode: _focus,
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: TextInputType.url,
      textInputAction: TextInputAction.go,
      decoration: InputDecoration(
        isDense: true,
        filled: true,
        hintText: 'Address or search',
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)),
        prefixIcon: const Icon(Icons.search, size: 18),
        suffixIcon: IconButton(
          key: const Key('browser-url-clear'),
          tooltip: 'Clear',
          icon: const Icon(Icons.close, size: 18),
          onPressed: () {
            // Empty field but still open: clearing is for retyping, and
            // closing the bar here would throw away the tap that opened it.
            _controller.clear();
            _refreshSuggestions('');
          },
        ),
      ),
      onChanged: _refreshSuggestions,
      onSubmitted: _submit,
    );
  }
}
