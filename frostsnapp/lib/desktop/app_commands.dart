import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/desktop/app_menu.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/table_search.dart';

/// What each app command does right now. A `null` command is unavailable,
/// e.g. Send with no wallet selected.
class AppCommands {
  final VoidCallback? newWallet;
  final VoidCallback? openPsbt;
  final VoidCallback? send;
  final VoidCallback? receive;
  final VoidCallback? openSettings;
  final VoidCallback? showTransactions;
  final VoidCallback? showCoins;
  final VoidCallback? showAddresses;
  final VoidCallback? toggleHideBalance;
  final VoidCallback? exportLabels;
  final VoidCallback? importLabels;
  final VoidCallback? find;
  final VoidCallback? exportTransactionsCsv;
  final VoidCallback? exportCoinsCsv;
  final VoidCallback? exportAddressesCsv;

  /// Whether the balance is hidden now, which names the toggle in the menu.
  final bool balanceHidden;

  const AppCommands({
    this.newWallet,
    this.openPsbt,
    this.send,
    this.receive,
    this.openSettings,
    this.showTransactions,
    this.showCoins,
    this.showAddresses,
    this.toggleHideBalance,
    this.exportLabels,
    this.importLabels,
    this.find,
    this.exportTransactionsCsv,
    this.exportCoinsCsv,
    this.exportAddressesCsv,
    this.balanceHidden = false,
  });

  VoidCallback? operator [](Intent intent) => switch (intent) {
    NewWalletIntent() => newWallet,
    OpenPsbtIntent() => openPsbt,
    SendIntent() => send,
    ReceiveIntent() => receive,
    OpenSettingsIntent() => openSettings,
    ShowTransactionsIntent() => showTransactions,
    ShowCoinsIntent() => showCoins,
    ShowAddressesIntent() => showAddresses,
    ToggleHideBalanceIntent() => toggleHideBalance,
    ExportLabelsIntent() => exportLabels,
    ImportLabelsIntent() => importLabels,
    FindIntent() => find,
    ExportTransactionsCsvIntent() => exportTransactionsCsv,
    ExportCoinsCsvIntent() => exportCoinsCsv,
    ExportAddressesCsvIntent() => exportAddressesCsv,
    _ => null,
  };
}

/// Binds the app's keys and menu bar to [commands] in the desktop layout.
/// On phones it adds nothing.
class DesktopCommandScope extends StatefulWidget {
  final AppCommands commands;
  final Widget child;

  const DesktopCommandScope({
    super.key,
    required this.commands,
    required this.child,
  });

  /// Notifies its listeners each time an app command runs, so something
  /// left open on the page, such as a row's menu, can close.
  static Listenable? commandRunsOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_CommandRunsScope>()?.runs;

  @override
  State<DesktopCommandScope> createState() => _DesktopCommandScopeState();

  static BuildContext? _focusedContext() {
    final primary = FocusManager.instance.primaryFocus;
    final context = primary?.context;
    if (primary == null ||
        primary.parent == null ||
        context == null ||
        !context.mounted) {
      return null;
    }
    return context;
  }

  static bool _inEditableText() =>
      _focusedContext()?.findAncestorWidgetOfExactType<EditableText>() != null;

  static bool _inTableSearch() =>
      _focusedContext()?.findAncestorWidgetOfExactType<TableSearchField>() !=
      null;

  /// View and balance keys do not edit text, so they keep working inside the
  /// table search field while ordinary text fields still ignore app keys.
  static bool _runsInSearch(Intent intent) =>
      intent is ShowTransactionsIntent ||
      intent is ShowCoinsIntent ||
      intent is ShowAddressesIntent ||
      intent is ToggleHideBalanceIntent;
}

