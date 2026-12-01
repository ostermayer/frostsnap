import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/src/rust/api/coins.dart';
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
  final ValueChanged<Coin> onExplore;

  const CoinsTable({
    super.key,
    required this.coins,
    required this.tipHeight,
    required this.onSpend,
    required this.onSetFrozen,
    required this.onCopyAddress,
    required this.onCopyOutpoint,
    required this.onExplore,
  });

  @override
  State<CoinsTable> createState() => CoinsTableState();
}

class CoinsTableState extends State<CoinsTable> {
  /// [coinKey]s of the chosen coins.
  Set<String> selection = {};

  /// Where a Shift-click extends from.
  String? _anchor;

  final _menu = MenuController();
  String? _menuCoin;

  @override
  void didUpdateWidget(CoinsTable oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A coin spent, or gone in a reorg, leaves the selection with the list.
    // One frozen elsewhere stays, and turns Spend selected off.
    final present = {for (final coin in widget.coins) coinKey(coin)};
    selection = selection.intersection(present);
    if (!present.contains(_anchor)) _anchor = null;
  }

  List<Coin> get _selected => [
    for (final coin in widget.coins)
      if (selection.contains(coinKey(coin))) coin,
  ];

  Coin? _coin(String? key) =>
      widget.coins.where((coin) => coinKey(coin) == key).firstOrNull;

  bool get _extendKey => defaultTargetPlatform == TargetPlatform.macOS
      ? HardwareKeyboard.instance.isMetaPressed
      : HardwareKeyboard.instance.isControlPressed;

