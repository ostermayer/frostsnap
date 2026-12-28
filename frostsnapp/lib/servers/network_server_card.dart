import 'package:flutter/material.dart';
import 'package:frostsnap/bitcoin_network_ext.dart';
import 'package:frostsnap/servers/explorer_preference.dart';
import 'package:frostsnap/servers/held_network.dart';
import 'package:frostsnap/servers/own_node.dart';
import 'package:frostsnap/servers/own_node_setup.dart';
import 'package:frostsnap/servers/public_servers.dart';
import 'package:frostsnap/servers/server_choices.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// One network on the server page: whose servers it uses, those servers, and
/// where its transaction links go.
class NetworkServerCard extends StatelessWidget {
  final ElectrumServer server;

  const NetworkServerCard({super.key, required this.server});

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!;
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 16),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              server.network.displayName,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (server.held case final held?)
            HeldNetworkNotice(server: server, held: held),
          _ModeChoice(server: server),
          const Divider(height: 1, indent: 16, endIndent: 16),
          StreamBuilder<ChainStatus>(
            stream: settings.chainStatusStream(server.network),
            builder: (context, snap) => switch (server.mode) {
              ServerMode.public => PublicServers(
                server: server,
                status: snap.data,
              ),
              ServerMode.ownNode => Column(
                children: [
                  OwnNodeTile(server: server, status: snap.data),
                  ListTile(
                    leading: const Icon(Icons.edit_outlined),
                    title: const Text('Change my node'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showOwnNodeSetup(context, server),
                  ),
                ],
              ),
              null => const SizedBox.shrink(),
            },
          ),
          ExplorerPreference(server: server),
        ],
      ),
    );
  }
}

/// Public servers or the user's own node. Choosing the other one asks first,
/// so the choice shown is always the one in use.
class _ModeChoice extends StatelessWidget {
  final ElectrumServer server;

  const _ModeChoice({required this.server});

  @override
  Widget build(BuildContext context) => RadioGroup<ServerMode>(
    groupValue: server.mode,
    onChanged: (mode) {
      if (mode == ServerMode.public) confirmPublicServers(context, server);
      if (mode == ServerMode.ownNode) showOwnNodeSetup(context, server);
    },
    child: const Column(
      children: [
        RadioListTile(
          value: ServerMode.public,
          title: Text('Public servers'),
          subtitle: Text('Easy. They can see the addresses in your wallet.'),
        ),
        RadioListTile(
          value: ServerMode.ownNode,
          title: Text('My own node'),
          subtitle: Text('Private. Only your node sees your addresses.'),
        ),
      ],
    ),
  );
}
