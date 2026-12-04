import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/device_action_fullscreen_dialog.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/theme.dart';

// The settings rows that both the phone's Settings page and the desktop
// preferences window show. Each reads and writes the same SettingsContext,
// so the two layouts can never disagree about what a setting does.

/// Light, dark or the system's choice.
class AppearanceTile extends StatelessWidget {
  final Widget title;
  final IconData icon;

  const AppearanceTile({super.key, required this.title, required this.icon});

  @override
  Widget build(BuildContext context) {
    final settingsCtx = SettingsContext.of(context)!;
    return StreamBuilder(
      stream: settingsCtx.appearance,
      initialData: settingsCtx.settings.appearance(),
      builder: (context, snap) => ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        leading: Icon(icon),
        title: title,
        // Below the title rather than trailing it: three
        // segments do not fit beside it on a phone.
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: AppearancePicker(
              value: resolveAppearance(
                snap.data,
                isDesktop: isDesktopPlatform(defaultTargetPlatform),
              ),
              onChanged: settingsCtx.setAppearance,
            ),
          ),
        ),
      ),
    );
  }
}

/// Turns on wallets on Bitcoin's test networks.
class DeveloperModeTile extends StatelessWidget {
  final Widget title;

  const DeveloperModeTile({super.key, required this.title});

  @override
  Widget build(BuildContext context) {
    final settingsCtx = SettingsContext.of(context)!;
    return StreamBuilder(
      stream: settingsCtx.developerSettings,
      initialData: settingsCtx.developerSettings.valueOrNull,
      builder: (context, snap) {
        return Tooltip(
          message:
              "Developer mode turns on wallets for Bitcoin's test networks.",
          child: SwitchListTile(
            title: title,
            onChanged: (value) async {
              // The USB switch is hidden outside developer
              // mode, so leaving it off would strand the app
              // without devices.
              if (!value) coord.setUsbEnabled(enabled: true);
              await settingsCtx.settings.setDeveloperMode(value: value);
            },
            value: snap.data?.developerMode ?? false,
          ),
        );
      },
    );
  }
}

/// Lets another copy of the app use the devices. Shown only in developer
/// mode.
class UsbTile extends StatelessWidget {
  final Widget title;

  const UsbTile({super.key, required this.title});

  @override
  Widget build(BuildContext context) {
    final settingsCtx = SettingsContext.of(context)!;
    return StreamBuilder(
      stream: settingsCtx.developerSettings,
      initialData: settingsCtx.developerSettings.valueOrNull,
      builder: (context, snap) {
        return StatefulBuilder(
          builder: (context, setState) {
            if (!(snap.data?.developerMode ?? false)) {
              return SizedBox.shrink();
            }
            final usbEnabled = coord.usbEnabled();
            return Tooltip(
              message:
                  "Turning USB off lets another copy of the app on this "
                  "computer use the devices.",
              child: SwitchListTile(
                title: title,
                value: usbEnabled,
                onChanged: (value) {
                  coord.setUsbEnabled(enabled: value);
                  setState(() {});
                },
              ),
            );
          },
        );
      },
    );
  }
}

/// Wipes every connected device. Shown only in developer mode.
class EraseDevicesTile extends StatelessWidget {
  final Widget title;
  final IconData icon;

  const EraseDevicesTile({super.key, required this.title, required this.icon});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settingsCtx = SettingsContext.of(context)!;
    return StreamBuilder(
      stream: settingsCtx.developerSettings,
      initialData: settingsCtx.developerSettings.valueOrNull,
      builder: (context, snap) {
        final isDeveloperMode = snap.data?.developerMode ?? false;

        if (!isDeveloperMode) {
          return SizedBox.shrink();
        }

        return ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: Icon(icon, color: legibleAccent(theme, Colors.redAccent)),
          title: title,
          onTap: () async {
            await _showEraseAllDialog(context);
          },
        );
      },
    );
  }
}

Future<void> _showEraseAllDialog(BuildContext context) async {
  final currentUpdate = await GlobalStreams.deviceListSubject.first;
  final devicesToErase = currentUpdate.state.devices
      // intentionally erasing all and not filtering out "blank"
      .map((device) => device.id)
      .toList();
  // Settings may have closed while the device list arrived.
  if (!context.mounted) return;

  if (devicesToErase.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Connect one or more devices to erase')),
    );
    return;
  }

  late final FullscreenActionDialogController controller;

  controller = FullscreenActionDialogController(
    context: context,
    devices: devicesToErase,
    title: 'Erase Multiple Devices',
    body: (context) {
      final theme = Theme.of(context);
      return Card.filled(
        margin: EdgeInsets.zero,
        color: theme.colorScheme.errorContainer,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.warning_rounded),
              title: Text(
                'This will wipe all keys from devices.',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  'Devices will be rendered blank.\nThis action cannot be reverted, and the only way to restore keys is by loading their backups.',
                ),
              ),
              isThreeLine: true,
              textColor: theme.colorScheme.onErrorContainer,
              iconColor: theme.colorScheme.onErrorContainer,
              contentPadding: EdgeInsets.symmetric(horizontal: 16),
            ),
          ],
        ),
      );
    },
    actionButtons: [
      OutlinedButton(
        child: Text('Cancel'),
        onPressed: () async {
          await coord.sendCancelAll();
          await controller.clearAllActionsNeeded();
        },
      ),
      DeviceActionHint(),
    ],
  );

  // The controller already seeded its action-needed set from `devices:`
  // above and has pushed the dialog. Fire the erase command, then wait for
  // the dialog to dismiss — the controller's device-list watcher hides the
  // dialog as each device confirms the erase, resets, and disconnects.
  await coord.eraseAllDevices();
  await controller.awaitDismissed();
  controller.dispose();
}
