import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/desktop/keyboard_menu_bar.dart';
import 'package:frostsnap/desktop/window_lock.dart';

class AppMenuItem {
  final String label;
  final Intent intent;

  const AppMenuItem(this.label, this.intent);
}

class AppMenu {
  final String label;
  final List<AppMenuItem> items;

  const AppMenu(this.label, this.items);
}

/// The app's own menus, shared by every platform. macOS adds its standard
/// application and window menus around these.
///
/// The amounts item names what it will do, so it reads Show Amounts while
/// amounts are hidden.
List<AppMenu> appMenus(
  TargetPlatform platform, {
  required bool balanceHidden,
}) => [
  AppMenu('File', [
    const AppMenuItem('New or Restore Wallet…', NewWalletIntent()),
    const AppMenuItem('Open PSBT…', OpenPsbtIntent()),
    const AppMenuItem('Export Labels…', ExportLabelsIntent()),
    const AppMenuItem('Import Labels…', ImportLabelsIntent()),
    // macOS keeps Settings in the application menu.
    if (platform != TargetPlatform.macOS)
      const AppMenuItem('Settings…', OpenSettingsIntent()),
    const AppMenuItem('Lock', LockIntent()),
  ]),
  AppMenu('View', [
    const AppMenuItem('Transactions', ShowTransactionsIntent()),
    const AppMenuItem('Coins', ShowCoinsIntent()),
    const AppMenuItem('Addresses', ShowAddressesIntent()),
    AppMenuItem(
      balanceHidden ? 'Show Amounts' : 'Hide Amounts',
      const ToggleHideBalanceIntent(),
    ),
  ]),
  const AppMenu('Wallet', [
    AppMenuItem('Send…', SendIntent()),
    AppMenuItem('Receive…', ReceiveIntent()),
  ]),
];

/// The menu bar: native on macOS, a Material row above the window content
/// elsewhere. Each item invokes the same intent its key does.
class AppMenuBar extends StatelessWidget {
  final TargetPlatform platform;
  final bool balanceHidden;

  /// Whether an intent can run now; a disabled item is greyed out.
  final bool Function(Intent intent) isEnabled;

  /// Set while the window is locked, when the macOS menus offer only
  /// Unlock.
  final VoidCallback? onUnlock;
  final Widget child;

