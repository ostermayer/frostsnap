import 'package:flutter/material.dart';
import 'package:frostsnap/servers/node_check_message.dart';
import 'package:frostsnap/servers/own_node_setup.dart';
import 'package:frostsnap/servers/server_choices.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

String heldTitle(HeldReason held) => switch (held) {
  HeldReason.upgradeQuestion => 'Offline until you choose a server',
  HeldReason.unreadableSettings => 'Your server settings can\'t be read',
};

String heldText(ElectrumServer server, HeldReason held) => switch (held) {
  HeldReason.upgradeQuestion =>
    'You use your own server ${server.url}, but a public server is set as its '
        'backup. Frostsnap needs to know if it may use the backup.',
  HeldReason.unreadableSettings =>
    'Frostsnap can\'t tell which server you chose, so it stays offline. '
        'Choose again.',
};

/// The ways out of being held for [held].
class HeldNetworkActions extends StatelessWidget {
  final ElectrumServer server;
  final HeldReason held;

  const HeldNetworkActions({
    super.key,
    required this.server,
    required this.held,
  });

  @override
  Widget build(BuildContext context) => OverflowBar(
    alignment: MainAxisAlignment.end,
    overflowAlignment: OverflowBarAlignment.end,
    spacing: 8,
    children: switch (held) {
      HeldReason.upgradeQuestion => [
        FilledButton(
          onPressed: () => askAboutPublicBackup(context, server),
          child: const Text('Choose'),
        ),
      ],
      HeldReason.unreadableSettings => [
        TextButton(
          onPressed: () => confirmPublicServers(context, server),
          child: const Text('Public servers'),
        ),
        FilledButton(
          onPressed: () => showOwnNodeSetup(context, server),
          child: const Text('My own node'),
        ),
      ],
    },
  );
}

/// Says why a network is offline. The server page shows the ways out of
/// unreadable settings anyway, so only the question gets a button here.
class HeldNetworkNotice extends StatelessWidget {
  final ElectrumServer server;
  final HeldReason held;

  const HeldNetworkNotice({
    super.key,
    required this.server,
    required this.held,
  });

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
    child: ServerNotice(
      icon: Icons.link_off,
      color: Theme.of(context).colorScheme.error,
      title: heldTitle(held),
      body: heldText(server, held),
      action: held == HeldReason.upgradeQuestion
          ? HeldNetworkActions(server: server, held: held)
          : null,
    ),
  );
}
