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