  const AppMenuBar({
    super.key,
    required this.platform,
    required this.balanceHidden,
    required this.isEnabled,
    this.onUnlock,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // Invoked from this context so the lookup starts below the app's Actions,
    // wherever keyboard focus happens to be.
    VoidCallback? onSelected(Intent intent) =>
        isEnabled(intent) ? () => Actions.maybeInvoke(context, intent) : null;
    final menus = appMenus(platform, balanceHidden: balanceHidden);
    final unlock = onUnlock;

    // A locked window swaps the menus, never the bar: macOS allows one
    // PlatformMenuBar at a time, and a new one would start before the old
    // one ends. Elsewhere this bar sits under the lock's cover, which shows
    // a bar of its own.
    if (platform == TargetPlatform.macOS) {
      return PlatformMenuBar(
        menus: unlock != null
            ? lockedMacMenus(unlock)
            : _macMenus(
                menus,
                onSelected,
                () =>
                    WindowLock.maybeOf(context, listen: false)?.locked ?? false,
              ),
        child: child,
      );
    }
    return KeyboardMenuBar(
      menus: [
        for (final menu in menus)
          (
            label: menu.label,
            items: [
              for (final item in menu.items)
                MenuItemButton(
                  shortcut: shortcutFor(item.intent, platform),
                  onPressed: onSelected(item.intent),
                  child: Text(item.label),
                ),
            ],
          ),
      ],
      child: child,
    );
  }

  /// The standard Edit menu, which a native menu bar replaces. Each item
  /// asks whatever has focus — a text field — to do the edit, so it does
  /// the same as the key it shows.
  PlatformMenu _editMenu(bool Function() locked) {
    PlatformMenuItem edit(String label, SingleActivator key, Intent intent) =>
        PlatformMenuItem(
          label: label,
          shortcut: key,
          onSelected: () {
            // A click the OS delivers just after locking, before this menu
            // goes, mustn't copy from or edit the field under the cover.
            if (locked()) return;
            final focused = FocusManager.instance.primaryFocus?.context;
            if (focused != null) Actions.maybeInvoke(focused, intent);
          },
        );
    SingleActivator cmd(LogicalKeyboardKey key, {bool shift = false}) =>
        SingleActivator(key, meta: true, shift: shift);
    const cause = SelectionChangedCause.keyboard;

    return PlatformMenu(
      label: 'Edit',
      menus: [
        PlatformMenuItemGroup(
          members: [
            edit(
              'Undo',
              cmd(LogicalKeyboardKey.keyZ),
              const UndoTextIntent(cause),
            ),
            edit(
              'Redo',
              cmd(LogicalKeyboardKey.keyZ, shift: true),
              const RedoTextIntent(cause),
            ),
          ],
        ),
        PlatformMenuItemGroup(
          members: [
            edit(
              'Cut',
              cmd(LogicalKeyboardKey.keyX),
              const CopySelectionTextIntent.cut(cause),
            ),
            edit(
              'Copy',
              cmd(LogicalKeyboardKey.keyC),
              CopySelectionTextIntent.copy,
            ),
            edit(
              'Paste',
              cmd(LogicalKeyboardKey.keyV),
              const PasteTextIntent(cause),
            ),
            edit(
              'Select All',
              cmd(LogicalKeyboardKey.keyA),
              const SelectAllTextIntent(cause),
            ),
          ],
        ),
      ],
    );
  }

  List<PlatformMenuItem> _macMenus(
    List<AppMenu> menus,
    VoidCallback? Function(Intent) onSelected,
    bool Function() locked,
  ) {
    // The native menu acts on every repeat of a held key, which would flip a
    // toggle back and forth, so a key that ignores repeats stays with the
    // app's own shortcuts and the item shows no key.
    PlatformMenuItem item(String label, Intent intent) => PlatformMenuItem(
      label: label,
      shortcut: switch (shortcutFor(intent, platform)) {
        final key? when key.includeRepeats => key,
        _ => null,
      },
      onSelected: onSelected(intent),
    );
    bool provided(PlatformProvidedMenuItemType type) =>
        PlatformProvidedMenuItem.hasMenu(type);

    return [
      PlatformMenu(
        label: 'Frostsnap',
        menus: [
          PlatformMenuItemGroup(
            members: [
              if (provided(PlatformProvidedMenuItemType.about))
                const PlatformProvidedMenuItem(
                  type: PlatformProvidedMenuItemType.about,
                ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [item('Settings…', const OpenSettingsIntent())],
          ),
          PlatformMenuItemGroup(
            members: [
              for (final type in const [
                PlatformProvidedMenuItemType.servicesSubmenu,
                PlatformProvidedMenuItemType.hide,
                PlatformProvidedMenuItemType.hideOtherApplications,
                PlatformProvidedMenuItemType.showAllApplications,
              ])
                if (provided(type)) PlatformProvidedMenuItem(type: type),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              if (provided(PlatformProvidedMenuItemType.quit))
                const PlatformProvidedMenuItem(
                  type: PlatformProvidedMenuItemType.quit,
                ),
            ],
          ),
        ],
      ),
      // File first, then Edit, where macOS apps keep them.
      for (final (index, menu) in menus.indexed) ...[
        PlatformMenu(
          label: menu.label,
          menus: [
            for (final entry in menu.items) item(entry.label, entry.intent),
          ],
        ),
        if (index == 0) _editMenu(locked),
      ],
      PlatformMenu(
        label: 'Window',
        menus: [
          for (final type in const [
            PlatformProvidedMenuItemType.minimizeWindow,
            PlatformProvidedMenuItemType.zoomWindow,
            PlatformProvidedMenuItemType.toggleFullScreen,
          ])
            if (provided(type)) PlatformProvidedMenuItem(type: type),
        ],
      ),
    ];
  }
}

/// The macOS menus of a locked window: Unlock and nothing else of the app's,
/// so no menu shows what's underneath. The application menu keeps Hide and
/// Quit.
List<PlatformMenuItem> lockedMacMenus(VoidCallback onUnlock) {
  bool provided(PlatformProvidedMenuItemType type) =>
      PlatformProvidedMenuItem.hasMenu(type);
  return [
    PlatformMenu(
      label: 'Frostsnap',
      menus: [
        PlatformMenuItemGroup(
          members: [
            // No key on the item: the cover takes the key, and ignores the
            // repeats of the press that locked, which the menu can't.
            PlatformMenuItem(label: 'Unlock', onSelected: onUnlock),
          ],
        ),
        PlatformMenuItemGroup(
          members: [
            for (final type in const [
              PlatformProvidedMenuItemType.hide,
              PlatformProvidedMenuItemType.quit,
            ])
              if (provided(type)) PlatformProvidedMenuItem(type: type),
          ],
        ),
      ],
    ),
  ];
}

/// The one menu of a locked window on Windows and Linux.
KeyboardMenu lockedMenu(VoidCallback onUnlock) => (
  label: 'File',
  items: [
    MenuItemButton(
      shortcut: shortcutFor(const LockIntent(), defaultTargetPlatform),
      onPressed: onUnlock,
      child: const Text('Unlock'),
    ),
  ],
);
