import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/settings.dart';

final _spaces = RegExp(r'\s+');

/// Whether every word of [query] is found, case aside, in one of [texts]. An empty query
/// finds everything.
bool searchMatches(String query, Iterable<String?> texts) {
  final words = query.toLowerCase().split(_spaces)
    ..removeWhere((word) => word.isEmpty);
  if (words.isEmpty) return true;
  final haystack = [
    for (final text in texts)
      if (text != null) text.toLowerCase(),
  ];
  return words.every((word) => haystack.any((text) => text.contains(word)));
}

const _satsPerBitcoin = 100000000;

/// How an amount is searched for: in sats, and in bitcoin with all eight places, so "0.001"
/// and "100000" both find 100,000 sats.
List<String> amountSearchTexts(int sats) {
  final whole = sats.abs() ~/ _satsPerBitcoin;
  final places = (sats.abs() % _satsPerBitcoin).toString().padLeft(8, '0');
  return ['$sats', '${sats < 0 ? '-' : ''}$whole.$places'];
}

/// What the user searches a wallet's tables for, and asks to search with ⌘F.
class TableSearch extends ChangeNotifier {
  String _query = '';
  int _requests = 0;

  String get query => _query;

  set query(String query) {
    if (query == _query) return;
    _query = query;
    notifyListeners();
  }

  /// Counts the times the user asked to search, so the field takes the keyboard each time.
  int get requests => _requests;

  void request() {
    _requests++;
    notifyListeners();
  }
}

/// Whether a search may find rows by their amounts. Not while the balance is hidden: which
/// rows a typed amount finds would show what the hidden amounts are. Inside a scope the
/// tables also rebuild as the balance is hidden or shown.
bool searchesAmounts(BuildContext context) =>
    context
        .dependOnInheritedWidgetOfExactType<TableSearchScope>()
        ?.searchesAmounts ??
    !(SettingsContext.of(context)?.settings.hideBalance() ?? false);

/// Hands the tables below it the search they filter by.
class TableSearchScope extends InheritedNotifier<TableSearch> {
  /// False while the balance is hidden. Null leaves the tables to read the setting.
  final bool? searchesAmounts;

  const TableSearchScope({
    super.key,
    required TableSearch search,
    this.searchesAmounts,
    required super.child,
  }) : super(notifier: search);

  @override
  bool updateShouldNotify(TableSearchScope oldWidget) =>
      super.updateShouldNotify(oldWidget) ||
      searchesAmounts != oldWidget.searchesAmounts;

  /// What the tables show matches for, or an empty query outside a scope.
  static String queryOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<TableSearchScope>()
          ?.notifier
          ?.query ??
      '';
}

/// The search field above a wallet's tables. ⌘F (Ctrl+F elsewhere) gives it the keyboard, and
/// Esc clears it and hands the keyboard back.
class TableSearchField extends StatefulWidget {
  final TableSearch search;

  const TableSearchField({super.key, required this.search});

  @override
  State<TableSearchField> createState() => _TableSearchFieldState();
}

class _TableSearchFieldState extends State<TableSearchField> {
  late final _text = TextEditingController(text: widget.search.query);
  final _focus = FocusNode(debugLabel: 'table search');

  /// The requests already answered. Read as the field appears, so only a later one counts.
  int _requests = 0;

  /// What had the keyboard when the user asked to search, followed by its
  /// focusable ancestors, so Esc returns focus to the row or its table.
  List<FocusNode> _returnTo = const [];

  @override
  void initState() {
    super.initState();
    _requests = widget.search.requests;
    widget.search.addListener(_onSearch);
    _focus.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(TableSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.search == widget.search) return;
    oldWidget.search.removeListener(_onSearch);
    _requests = widget.search.requests;
    _returnTo = const [];
    if (widget.search.query != _text.text) _text.text = widget.search.query;
    widget.search.addListener(_onSearch);
  }

  @override
  void dispose() {
    widget.search.removeListener(_onSearch);
    _focus.removeListener(_onFocusChange);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (!_focus.hasFocus) _returnTo = const [];
  }

  void _onSearch() {
    if (widget.search.query != _text.text) _text.text = widget.search.query;
    if (widget.search.requests != _requests) {
      _requests = widget.search.requests;
      final focused = FocusManager.instance.primaryFocus;
      if (focused != null && focused != _focus) {
        final returnTo = <FocusNode>[];
        if (focused is! FocusScopeNode) {
          if (focused.canRequestFocus) returnTo.add(focused);
          for (final ancestor in focused.ancestors) {
            // Stop at the enclosing FocusScope so Esc never walks above the
            // page's Shortcuts and Actions into an outer scope.
            if (ancestor is FocusScopeNode) break;
            if (ancestor.canRequestFocus) returnTo.add(ancestor);
          }
        }
        _returnTo = returnTo;
      }
      _focus.requestFocus();
      _text.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _text.text.length,
      );
    }
  }

  void _clear() {
    widget.search.query = '';
    final returnTo = _returnTo;
    _returnTo = const [];
    if (!_focus.hasFocus) return;
    // A row the search hid has gone, so fall back to its table or unfocus into
    // the enclosing scope.
    for (final node in returnTo) {
      if (node.parent != null &&
          (node.context?.mounted ?? false) &&
          node.canRequestFocus &&
          node is! FocusScopeNode) {
        node.requestFocus();
        return;
      }
    }
    _focus.unfocus();
  }

  @override
  Widget build(BuildContext context) {
    final height = _fieldHeight * columnScale(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _clear},
      child: ListenableBuilder(
        listenable: _text,
        builder: (context, _) => TextField(
          controller: _text,
          focusNode: _focus,
          onChanged: (query) => widget.search.query = query,
          decoration: InputDecoration(
            isDense: true,
            // No taller than the view strip beside it, so the tables keep their rows, and
            // taller with larger text, so the text stays whole.
            constraints: BoxConstraints(maxHeight: height),
            contentPadding: const EdgeInsets.symmetric(horizontal: 8),
            prefixIcon: const Icon(Icons.search_rounded, size: 18),
            prefixIconConstraints: const BoxConstraints(
              minWidth: _iconBox,
              minHeight: _iconBox,
            ),
            hintText: 'Search',
            border: const OutlineInputBorder(),
            suffixIcon: _text.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Clear search',
                    iconSize: 16,
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                    onPressed: _clear,
                    icon: const Icon(Icons.close_rounded),
                  ),
            suffixIconConstraints: const BoxConstraints(
              minWidth: _iconBox,
              minHeight: _iconBox,
            ),
          ),
        ),
      ),
    );
  }
}

const _fieldHeight = 32.0;
const _iconBox = 32.0;

/// The table body when a search finds nothing.
class NoMatches extends StatelessWidget {
  final String query;

  const NoMatches(this.query, {super.key});

  @override
  Widget build(BuildContext context) => Center(
    // Read out as the search changes, so a screen reader hears that nothing matches.
    child: Semantics(
      liveRegion: true,
      child: Text('Nothing matches “${query.trim()}”'),
    ),
  );
}