  void _click(int index) {
    final key = coinKey(widget.coins[index]);
    setState(() {
      final anchor = _anchor;
      final anchorIndex = widget.coins.indexWhere(
        (coin) => coinKey(coin) == anchor,
      );
      if (HardwareKeyboard.instance.isShiftPressed && anchorIndex >= 0) {
        final (from, to) = anchorIndex < index
            ? (anchorIndex, index)
            : (index, anchorIndex);
        selection = {
          for (final coin in widget.coins.sublist(from, to + 1)) coinKey(coin),
        };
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

  void _toggleKey(String key) {
    if (!selection.remove(key)) selection.add(key);
  }

  void _toggle(Coin coin) => setState(() => _toggleKey(coinKey(coin)));

  void _selectAll() => setState(
    () => selection = {for (final coin in widget.coins) coinKey(coin)},
  );

  void _showMenu(Coin coin, Offset globalPosition) {
    final box = context.findRenderObject()! as RenderBox;
    setState(() => _menuCoin = coinKey(coin));
    _menu.open(position: box.globalToLocal(globalPosition));
  }

  /// Applies a menu choice to the coin as the list has it now.
  void _onMenuCoin(void Function(Coin coin) action) {
    final coin = _coin(_menuCoin);
    if (coin != null) action(coin);
  }

  @override
  Widget build(BuildContext context) {
    final coins = widget.coins;
    final chosen = _selected;
    final menuCoin = _coin(_menuCoin);
    final apple = defaultTargetPlatform == TargetPlatform.macOS;

    return MenuAnchor(
      controller: _menu,
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.copy_rounded),
          onPressed: () => _onMenuCoin(widget.onCopyAddress),
          child: const Text('Copy address'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.tag_rounded),
          onPressed: () => _onMenuCoin(widget.onCopyOutpoint),
          child: const Text('Copy outpoint'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.north_east),
          // Never offered for a frozen coin; the wallet refuses one anyway.
          onPressed: menuCoin == null || menuCoin.frozen
              ? null
              : () => _onMenuCoin((coin) => widget.onSpend([coin])),
          child: const Text('Spend this coin'),
        ),
        MenuItemButton(
          leadingIcon: Icon(
            menuCoin?.frozen == true
                ? Icons.lock_open_rounded
                : Icons.lock_rounded,
          ),
          onPressed: () =>
              _onMenuCoin((coin) => widget.onSetFrozen([coin], !coin.frozen)),
          child: Text(menuCoin?.frozen == true ? 'Unfreeze' : 'Freeze'),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.open_in_new_rounded),
          onPressed: () => _onMenuCoin(widget.onExplore),
          child: const Text('View transaction in block explorer'),
        ),
      ],
      child: CallbackShortcuts(
        bindings: {
          SingleActivator(
            LogicalKeyboardKey.keyA,
            meta: apple,
            control: !apple,
          ): _selectAll,
        },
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
            const _CoinHeaderRow(),
            const Divider(height: 1),
            Expanded(
              child: coins.isEmpty
                  ? const Center(child: Text('No coins yet'))
                  : ListView.builder(
                      itemCount: coins.length,
                      itemBuilder: (context, index) => _CoinRow(
                        key: ValueKey('coin ${coinKey(coins[index])}'),
                        coin: coins[index],
                        tipHeight: widget.tipHeight,
                        selected: selection.contains(coinKey(coins[index])),
                        onClick: () => _click(index),
                        onToggle: () => _toggle(coins[index]),
                        onMenu: (position) => _showMenu(coins[index], position),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  static int _sum(Iterable<Coin> coins) =>
      coins.fold(0, (sum, coin) => sum + coin.value);
}

/// The actions on the chosen coins beside the totals, over the freezing
/// note: one band, so the table keeps its height.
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
    final anyUnfrozen = selected.any((coin) => !coin.frozen);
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
          Row(
            spacing: 8,
            children: [
              anyFrozen
                  ? Tooltip(message: 'Unfreeze it first', child: spend)
                  : spend,
              if (anyUnfrozen)
                OutlinedButton(
                  onPressed: () => onSetFrozen(true),
                  child: const Text('Freeze selected'),
                ),
              if (anyFrozen)
                OutlinedButton(
                  onPressed: () => onSetFrozen(false),
                  child: const Text('Unfreeze selected'),
                ),
              const Spacer(),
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
        if (selectedCount > 0) figure('$selectedCount selected', selectedValue),
      ],
    );
  }
}

const _rowHeight = 40.0;
const _cellPadding = EdgeInsets.symmetric(horizontal: 12);
// Each fits its longest label in full at the minimum window; the window
// tests check.
const _checkWidth = 40.0;
const _addressWidth = 180.0;
const _originWidth = 115.0;
const _confirmationsWidth = 135.0;
const _statusWidth = 95.0;

class _CoinColumns extends StatelessWidget {
  final Widget check, amount, address, origin, confirmations, status;

  const _CoinColumns({
    required this.check,
    required this.amount,
    required this.address,
    required this.origin,
    required this.confirmations,
    required this.status,
  });

  @override
  Widget build(BuildContext context) {
    Widget cell(Widget child, {AlignmentGeometry? align}) => Padding(
      padding: _cellPadding,
      child: Align(
        alignment: align ?? AlignmentDirectional.centerStart,
        child: child,
      ),
    );
    return Row(
      children: [
        SizedBox(
          width: _checkWidth,
          child: Center(child: check),
        ),
        Expanded(child: cell(amount, align: AlignmentDirectional.centerEnd)),
        SizedBox(width: _addressWidth, child: cell(address)),
        SizedBox(width: _originWidth, child: cell(origin)),
        SizedBox(width: _confirmationsWidth, child: cell(confirmations)),
        SizedBox(width: _statusWidth, child: cell(status)),
      ],
    );
  }
}

class _CoinHeaderRow extends StatelessWidget {
  const _CoinHeaderRow();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DefaultTextStyle(
      style: theme.textTheme.labelMedium!.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
      child: const SizedBox(
        height: 32,
        child: _CoinColumns(
          check: SizedBox.shrink(),
          amount: Text('Amount'),
          address: Text('Address'),
          origin: Text('Origin'),
          confirmations: Text('Confirmations'),
          status: Text('Status'),
        ),
      ),
    );
  }
}

class _CoinRow extends StatefulWidget {
  final Coin coin;
  final int tipHeight;
  final bool selected;
  final VoidCallback onClick;
  final VoidCallback onToggle;
  final ValueChanged<Offset> onMenu;

  const _CoinRow({
    super.key,
    required this.coin,
    required this.tipHeight,
    required this.selected,
    required this.onClick,
    required this.onToggle,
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

  void _menuFromKeyboard() {
    final box = context.findRenderObject()! as RenderBox;
    widget.onMenu(box.localToGlobal(Offset(_checkWidth, box.size.height)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final coin = widget.coin;
    final text = theme.textTheme.bodyMedium!;
    final muted = text.copyWith(color: theme.colorScheme.onSurfaceVariant);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): widget.onToggle,
        const SingleActivator(LogicalKeyboardKey.f10, shift: true):
            _menuFromKeyboard,
        const SingleActivator(LogicalKeyboardKey.contextMenu):
            _menuFromKeyboard,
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
              child: SizedBox(
                height: _rowHeight,
                child: DefaultTextStyle(
                  style: text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  child: _CoinColumns(
                    // The row takes the keyboard; the box is for the mouse.
                    check: ExcludeFocus(
                      child: Checkbox(
                        value: widget.selected,
                        onChanged: (_) => widget.onToggle(),
                      ),
                    ),
                    amount: SatoshiText(value: coin.value, style: text),
                    address: Text(
                      shortAddress(coin.address),
                      style: monospaceTextStyle.copyWith(
                        fontSize: theme.textTheme.bodySmall?.fontSize,
                        color: muted.color,
                      ),
                    ),
                    origin: Text(
                      '${coin.isChange ? 'Change' : 'Receive'} '
                      '#${coin.derivationIndex}',
                      style: muted,
                    ),
                    confirmations: Text(
                      _confirmations(coin, widget.tipHeight),
                      style: muted,
                    ),
                    status: coin.frozen
                        ? const _FrozenChip()
                        : const SizedBox.shrink(),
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
