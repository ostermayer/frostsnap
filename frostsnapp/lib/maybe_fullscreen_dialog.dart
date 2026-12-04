import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'theme.dart';

enum WindowSizeClass {
  compact(maxWidth: 600),
  medium(maxWidth: 840),
  expanded(maxWidth: 1200);

  const WindowSizeClass({required this.maxWidth});

  static WindowSizeClass fromWidth(double width) {
    if (width < 600) {
      return WindowSizeClass.compact;
    }
    if (width < 840) {
      return WindowSizeClass.medium;
    }
    return WindowSizeClass.expanded;
  }

  /// Max width (exclusive).
  final double maxWidth;
}

class WindowSizeContext extends InheritedWidget {
  final WindowSizeClass windowSizeClass;

  const WindowSizeContext({
    super.key,
    required this.windowSizeClass,
    required super.child,
  });

  static WindowSizeClass of(BuildContext context) {
    Size size(BuildContext context) {
      final view = View.of(context);
      return view.physicalSize / view.devicePixelRatio;
    }

    return context
            .dependOnInheritedWidgetOfExactType<WindowSizeContext>()
            ?.windowSizeClass ??
        WindowSizeClass.fromWidth(size(context).width);
  }

  @override
  bool updateShouldNotify(covariant InheritedWidget oldWidget) {
    return false;
  }
}

class MaybeFullscreenDialog extends StatefulWidget {
  final Widget? child;
  final Color? backgroundColor;

  /// The page paints black edge to edge, like a camera viewfinder or a
  /// device prompt. Full screen, the strip under the gesture bar is black
  /// too, under light system icons.
  final bool blackSurface;

  const MaybeFullscreenDialog({
    super.key,
    this.child,
    this.backgroundColor,
    this.blackSurface = false,
  });

  static Future<T?> show<T>({
    required BuildContext context,
    bool barrierDismissible = false,
    Duration? animationDuration,
    bool animationIsFade = false,
    Color? backgroundColor,
    bool blackSurface = false,
    Widget? child,
  }) {
    return showGeneralDialog(
      context: context,
      barrierDismissible: barrierDismissible,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      pageBuilder: (context, animation, secondaryAnimation) =>
          MaybeFullscreenDialog(
            backgroundColor:
                backgroundColor ?? Theme.of(context).colorScheme.surface,
            blackSurface: blackSurface,
            child: child,
          ),
      transitionDuration: Durations.medium2,
      transitionBuilder: (context, animation, secondaryAnimation, child) {
        if (animationIsFade)
          return FadeTransition(opacity: animation, child: child);

        final curvedAnimation = CurvedAnimation(
          parent: animation,
          curve: Curves.easeInOutCubicEmphasized,
        );

        return SlideTransition(
          position: Tween<Offset>(
            begin: const Offset(1, 0),
            end: Offset.zero,
          ).animate(curvedAnimation),
          child: FadeTransition(opacity: animation, child: child),
        );
      },
    );
  }

  @override
  State<MaybeFullscreenDialog> createState() => _MaybeFullscreenDialogState();
}

class _MaybeFullscreenDialogState extends State<MaybeFullscreenDialog>
    with WidgetsBindingObserver {
  late final ValueNotifier<WindowSizeClass> _sizeClass;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sizeClass = ValueNotifier(
      WindowSizeClass.fromWidth(getWindowSize().width),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sizeClass.dispose();
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    _sizeClass.value = WindowSizeClass.fromWidth(getWindowSize().width);
  }

  Size getWindowSize() {
    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    return view.physicalSize / view.devicePixelRatio;
  }

  final boxKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: _sizeClass,
      child: ConstrainedBox(
        key: boxKey,
        constraints: const BoxConstraints(maxWidth: 560),
        child: widget.child,
      ),
      builder: (context, sizeClass, child) => WindowSizeContext(
        windowSizeClass: _sizeClass.value,
        child: BackdropFilter(
          filter: sizeClass == WindowSizeClass.compact
              ? ImageFilter.blur()
              : blurFilter,
          child: switch (_sizeClass.value) {
            // Compact = fullscreen on mobile, where the Android gesture/nav bar
            // overlaps the bottom edge. This is the single owner of the bottom
            // inset for every fullscreen dialog; leaves must not re-add it
            // (SafeArea is idempotent, so a stray nested one is a harmless
            // no-op). Top stays edge-to-edge so top bars reach the status bar.
            WindowSizeClass.compact => _fullscreen(child!),
            WindowSizeClass.medium || WindowSizeClass.expanded => Dialog(
              insetPadding: EdgeInsets.zero,
              clipBehavior: Clip.hardEdge,
              backgroundColor: widget.backgroundColor,
              child: child,
            ),
          },
        ),
      ),
    );
  }

  Widget _fullscreen(Widget page) {
    final dialog = Dialog.fullscreen(
      backgroundColor: widget.blackSurface
          ? Colors.black
          : widget.backgroundColor,
      child: SafeArea(top: false, child: page),
    );
    if (!widget.blackSurface) return dialog;
    // The page's own style stops above the gesture bar, and Flutter reads
    // the navigation bar's style from the strip under the bar.
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: blackSurfaceOverlayStyle,
      child: dialog,
    );
  }
}
