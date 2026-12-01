import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/app_intents.dart';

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
List<AppMenu> appMenus(TargetPlatform platform) => [
  AppMenu('File', [
    const AppMenuItem('New or Restore Wallet…', NewWalletIntent()),
    const AppMenuItem('Open PSBT…', OpenPsbtIntent()),
    // macOS keeps Settings in the application menu.
    if (platform != TargetPlatform.macOS)
      const AppMenuItem('Settings…', OpenSettingsIntent()),
  ]),
  const AppMenu('View', [
    AppMenuItem('Transactions', ShowTransactionsIntent()),
    AppMenuItem('Hide Balance', ToggleHideBalanceIntent()),
  ]),
  const AppMenu('Wallet', [
    AppMenuItem('Send…', SendIntent()),
    AppMenuItem('Receive…', ReceiveIntent()),
  ]),
];

/// The menu bar: native on macOS, a Material row above the window content
/// elsewhere. Each item invokes the same intent its key does.
///
/// With [showAppMenus] off (a narrow window) macOS keeps only its standard
/// menus, so the app can still be hidden and quit; other platforms show none.
class AppMenuBar extends StatelessWidget {
  final TargetPlatform platform;
  final bool showAppMenus;

  /// Whether an intent can run now; a disabled item is greyed out.
  final bool Function(Intent intent) isEnabled;
  final Widget child;

  const AppMenuBar({
    super.key,
    required this.platform,
    required this.showAppMenus,
    required this.isEnabled,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // Invoked from this context so the lookup starts below the app's Actions,
    // wherever keyboard focus happens to be.
    VoidCallback? onSelected(Intent intent) =>
        isEnabled(intent) ? () => Actions.maybeInvoke(context, intent) : null;
    final menus = showAppMenus ? appMenus(platform) : const <AppMenu>[];

    if (platform == TargetPlatform.macOS) {
      return PlatformMenuBar(menus: _macMenus(menus, onSelected), child: child);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (menus.isNotEmpty)
          MenuBar(
            children: [
              for (final menu in menus)
                SubmenuButton(
                  menuChildren: [
                    for (final item in menu.items)
                      MenuItemButton(
                        shortcut: shortcutFor(item.intent, platform),
                        onPressed: onSelected(item.intent),
                        child: Text(item.label),
                      ),
                  ],
                  child: Text(menu.label),
                ),
            ],
          ),
        Expanded(child: child),
      ],
    );
  }

  List<PlatformMenuItem> _macMenus(
    List<AppMenu> menus,
    VoidCallback? Function(Intent) onSelected,
  ) {
    PlatformMenuItem item(String label, Intent intent) => PlatformMenuItem(
      label: label,
      shortcut: shortcutFor(intent, platform),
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
          if (showAppMenus)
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
      for (final menu in menus)
        PlatformMenu(
          label: menu.label,
          menus: [
            for (final entry in menu.items) item(entry.label, entry.intent),
          ],
        ),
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
