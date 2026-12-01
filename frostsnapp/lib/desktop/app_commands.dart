import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/desktop/app_menu.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';

/// What each app command does right now. A `null` command is unavailable,
/// e.g. Send with no wallet selected.
class AppCommands {
  final VoidCallback? newWallet;
  final VoidCallback? openPsbt;
  final VoidCallback? send;
  final VoidCallback? receive;
  final VoidCallback? openSettings;
  final VoidCallback? showTransactions;
  final VoidCallback? toggleHideBalance;

  const AppCommands({
    this.newWallet,
    this.openPsbt,
    this.send,
    this.receive,
    this.openSettings,
    this.showTransactions,
    this.toggleHideBalance,
  });

  VoidCallback? operator [](Intent intent) => switch (intent) {
    NewWalletIntent() => newWallet,
    OpenPsbtIntent() => openPsbt,
    SendIntent() => send,
    ReceiveIntent() => receive,
    OpenSettingsIntent() => openSettings,
    ShowTransactionsIntent() => showTransactions,
    ToggleHideBalanceIntent() => toggleHideBalance,
    _ => null,
  };
}

/// Binds the app's keys and menu bar to [commands] in the desktop layout.
///
/// On phones it adds nothing. On a narrow desktop window it binds no keys
/// but keeps the tree the same shape, so resizing never rebuilds [child]
/// and macOS keeps a menu bar.
class DesktopCommandScope extends StatelessWidget {
  final AppCommands commands;
  final Widget child;

  const DesktopCommandScope({
    super.key,
    required this.commands,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final platform = defaultTargetPlatform;
    if (!isDesktopPlatform(platform)) return child;

    final active = isDesktopLayout(context);
    final route = ModalRoute.of(context);
    bool canRun(Intent intent) => active && commands[intent] != null;

    return Shortcuts(
      shortcuts: active ? appShortcuts(platform) : const {},
      child: Actions(
        actions: {
          for (final (intent, _) in appKeyBindings(platform))
            intent.runtimeType: _CommandAction(
              run: commands[intent],
              enabled: () => canRun(intent) && _isIdle(route),
            ),
        },
        // Holds focus at start so the keys work before anything is clicked,
        // without becoming a tab stop of its own.
        child: Focus(
          autofocus: true,
          skipTraversal: true,
          child: AppMenuBar(
            platform: platform,
            showAppMenus: active,
            isEnabled: canRun,
            child: child,
          ),
        ),
      ),
    );
  }

  /// Commands open sheets and pages, so they only run from the screen the
  /// user is looking at: never over a dialog or sheet, which would stack a
  /// second one, and never while typing, where the keys mean something else.
  static bool _isIdle(ModalRoute<Object?>? route) {
    if (route != null && !route.isCurrent) return false;
    final focused = FocusManager.instance.primaryFocus?.context;
    return focused == null ||
        focused.findAncestorWidgetOfExactType<EditableText>() == null;
  }
}

class _CommandAction extends Action<Intent> {
  final VoidCallback? run;
  final bool Function() enabled;

  _CommandAction({required this.run, required this.enabled});

  @override
  bool isEnabled(Intent intent) => run != null && enabled();

  @override
  void invoke(Intent intent) => run!();
}
