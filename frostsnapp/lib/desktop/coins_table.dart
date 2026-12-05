import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
import 'package:frostsnap/desktop/change_address.dart';
import 'package:frostsnap/desktop/row_menu.dart';
import 'package:frostsnap/desktop/table_columns.dart';
import 'package:frostsnap/desktop/table_keyboard.dart';
import 'package:frostsnap/desktop/table_layout.dart';
import 'package:frostsnap/desktop/table_search.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/desktop/tx_table.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_coins.dart';

/// Freezes or unfreezes each coin, carrying on past a failure so one bad
/// coin does not leave the rest unchanged. Returns the coins that failed and
/// why; what actually happened is read back from the wallet, never assumed.
List<(Coin, Object)> setCoinsFrozen(
  List<Coin> coins,
  bool frozen,
  void Function(Coin coin) setOne,
) {
  final failures = <(Coin, Object)>[];
  for (final coin in coins) {
    try {
      setOne(coin);
    } catch (error) {
      failures.add((coin, error));
    }
  }
  return failures;
}

/// The wallet's coins as a table: pick several with the mouse or keyboard,
/// then spend or freeze them together.
class CoinsTable extends StatefulWidget {
  final List<Coin> coins;

  /// The chain tip, which turns a confirmation height into a count.
  final int tipHeight;
  final ValueChanged<List<Coin>> onSpend;
  final void Function(List<Coin> coins, bool frozen) onSetFrozen;
  final ValueChanged<Coin> onCopyAddress;
  final ValueChanged<Coin> onCopyOutpoint;
  final ValueChanged<Coin> onEditLabel;
  final ValueChanged<Coin> onExplore;

  /// Where the column widths and sort are kept. Without one they last while the table shows.
  final TableLayoutStore? layoutStore;

  const CoinsTable({
    super.key,
    required this.coins,
    required this.tipHeight,
    required this.onSpend,
    required this.onSetFrozen,
    required this.onCopyAddress,
    required this.onCopyOutpoint,
    required this.onEditLabel,
    required this.onExplore,
    this.layoutStore,
  });

  @override
  State<CoinsTable> createState() => CoinsTableState();
}

class CoinsTableState extends State<CoinsTable> {
  /// [coinKey]s of the chosen coins.
  Set<String> selection = {};

  /// Where a Shift-click extends from.
  String? _anchor;

  final _menu = GlobalKey<RowMenuState<List<Coin>>>();

  /// Holds the keyboard when no row does, so Select All reaches the table
  /// as soon as it shows, and again after a button that had the keyboard
  /// goes away.
  final _tableFocus = FocusNode(debugLabel: 'coins table', skipTraversal: true);

  final _rows = GlobalKey<TableRowsState>();

  late final _layout = TableLayoutController<Coin>(
    columns: coinColumns,
    naturalSort: coinsNaturalSort,
    store: widget.layoutStore,
  );

  /// The coins in the order the table shows them.
  List<Coin> _shown = const [];

  @override
  void initState() {
    super.initState();
    _layout.addListener(_relayout);
    FocusManager.instance.addListener(_onFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
      final focused = FocusManager.instance.primaryFocus?.context;
      // Never out of a text field the user is typing in.
      if (focused != null &&
          focused.mounted &&
          focused.findAncestorWidgetOfExactType<EditableText>() != null) {
        return;
      }
      _tableFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onFocusChange);
    _layout.removeListener(_relayout);
    _layout.dispose();
    _tableFocus.dispose();
    super.dispose();
  }

  /// Reclaims table focus when an unfocus (for example after leaving search or
  /// clicking empty space) lands on the enclosing scope, so Select All and the
  /// arrow keys keep reaching this table.
  void _onFocusChange() {
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
    final scope = _tableFocus.enclosingScope;
    if (scope != null && FocusManager.instance.primaryFocus == scope) {
      _tableFocus.requestFocus();
    }
  }

  void _relayout() => setState(() {});

  @override
  void didUpdateWidget(CoinsTable oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A coin spent, or gone in a reorg, leaves the selection with the list.
    // One frozen elsewhere stays, and turns Spend selected off.
    final present = {for (final coin in widget.coins) coinKey(coin)};
    selection = selection.intersection(present);
    if (!present.contains(_anchor)) _anchor = null;
  }

  /// The picked coins on show. A search can hide picked coins, and the band's Spend and
  /// Freeze act on what the user sees, as the row menu and Select All do.
  List<Coin> get _selected => [
    for (final coin in _shown)
      if (selection.contains(coinKey(coin))) coin,
  ];

