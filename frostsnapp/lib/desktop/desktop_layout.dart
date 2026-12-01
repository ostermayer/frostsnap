import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The narrowest window that gets the desktop layout; below it the app keeps
/// its phone layout. It is also where the wallet drawer becomes permanent.
const desktopLayoutMinWidth = 840.0;

/// Platforms with a pointer, a keyboard and resizable windows.
bool isDesktopPlatform(TargetPlatform platform) => switch (platform) {
  TargetPlatform.macOS ||
  TargetPlatform.windows ||
  TargetPlatform.linux => true,
  TargetPlatform.android ||
  TargetPlatform.iOS ||
  TargetPlatform.fuchsia => false,
};

/// Whether to lay the app out as a desktop app: a desktop platform with a
/// wide enough window. Tests pick the platform with
/// `debugDefaultTargetPlatformOverride`.
bool isDesktopLayout(BuildContext context) =>
    isDesktopPlatform(defaultTargetPlatform) &&
    MediaQuery.sizeOf(context).width >= desktopLayoutMinWidth;

/// Builds [desktop] in the desktop layout and [mobile] otherwise.
class DesktopLayoutBuilder extends StatelessWidget {
  final WidgetBuilder desktop;
  final WidgetBuilder mobile;

  const DesktopLayoutBuilder({
    super.key,
    required this.desktop,
    required this.mobile,
  });

  @override
  Widget build(BuildContext context) =>
      isDesktopLayout(context) ? desktop(context) : mobile(context);
}

/// Shows [child] outside the desktop layout only, but keeps it mounted:
/// a flow it started holds its context, and widening the window must not
/// pull that context out from under it.
class MobileOnly extends StatelessWidget {
  final Widget child;

  const MobileOnly({super.key, required this.child});

  @override
  Widget build(BuildContext context) => Visibility(
    visible: !isDesktopLayout(context),
    maintainState: true,
    child: child,
  );
}