class _DesktopCommandScopeState extends State<DesktopCommandScope> {
  final _runs = _CommandRuns();
  bool _inEditable = false;
  bool _inSearch = false;
  bool _rebuildScheduled = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_onFocusChange);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          defaultTargetPlatform == TargetPlatform.macOS &&
          _syncFocusFlags()) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onFocusChange);
    _runs.dispose();
    super.dispose();
  }

  bool _syncFocusFlags() {
    final inEditable = DesktopCommandScope._inEditableText();
    final inSearch = DesktopCommandScope._inTableSearch();
    if (inEditable == _inEditable && inSearch == _inSearch) return false;
    _inEditable = inEditable;
    _inSearch = inSearch;
    return true;
  }

  /// Updates macOS native menu key equivalents when focus enters or leaves a
  /// text field or table search field.
  void _onFocusChange() {
    if (!mounted || defaultTargetPlatform != TargetPlatform.macOS) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      if (_rebuildScheduled) return;
      _rebuildScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _rebuildScheduled = false;
        if (mounted && _syncFocusFlags()) setState(() {});
      });
      return;
    }
    if (_syncFocusFlags()) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final commands = widget.commands;
    final child = widget.child;
    if (!isDesktopLayout()) return child;
    final platform = defaultTargetPlatform;
    final route = ModalRoute.of(context);
    bool canRun(Intent intent) => commands[intent] != null;
    // Greyed out over a dialog or sheet, where a command would do nothing.
    bool canRunNow(Intent intent) =>
        canRun(intent) && (route == null || route.isCurrent);
    // Find and menu-only commands work from text fields too, and view/balance
    // shortcuts keep working inside table search.
    bool canRunByFocus(
      Intent intent, {
      required bool inEditable,
      required bool inSearch,
    }) {
      if (intent is FindIntent ||
          menuOnlyIntents.any(
            (other) => other.runtimeType == intent.runtimeType,
          )) {
        return true;
      }
      if (!inEditable) return true;
      return DesktopCommandScope._runsInSearch(intent) && inSearch;
    }

    // Menu bar clicks are deliberate choices, not keystrokes inside a text
    // field, so they run whenever the command is enabled on this route.
    void invokeMenu(Intent intent) {
      if (!canRunNow(intent)) return;
      _runs.ran();
      commands[intent]!();
    }

    return Shortcuts(
      shortcuts: appShortcuts(platform),
      child: Actions(
        actions: {
          for (final intent in [
            for (final (intent, _) in appKeyBindings(platform)) intent,
            ...menuOnlyIntents,
          ])
            intent.runtimeType: _CommandAction(
              run: commands[intent],
              enabled: () =>
                  canRunNow(intent) &&
                  canRunByFocus(
                    intent,
                    inEditable: DesktopCommandScope._inEditableText(),
                    inSearch: DesktopCommandScope._inTableSearch(),
                  ),
              onRun: _runs.ran,
            ),
        },
        child: AppMenuBar(
          platform: platform,
          balanceHidden: commands.balanceHidden,
          isEnabled: canRunNow,
          isShortcutEnabled: (intent) => canRunByFocus(
            intent,
            inEditable: _inEditable,
            inSearch: _inSearch,
          ),
          onInvoke: invokeMenu,
          // Holds focus at start and catches unfocus from inside the page,
          // so the keys and F10 keep working after leaving table search or
          // clicking empty space, without becoming a tab stop of its own.
          child: _CommandRunsScope(
            runs: _runs,
            child: FocusScope(autofocus: true, child: child),
          ),
        ),
      ),
    );
  }
}

class _CommandRuns extends ChangeNotifier {
  void ran() => notifyListeners();
}

class _CommandRunsScope extends InheritedWidget {
  final _CommandRuns runs;

  const _CommandRunsScope({required this.runs, required super.child});

  @override
  bool updateShouldNotify(_CommandRunsScope oldWidget) =>
      runs != oldWidget.runs;
}

class _CommandAction extends Action<Intent> {
  final VoidCallback? run;
  final bool Function() enabled;
  final VoidCallback onRun;

  _CommandAction({
    required this.run,
    required this.enabled,
    required this.onRun,
  });

  @override
  bool isEnabled(Intent intent) => run != null && enabled();

  @override
  void invoke(Intent intent) {
    onRun();
    run!();
  }
}
