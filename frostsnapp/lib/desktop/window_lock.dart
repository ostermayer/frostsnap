import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/desktop/app_menu.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/desktop/keyboard_menu_bar.dart';

/// Whether the desktop window is locked: covered, so no wallet data shows,
/// until the user unlocks the window.
///
/// This is a privacy screen. It hides the window from someone looking at
/// it. It encrypts nothing, and quitting and reopening the app opens the
/// window unlocked.
class WindowLock extends ChangeNotifier {
  bool _locked = false;

  bool get locked => _locked;

  void lock() => _set(true);

  void unlock() => _set(false);

  void _set(bool locked) {
    if (_locked == locked) return;
    _locked = locked;
    notifyListeners();
  }

  /// The lock for the window [context] is in, or `null` outside the desktop
  /// layout. Rebuilds [context] when the window locks or unlocks, unless
  /// [listen] is false.
  static WindowLock? maybeOf(BuildContext context, {bool listen = true}) =>
      (listen
              ? context.dependOnInheritedWidgetOfExactType<_WindowLockScope>()
              : context.getInheritedWidgetOfExactType<_WindowLockScope>())
          ?.notifier;
}

class _WindowLockScope extends InheritedNotifier<WindowLock> {
  const _WindowLockScope({required super.notifier, required super.child});
}

/// Holds the window's [WindowLock] and covers [child], which is the whole
/// app with every page and dialog in it, while the window is locked.
///
/// The app stays built underneath, so whatever the user had open is still
/// there after unlocking. While locked it isn't painted, takes no clicks,
/// keys or focus, and is left out of what screen readers see. The lock key
/// works from anywhere in the app, dialogs and text fields included.
class WindowLockScope extends StatefulWidget {
  final Widget child;

  const WindowLockScope({super.key, required this.child});

  @override
  State<WindowLockScope> createState() => _WindowLockScopeState();
}

class _WindowLockScopeState extends State<WindowLockScope> {
  final _lock = WindowLock();

  /// Holds the app's focus. A page the app opens while locked asks this
  /// scope for focus, so focusing the scope on unlock lands on that page.
  final _appScope = FocusScopeNode(debugLabel: 'app');

  /// Where the keyboard was before locking, to give it back on unlock. The
  /// app's keys only work while focus is inside the app.
  FocusNode? _focusBeforeLock;

  @override
  void initState() {
    super.initState();
    _lock.addListener(_lockChanged);
  }

  @override
  void dispose() {
    _lock.removeListener(_lockChanged);
    _lock.dispose();
    _appScope.dispose();
    super.dispose();
  }

  void _lockChanged() {
    if (_lock.locked) {
      _focusBeforeLock = FocusManager.instance.primaryFocus;
      return;
    }
    final before = _focusBeforeLock;
    _focusBeforeLock = null;
    // After the frame that lets the app take focus again.
    WidgetsBinding.instance.addPostFrameCallback((_) => _restoreFocus(before));
  }

  void _restoreFocus(FocusNode? before) {
    // Locked again before this frame came.
    if (_lock.locked || !mounted) return;
    if (_canTakeFocus(before)) {
      before!.requestFocus();
    } else {
      // Gone, or under a page the app opened while locked. The app's scope
      // remembers what last had focus in front.
      _appScope.requestFocus();
    }
  }

  /// Whether [node] is still there, can take focus, and is on the page in
  /// front, rather than under a page opened while locked.
  static bool _canTakeFocus(FocusNode? node) {
    final context = node?.context;
    if (node == null || context == null || !node.canRequestFocus) return false;
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktopLayout()) return widget.child;
    final lockKey = shortcutFor(const LockIntent(), defaultTargetPlatform)!;
    return _WindowLockScope(
      notifier: _lock,
      child: ListenableBuilder(
        listenable: _lock,
        // The app keeps one element across locking, so none of its state
        // is lost.
        child: CallbackShortcuts(
          // Here, above every page, the key reaches the lock from a dialog
          // too, where the app's own command keys don't reach.
          bindings: {lockKey: _lock.lock},
          child: FocusScope(node: _appScope, child: widget.child),
        ),
        builder: (context, app) => Stack(
          fit: StackFit.expand,
          children: [
            Offstage(
              offstage: _lock.locked,
              child: TickerMode(
                enabled: !_lock.locked,
                child: ExcludeFocus(excluding: _lock.locked, child: app!),
              ),
            ),
            if (_lock.locked) LockCover(onUnlock: _lock.unlock),
          ],
        ),
      ),
    );
  }
}

/// What a locked window shows: a plain cover with one way out.
class LockCover extends StatelessWidget {
  final VoidCallback onUnlock;

  const LockCover({super.key, required this.onUnlock});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final platform = defaultTargetPlatform;
    final key = shortcutFor(const LockIntent(), platform)!;
    Widget cover = Center(
      // Scrolls in a window too short for it, rather than cut off Unlock.
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lock_rounded,
              size: 48,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text('Frostsnap is locked', style: theme.textTheme.headlineSmall),
            const SizedBox(height: 8),
            Text(
              'Your wallets stay hidden until you unlock the window.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              autofocus: true,
              icon: const Icon(Icons.lock_open_rounded),
              label: const Text('Unlock'),
              onPressed: onUnlock,
            ),
            const SizedBox(height: 8),
            Text(
              'You can also press ${shortcutLabel(key, platform)}.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
    // The macOS menu bar belongs to the app underneath, which shows only
    // Unlock while locked. Elsewhere the menu bar is part of the window, so
    // the cover brings its own.
    if (platform != TargetPlatform.macOS) {
      cover = KeyboardMenuBar(menus: [lockedMenu(onUnlock)], child: cover);
    }
    // Its own overlay, for the menus, since the app's sits under the cover.
    // The key ignores repeats, like the key that locked, so holding it
    // never flips the lock back.
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: 'Frostsnap is locked',
      child: Material(
        color: theme.colorScheme.surface,
        child: Overlay.wrap(
          child: CallbackShortcuts(
            bindings: {key: onUnlock},
            child: FocusScope(autofocus: true, child: cover),
          ),
        ),
      ),
    );
  }
}
