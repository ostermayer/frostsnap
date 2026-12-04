import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/app_commands.dart';

/// Closes a table row's menu once the user has moved on: when an app
/// command runs, or a page, sheet or dialog opens over the table. Left open,
/// the menu would wait under the new route and still show after it closes.
mixin ClosesRowMenu<T extends StatefulWidget> on State<T> {
  MenuController get rowMenu;

  Listenable? _commandRuns;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A route opening on top makes this one no longer current. The menu
    // closes after the frame, since closing it rebuilds the overlay.
    if (ModalRoute.of(context)?.isCurrent == false) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _closeRowMenu();
      });
    }
    final runs = DesktopCommandScope.commandRunsOf(context);
    if (runs != _commandRuns) {
      _commandRuns?.removeListener(_closeRowMenu);
      _commandRuns = runs?..addListener(_closeRowMenu);
    }
  }

  @override
  void dispose() {
    _commandRuns?.removeListener(_closeRowMenu);
    super.dispose();
  }

  void _closeRowMenu() {
    if (rowMenu.isOpen) rowMenu.close();
  }
}

/// One choice in a table row's menu, acting on the menu's target: a row, or for the coins
/// table, the coins picked.
class RowMenuItem<T> {
  final IconData icon;

  /// The icon for a target, when it depends on the target, as Freeze and Unfreeze do.
  final IconData Function(T target)? iconFor;
  final String Function(T target) label;
  final void Function(T target) onSelected;

  /// Whether the choice can act on the target now. One that can't stays in the menu, greyed
  /// out, so the menu keeps its shape from row to row.
  final bool Function(T target)? enabled;

  /// Whether the choice belongs in the target's menu at all.
  final bool Function(T target)? shown;

  const RowMenuItem({
    required this.icon,
    this.iconFor,
    required this.label,
    required this.onSelected,
    this.enabled,
    this.shown,
  });
}

/// A table's row menu. Right-click opens it at the pointer, and Shift+F10 or the Menu key
/// under the focused row, where it takes the keyboard. The table names the target with a
/// key, and [resolve] finds that target again as the table has it now: a wallet update while
/// the menu is open rebuilds the rows, so a choice acts on the current target, and on nothing
/// once the target has left the table.
class RowMenu<T> extends StatefulWidget {
  final List<RowMenuItem<T>> items;
  final T? Function(Object key) resolve;
  final Widget child;

  const RowMenu({
    super.key,
    required this.items,
    required this.resolve,
    required this.child,
  });

  @override
  State<RowMenu<T>> createState() => RowMenuState<T>();
}

class RowMenuState<T> extends State<RowMenu<T>> with ClosesRowMenu {
  final _menu = MenuController();
  final _firstItem = FocusNode(debugLabel: 'first row menu item');

  @override
  MenuController get rowMenu => _menu;

  Object? _key;

  /// The target as it was when the menu opened, which names the choices after the target
  /// has gone.
  T? _opened;

  @override
  void dispose() {
    _firstItem.dispose();
    super.dispose();
  }

  /// Opens the menu for the target [key] names, at [globalPosition].
  void open(Object key, Offset globalPosition, {required bool fromKeyboard}) {
    final target = widget.resolve(key);
    if (target == null) return;
    final box = context.findRenderObject()! as RenderBox;
    // Rebuilt so the menu offers what applies to this target.
    setState(() {
      _key = key;
      _opened = target;
    });
    _menu.open(position: box.globalToLocal(globalPosition));
    // A menu opened from the keyboard takes the focus, so the arrow keys and
    // Enter act on it rather than on the rows under it. Closing it hands the
    // focus back to the row.
    if (fromKeyboard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _menu.isOpen) _firstItem.requestFocus();
      });
    }
  }

  T? _current() {
    final key = _key;
    return key == null ? null : widget.resolve(key);
  }

  static bool _canAct<T>(RowMenuItem<T> item, T? target) =>
      target != null && (item.enabled?.call(target) ?? true);

  List<Widget> _items() {
    final current = _menu.isOpen ? _current() : null;
    final named = current ?? _opened;
    if (named == null) return const [];
    final items = [
      for (final item in widget.items)
        if (item.shown?.call(named) ?? true) item,
    ];
    // The keyboard lands on the first choice it can take: a greyed-out one can't hold focus.
    final first = items.indexWhere((item) => _canAct(item, current));
    return [
      for (final (index, item) in items.indexed)
        MenuItemButton(
          focusNode: index == first ? _firstItem : null,
          leadingIcon: Icon(item.iconFor?.call(named) ?? item.icon),
          onPressed: !_canAct(item, current)
              ? null
              : () {
                  // Read again: the menu can outlive a wallet update, which can also take
                  // the choice away.
                  final target = _current();
                  if (_canAct(item, target)) item.onSelected(target as T);
                },
          child: Text(item.label(named)),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) => MenuAnchor(
    controller: _menu,
    menuChildren: _items(),
    child: widget.child,
  );
}