  bool get _extendKey => defaultTargetPlatform == TargetPlatform.macOS
      ? HardwareKeyboard.instance.isMetaPressed
      : HardwareKeyboard.instance.isControlPressed;

  void _click(int index) {
    final key = coinKey(_shown[index]);
    setState(() {
      if (HardwareKeyboard.instance.isShiftPressed && _selectRangeTo(index)) {
        return;
      }
      if (_extendKey) {
        _toggleKey(key);
      } else {
        selection = {key};
      }
      _anchor = key;
    });
  }

  /// Picks every coin shown from the anchor to [index], and says whether there was an anchor
  /// to pick from.
  bool _selectRangeTo(int index) {
    final anchor = _anchor;
    final anchorIndex = _shown.indexWhere((coin) => coinKey(coin) == anchor);
    if (anchorIndex < 0) return false;
    final (from, to) = anchorIndex < index
        ? (anchorIndex, index)
        : (index, anchorIndex);
    selection = {
      for (final coin in _shown.sublist(from, to + 1)) coinKey(coin),
    };
    return true;
  }

  /// Shift and an arrow key pick from the anchor to the row the keyboard moved to, as a
  /// Shift-click does. Without an anchor, the row the keyboard left becomes one, or the row it
  /// moved to when it came from no row.
  void _keyboardMoved(int index, {int? from, required bool extend}) {
    if (!extend) return;
    setState(() {
      _anchor ??= coinKey(_shown[from ?? index]);
      _selectRangeTo(index);
    });
  }

