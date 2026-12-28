import 'package:flutter/material.dart';
import 'package:frostsnap/servers/edit_server_dialog.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/servers/server_status.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

extension PublicServersInUse on ElectrumServer {
  /// Whether the primary or the backup server is turned on.
  bool uses({required bool isBackup}) => switch (enabled) {
    ElectrumEnabled.all => true,
    ElectrumEnabled.primaryOnly => !isBackup,
    ElectrumEnabled.none => false,
  };
}

/// The primary and the backup server of a network in public mode.
class PublicServers extends StatelessWidget {
  final ElectrumServer server;
  final ChainStatus? status;

  const PublicServers({super.key, required this.server, required this.status});

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!.settings;
    return Column(
      children: [
        PublicServerTile(
          server: server,
          isBackup: false,
          status: status,
          onTap: () => _edit(context, isBackup: false),
          trailing: const Icon(Icons.chevron_right),
        ),
        IconButton(
          icon: const Icon(Icons.swap_vert),
          tooltip: 'Swap primary and backup',
          onPressed: () => changeServers(
            context,
            () => settings.setElectrumServers(
              network: server.network,
              primary: server.backupUrl,
              backup: server.url,
            ),
          ),
        ),
        PublicServerTile(
          server: server,
          isBackup: true,
          status: status,
          onTap: () => _edit(context, isBackup: true),
          trailing: const Icon(Icons.chevron_right),
        ),
      ],
    );
  }

  void _edit(BuildContext context, {required bool isBackup}) => showDialog(
    context: context,
    builder: (context) => EditServerDialog(
      network: server.network,
      initialUrl: isBackup ? server.backupUrl : server.url,
      isBackup: isBackup,
    ),
  );
}

/// One of the two public servers, with its state and a switch.
class PublicServerTile extends StatelessWidget {
  final ElectrumServer server;
  final bool isBackup;
  final ChainStatus? status;
  final VoidCallback? onTap;
  final Widget? trailing;

  const PublicServerTile({
    super.key,
    required this.server,
    required this.isBackup,
    required this.status,
    required this.onTap,
    this.trailing,
  });

  ElectrumEnabled _enabledWith(bool on) => isBackup
      ? (on ? ElectrumEnabled.all : ElectrumEnabled.primaryOnly)
      : (on ? ElectrumEnabled.primaryOnly : ElectrumEnabled.none);

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!.settings;
    final isOn = server.uses(isBackup: isBackup);
    // There is no backup without a primary.
    final canSwitch = !isBackup || server.enabled != ElectrumEnabled.none;
    final title = isBackup ? 'Backup Server' : 'Primary Server';
    return ListTile(
      leading: ServerDot(
        state: isOn ? slotState(status, isBackup: isBackup) : null,
      ),
      title: Text(title),
      subtitle: Text(
        isBackup ? server.backupUrl : server.url,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            label: 'Use the ${title.toLowerCase()}',
            child: Switch(
              value: isOn,
              onChanged: canSwitch
                  ? (on) => changeServers(
                      context,
                      () => settings.setElectrumEnabled(
                        network: server.network,
                        enabled: _enabledWith(on),
                      ),
                    )
                  : null,
            ),
          ),
          ?trailing,
        ],
      ),
      onTap: onTap,
    );
  }
}
