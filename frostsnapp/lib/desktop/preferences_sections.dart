import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/preferences_window.dart';
import 'package:frostsnap/desktop/window_lock.dart';
import 'package:frostsnap/desktop/app_intents.dart';
import 'package:frostsnap/desktop/preferences_server.dart';
import 'package:frostsnap/logs.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/settings_tiles.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/udev_setup.dart';

/// What the preferences window shows for [section].
Widget preferencesSectionBody(PreferencesSection section) => switch (section) {
  PreferencesSection.general => const _GeneralPreferences(),
  PreferencesSection.server => const ServerPreferences(),
  PreferencesSection.privacy => const _PrivacyPreferences(),
  PreferencesSection.devices => const _DevicesPreferences(),
};

/// A section's scrolling page: its name, then its groups.
class PreferencesPage extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const PreferencesPage({
    super.key,
    required this.title,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
      children: [
        Semantics(
          header: true,
          child: Text(title, style: Theme.of(context).textTheme.titleLarge),
        ),
        const SizedBox(height: 12),
        ...children,
      ],
    );
  }
}

/// A titled box of related settings rows.
class PreferenceGroup extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const PreferenceGroup({
    super.key,
    required this.title,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4, bottom: 6),
            child: Semantics(
              header: true,
              child: Text(
                title,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ),
          Card.outlined(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Column(children: children),
          ),
        ],
      ),
    );
  }
}

/// Opens one of the app's settings pages over the preferences window, with
/// a back button to return.
Future<void> showPreferencesPage(
  BuildContext context, {
  required String title,
  required Widget child,
}) => showDialog<void>(
  context: context,
  // The page takes the window's place, so the app underneath stays as dim
  // as the window left it.
  barrierColor: Colors.transparent,
  builder: (context) => Dialog(
    clipBehavior: Clip.antiAlias,
    child: ConstrainedBox(
      constraints: BoxConstraints.loose(PreferencesWindow.size),
      child: PreferencesSurface(
        label: title,
        child: Scaffold(
          appBar: AppBar(title: Text(title)),
          body: child,
        ),
      ),
    ),
  ),
);

class _GeneralPreferences extends StatelessWidget {
  const _GeneralPreferences();

  @override
  Widget build(BuildContext context) {
    final logCtx = FrostsnapContext.of(context);
    return PreferencesPage(
      title: PreferencesSection.general.label,
      children: [
        const PreferenceGroup(
          title: 'Appearance',
          children: [
            AppearanceTile(
              title: Text('Theme'),
              icon: Icons.brightness_6_outlined,
            ),
          ],
        ),
        PreferenceGroup(
          title: 'Advanced',
          children: [
            const DeveloperModeTile(title: Text('Developer mode')),
            if (logCtx != null)
              ListTile(
                leading: const Icon(Icons.list_alt),
                title: const Text('Logs'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showPreferencesPage(
                  context,
                  title: 'Logs',
                  child: LogPane(logStream: logCtx.logStream),
                ),
              ),
          ],
        ),
        const PreferenceGroup(title: 'About', children: [AboutPage()]),
      ],
    );
  }
}

class _PrivacyPreferences extends StatelessWidget {
  const _PrivacyPreferences();

  @override
  Widget build(BuildContext context) {
    final settingsCtx = SettingsContext.of(context)!;
    return PreferencesPage(
      title: PreferencesSection.privacy.label,
      children: [
        PreferenceGroup(
          title: 'Amounts',
          children: [
            StreamBuilder<DisplaySettings>(
              stream: settingsCtx.displaySettings,
              builder: (context, snap) => SwitchListTile(
                secondary: const Icon(Icons.visibility_off_outlined),
                title: const Text('Hide amounts'),
                subtitle: const Text(
                  'Frostsnap replaces the digits of every amount with '
                  'asterisks.',
                ),
                value:
                    snap.data?.hideBalance ??
                    settingsCtx.settings.hideBalance(),
                onChanged: settingsCtx.setHideBalance,
              ),
            ),
          ],
        ),
        if (WindowLock.maybeOf(context) case final lock?)
          PreferenceGroup(
            title: 'Lock',
            children: [
              ListTile(
                leading: const Icon(Icons.lock_outline_rounded),
                title: Text(
                  'Lock the window '
                  '(${shortcutLabel(shortcutFor(const LockIntent(), defaultTargetPlatform)!, defaultTargetPlatform)})',
                ),
                subtitle: const Text(
                  'The lock covers every wallet until you unlock the window. '
                  'It\'s a privacy screen, not encryption.',
                ),
                trailing: OutlinedButton(
                  onPressed: lock.lock,
                  child: const Text('Lock now'),
                ),
              ),
            ],
          ),
      ],
    );
  }
}

class _DevicesPreferences extends StatelessWidget {
  const _DevicesPreferences();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settingsCtx = SettingsContext.of(context)!;
    final isLinux = defaultTargetPlatform == TargetPlatform.linux;
    return StreamBuilder<DeveloperSettings>(
      stream: settingsCtx.developerSettings,
      initialData: settingsCtx.developerSettings.valueOrNull,
      builder: (context, snap) {
        final developerMode = snap.data?.developerMode ?? false;
        return PreferencesPage(
          title: PreferencesSection.devices.label,
          children: [
            if (isLinux)
              PreferenceGroup(
                title: 'USB',
                children: [
                  ListTile(
                    leading: const Icon(Icons.usb),
                    title: const Text('USB device setup'),
                    subtitle: const Text(
                      'USB setup lets Frostsnap reach devices without root.',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showPreferencesPage(
                      context,
                      title: 'USB device setup',
                      child: const UdevSetupPage(),
                    ),
                  ),
                ],
              ),
            if (developerMode)
              PreferenceGroup(
                title: 'Developer',
                children: [
                  const UsbTile(title: Text('USB')),
                  EraseDevicesTile(
                    title: Text(
                      'Erase multiple devices',
                      style: TextStyle(
                        color: legibleAccent(theme, Colors.redAccent),
                      ),
                    ),
                    icon: Icons.delete_sweep,
                  ),
                ],
              ),
            if (!isLinux && !developerMode)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  'Frostsnap finds devices over USB by itself, so this '
                  'computer needs no setup.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
