import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// The size a desktop window opens at.
const desktopDefaultWindowSize = Size(1280, 800);

/// The smallest desktop window: sidebar, header and every table column
/// show in full. Measured, not guessed: see `desktop_window_test.dart`.
/// The native runners enforce it; keep them in step.
const desktopMinWindowSize = Size(1030, 500);

/// Platforms with a pointer, a keyboard and resizable windows.
bool isDesktopPlatform(TargetPlatform platform) => switch (platform) {
  TargetPlatform.macOS ||
  TargetPlatform.windows ||
  TargetPlatform.linux => true,
  TargetPlatform.android ||
  TargetPlatform.iOS ||
  TargetPlatform.fuchsia => false,
};

/// Whether to lay the app out as a desktop app: on every desktop platform,
/// at any window size. The window never gets small enough to need the phone
/// layout (see [desktopMinWindowSize]). Tests pick the platform with
/// `debugDefaultTargetPlatformOverride`.
bool isDesktopLayout() => isDesktopPlatform(defaultTargetPlatform);