  /// With no row holding the keyboard, Down and Home move onto the first row, and Up and End
  /// onto the last, as in a file manager.
  KeyEventResult _keyWithNoRow(FocusNode node, KeyEvent event) {
    final rows = _rows.currentState;
    if (!node.hasPrimaryFocus || event is KeyUpEvent || rows == null) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    // Shift picks the row it lands on, as the start of a range.
    final extend = HardwareKeyboard.instance.isShiftPressed;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.home) {
      rows.focusRow(0, extend: extend);
    } else if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.end) {
      rows.focusRow(_shown.length - 1, extend: extend);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  static Key _rowKey(Coin coin) => ValueKey('coin ${coinKey(coin)}');

  void _toggleKey(String key) {
    if (!selection.remove(key)) selection.add(key);
  }

  /// A checkbox or Space picks or drops one coin, and a later Shift-click
  /// extends from it.
  void _toggle(Coin coin) => setState(() {
    final key = coinKey(coin);
    _toggleKey(key);
    _anchor = key;
  });

  /// Picks every coin on show: all of them, or what a search found.
  void _selectAll() =>
      setState(() => selection = {for (final coin in _shown) coinKey(coin)});

  /// Opens the menu for [coin]. A coin among several picked opens it for all of them, as in a
  /// file manager. Any other coin opens it for that coin alone, and leaves the pick as it is.
  void _showMenu(Coin coin, Offset globalPosition, bool fromKeyboard) {
    final key = coinKey(coin);
    final targets = selection.contains(key)
        ? [
            for (final shown in _shown)
              if (selection.contains(coinKey(shown))) coinKey(shown),
          ]
        : [key];
    _menu.currentState?.open(
      targets,
      globalPosition,
      fromKeyboard: fromKeyboard,
    );
  }

  /// The coins a menu was opened for, as the list has them now. Coins spent since are left
  /// out, and with none left the menu acts on nothing.
  List<Coin>? _resolve(Object key) {
    final keys = (key as List<String>).toSet();
    final coins = [
      for (final coin in _shown)
        if (keys.contains(coinKey(coin))) coin,
    ];
    return coins.isEmpty ? null : coins;
  }

  /// Copies a coin's address. A change address, as in the Addresses tab,
  /// only after a warning: it is not one to be paid at.
  Future<void> _copyAddress(Coin coin) async {
    if (coin.isChange && !await confirmCopyChangeAddress(context)) return;
    widget.onCopyAddress(coin);
  }

  List<RowMenuItem<List<Coin>>> _menuItems() {
    bool one(List<Coin> coins) => coins.length == 1;
    String count(List<Coin> coins, String one, String verb) =>
        coins.length == 1 ? one : '$verb ${coins.length} coins';
    bool anyFrozen(List<Coin> coins) => coins.any((coin) => coin.frozen);
    return [
      RowMenuItem(
        icon: Icons.copy_rounded,
        label: (coins) => one(coins) && coins.single.isChange
            ? 'Copy change address…'
            : 'Copy address',
        enabled: one,
        onSelected: (coins) => _copyAddress(coins.single),
      ),
      RowMenuItem(
        icon: Icons.tag_rounded,
        label: (_) => 'Copy outpoint',
        enabled: one,
        onSelected: (coins) => widget.onCopyOutpoint(coins.single),
      ),
      RowMenuItem(
        icon: Icons.north_east,
        label: (coins) => count(coins, 'Spend this coin', 'Spend'),
        // Never offered for a frozen coin; the wallet refuses one anyway.
        enabled: (coins) => !anyFrozen(coins),
        onSelected: widget.onSpend,
      ),
      // As the band's button: with any frozen, unfreezing them is what lets a spend work.
      RowMenuItem(
        icon: Icons.lock_rounded,
        iconFor: (coins) =>
            anyFrozen(coins) ? Icons.lock_open_rounded : Icons.lock_rounded,
        label: (coins) => anyFrozen(coins)
            ? count(coins, 'Unfreeze', 'Unfreeze')
            : count(coins, 'Freeze', 'Freeze'),
        onSelected: (coins) {
          final frozen = !anyFrozen(coins);
          widget.onSetFrozen([
            for (final coin in coins)
              if (coin.frozen != frozen) coin,
          ], frozen);
        },
      ),
      RowMenuItem(
        icon: Icons.open_in_new_rounded,
        label: (_) => 'View transaction in block explorer',
        enabled: one,
        onSelected: (coins) => widget.onExplore(coins.single),
      ),
      RowMenuItem(
        icon: Icons.edit_rounded,
        label: (_) => 'Edit label…',
        enabled: one,
        onSelected: (coins) => widget.onEditLabel(coins.single),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final coins = widget.coins;
    final query = TableSearchScope.queryOf(context);
    final sorted = _layout.sorted(coins);
    final searching = query.trim().isNotEmpty;
    final amounts = searching && searchesAmounts(context);
    final shown = _shown = !searching
        ? sorted
        : [
            for (final coin in sorted)
              if (searchMatches(query, coinSearchTexts(coin, amounts: amounts)))
                coin,
          ];
    final chosen = _selected;

    return RowMenu<List<Coin>>(
      key: _menu,
      items: _menuItems(),
      resolve: _resolve,
      // ⌘A (Ctrl+A elsewhere) and the Edit menu's Select All both arrive as
      // this intent, from whatever in the table has the keyboard.
      child: Actions(
        actions: {
          SelectAllTextIntent: CallbackAction<SelectAllTextIntent>(
            onInvoke: (_) => _selectAll(),
          ),
        },
        child: Focus(
          focusNode: _tableFocus,
          onKeyEvent: _keyWithNoRow,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _CoinActions(
                selected: chosen,
                onSpend: () => widget.onSpend(chosen),
                onSetFrozen: (frozen) => widget.onSetFrozen([
                  for (final coin in chosen)
                    if (coin.frozen != frozen) coin,
                ], frozen),
                summary: CoinsSummary(
                  total: _sum(coins),
                  frozen: _sum(coins.where((coin) => coin.frozen)),
                  selectedCount: chosen.length,
                  selectedValue: _sum(chosen),
                ),
              ),
              Expanded(
                child: ScrollsWhenNarrow(
                  minWidth: _layout.minWidth(columnScale(context)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TableHeader(layout: _layout),
                      const Divider(height: 1),
                      Expanded(
                        child: shown.isEmpty
                            ? coins.isEmpty
                                  ? const Center(child: Text('No coins yet'))
                                  : NoMatches(query)
                            : TableRows(
                                resetKey: query,
                                key: _rows,
                                itemCount: shown.length,
                                menuInset: _checkWidth,
                                onMenuKey: (index, position) =>
                                    _showMenu(shown[index], position, true),
                                onCopy: (index) => _copyAddress(shown[index]),
                                onMoved: _keyboardMoved,
                                indexOfKey: (key) {
                                  final at = shown.indexWhere(
                                    (coin) => _rowKey(coin) == key,
                                  );
                                  return at < 0 ? null : at;
                                },
                                itemBuilder: (context, index) => _CoinRow(
                                  key: _rowKey(shown[index]),
                                  coin: shown[index],
                                  layout: _layout,
                                  tipHeight: widget.tipHeight,
                                  selected: selection.contains(
                                    coinKey(shown[index]),
                                  ),
                                  onClick: () => _click(index),
                                  onToggle: () => _toggle(shown[index]),
                                  onCopyAddress: () =>
                                      _copyAddress(shown[index]),
                                  onMenu: (position) =>
                                      _showMenu(shown[index], position, false),
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static int _sum(Iterable<Coin> coins) =>
      coins.fold(0, (sum, coin) => sum + coin.value);
}

/// The actions on the chosen coins beside the totals, over the freezing
/// note: one band that keeps its height as coins are picked, so the table
/// never moves under the pointer.
class _CoinActions extends StatelessWidget {
  final List<Coin> selected;
  final VoidCallback onSpend;
  final ValueChanged<bool> onSetFrozen;
  final Widget summary;

  const _CoinActions({
    required this.selected,
    required this.onSpend,
    required this.onSetFrozen,
    required this.summary,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final anyFrozen = selected.any((coin) => coin.frozen);
    final spend = FilledButton(
      onPressed: selected.isEmpty || anyFrozen ? null : onSpend,
      child: const Text('Spend selected'),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          // One line while it fits. With large text or a narrow window the
          // buttons wrap, and the totals go under them.
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  anyFrozen
                      ? Tooltip(
                          message: 'Unfreeze the frozen coins first',
                          child: spend,
                        )
                      : spend,
                  // Always there and always as wide as its longer label, so
                  // picking coins never reflows the band. With frozen coins
                  // chosen, unfreezing them is what lets Spend work.
                  OutlinedButton(
                    onPressed: selected.isEmpty
                        ? null
                        : () => onSetFrozen(!anyFrozen),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: [_freezeLabel, _unfreezeLabel]
                            .map((label) => _labelWidth(context, label))
                            .reduce(max),
                      ),
                      child: Text(
                        anyFrozen ? _unfreezeLabel : _freezeLabel,
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                ],
              ),
              summary,
            ],
          ),
          Text(
            frozenCoinsNote,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

const _freezeLabel = 'Freeze selected';
const _unfreezeLabel = 'Unfreeze selected';

/// How wide [label] is on a button at the current text size.
double _labelWidth(BuildContext context, String label) {
  final painter = TextPainter(
    text: TextSpan(text: label, style: Theme.of(context).textTheme.labelLarge),
    textScaler: MediaQuery.textScalerOf(context),
    textDirection: Directionality.of(context),
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}

/// The coins' total, how much of it is frozen, and what is chosen.
class CoinsSummary extends StatelessWidget {
  final int total;
  final int frozen;
  final int selectedCount;
  final int selectedValue;

  const CoinsSummary({
    super.key,
    required this.total,
    required this.frozen,
    required this.selectedCount,
    required this.selectedValue,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = theme.textTheme.labelMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    Widget figure(String name, int value) => Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        Text(name, style: label),
        SatoshiText(value: value, hideLeadingWhitespace: true),
      ],
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        figure('Total', total),
        figure('Frozen total', frozen),
        // Its line is kept while nothing is chosen, so choosing one never
        // moves the table.
        Visibility(
          visible: selectedCount > 0,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: figure('$selectedCount selected', selectedValue),
        ),
      ],
    );
  }
}

const _checkWidth = 40.0;

/// What a search finds a coin by: its label, its address, its outpoint and, with [amounts],
/// its amount.
List<String?> coinSearchTexts(Coin coin, {bool amounts = true}) => [
  coin.label,
  coin.address,
  '${coin.outpoint}',
  if (amounts) ...amountSearchTexts(coin.value),
];

/// The coins table's columns. The ids name saved layouts, so they never change.
final List<TableColumn<Coin>> coinColumns = [
  const TableColumn(
    id: 'check',
    title: '',
    width: _checkWidth,
    minWidth: _checkWidth,
    resizable: false,
    // The checkbox keeps its size, and the text columns widen with the text.
    scales: false,
    padded: false,
    alignment: Alignment.center,
  ),
  TableColumn(
    id: 'amount',
    title: 'Amount',
    // Room for an amount such as "12.34 567 890 ₿". A longer one scales down.
    width: 155,
    minWidth: 60,
    alignment: AlignmentDirectional.centerEnd,
    compare: (a, b) => a.value.compareTo(b.value),
  ),
  TableColumn(
    id: 'label',
    title: 'Label',
    minWidth: labelColumnMinWidth,
    flexible: true,
    compare: (a, b) => compareLabels(a.label, b.label),
  ),
  TableColumn(
    id: 'address',
    title: 'Address',
    // Each fits its longest label in full at the default text size.
    // desktop_window_test.dart checks this at the minimum window size.
    width: 180,
    minWidth: 60,
    compare: (a, b) => a.address.compareTo(b.address),
  ),
  TableColumn(
    id: 'origin',
    title: 'Origin',
    width: 115,
    minWidth: 60,
    // Receive before change, then by number.
    compare: (a, b) => a.isChange != b.isChange
        ? (a.isChange ? 1 : -1)
        : a.derivationIndex.compareTo(b.derivationIndex),
  ),
  TableColumn(
    id: 'confirmations',
    title: 'Confirmations',
    width: 135,
    minWidth: 60,
    // Fewest first: unconfirmed, then the most recent block.
    compare: (a, b) =>
        compareMissingLast(b.confirmationHeight, a.confirmationHeight),
  ),
  TableColumn(
    id: 'status',
    title: 'Status',
    width: 95,
    minWidth: 60,
    compare: (a, b) => (a.frozen ? 1 : 0) - (b.frozen ? 1 : 0),
  ),
];

/// The wallet lists its coins unconfirmed first, then newest first.
const coinsNaturalSort = ColumnSort(column: 'confirmations', ascending: true);

class _CoinRow extends StatefulWidget {
  final Coin coin;
  final TableLayoutController<Coin> layout;
  final int tipHeight;
  final bool selected;
  final VoidCallback onClick;
  final VoidCallback onToggle;
  final VoidCallback onCopyAddress;

  /// Opens the coin's menu at a global position.
  final ValueChanged<Offset> onMenu;

  const _CoinRow({
    super.key,
    required this.coin,
    required this.layout,
    required this.tipHeight,
    required this.selected,
    required this.onClick,
    required this.onToggle,
    required this.onCopyAddress,
    required this.onMenu,
  });

  @override
  State<_CoinRow> createState() => _CoinRowState();
}

class _CoinRowState extends State<_CoinRow> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Widget _cell(TableColumn<Coin> column, TextStyle text, TextStyle muted) {
    final coin = widget.coin;
    return switch (column.id) {
      // The row takes the keyboard; the box is for the mouse.
      'check' => ExcludeFocus(
        child: Checkbox(
          value: widget.selected,
          onChanged: (_) {
            // As a click on the row does, so Space acts here.
            _focus.requestFocus();
            widget.onToggle();
          },
        ),
      ),
      'amount' => FittedAmount(
        child: SatoshiText(value: coin.value, style: text),
      ),
      'label' => LabelCell(coin.label),
      'address' => CopyCell(
        tooltip: coin.isChange ? 'Copy change address…' : 'Copy address',
        onCopy: widget.onCopyAddress,
        child: Text(
          shortAddress(coin.address),
          style: monospaceTextStyle.copyWith(
            fontSize: Theme.of(context).textTheme.bodySmall?.fontSize,
            color: muted.color,
          ),
        ),
      ),
      'origin' => Text(
        '${coin.isChange ? 'Change' : 'Receive'} #${coin.derivationIndex}',
        style: muted,
      ),
      'confirmations' => Text(
        _confirmations(coin, widget.tipHeight),
        style: muted,
      ),
      'status' => coin.frozen ? const _FrozenChip() : const SizedBox.shrink(),
      _ => const SizedBox.shrink(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = theme.textTheme.bodyMedium!;
    final muted = text.copyWith(color: theme.colorScheme.onSurfaceVariant);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): widget.onToggle,
      },
      child: GestureDetector(
        onSecondaryTapUp: (details) => widget.onMenu(details.globalPosition),
        child: MergeSemantics(
          child: Material(
            color: widget.selected
                ? theme.colorScheme.secondaryContainer
                : Colors.transparent,
            child: InkWell(
              focusNode: _focus,
              onTap: () {
                // A click also gives the row the keyboard, so Space, ⌘A
                // and the menu key work on it next.
                _focus.requestFocus();
                widget.onClick();
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: tableRowHeight),
                child: DefaultTextStyle(
                  style: text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  child: TableCells(
                    layout: widget.layout,
                    cell: (column) => _cell(column, text, muted),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// As the transactions table counts them, so the two tables agree.
String _confirmations(Coin coin, int tipHeight) {
  final height = coin.confirmationHeight;
  if (height == null) return 'Unconfirmed';
  // Confirmed has at least one, even while the tip we hold lags its block.
  return confirmationsLabel(max(1, tipHeight - height + 1));
}

/// Says "frozen" with an icon and a word, never by colour alone.
class _FrozenChip extends StatelessWidget {
  const _FrozenChip();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onTertiaryContainer;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          Icon(Icons.lock_rounded, size: 12, color: color),
          Flexible(
            child: Text(
              'Frozen',
              style: theme.textTheme.labelSmall?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}
