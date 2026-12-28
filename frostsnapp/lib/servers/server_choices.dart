import 'package:flutter/material.dart';
import 'package:frostsnap/bitcoin_network_ext.dart';
import 'package:frostsnap/servers/explorer_preference.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// Asks whether the public backup may be used next to the user's own server.
/// Closing it leaves the network offline.
Future<void> askAboutPublicBackup(BuildContext context, ElectrumServer server) {
  final settingsCtx = SettingsContext.of(context)!;
  final settings = settingsCtx.settings;
  final network = server.network;
  settingsCtx.backupQuestionsAsked.add(network);
  return askServerQuestion(
    context,
    title: 'May Frostsnap use a public server?',
    content: [
      Text(
        'You use your own server ${server.url}. If it does not answer, may '
        'Frostsnap use the public server ${server.backupUrl}?',
      ),
      const Text('A public server can see the addresses in your wallet.'),
      if (server.explorer != server.publicExplorer)
        Text('If you keep the backup: ${explorerSummaryWhenPublic(server)}'),
      Text(
        'Until you choose, Frostsnap stays offline on ${network.displayName}.',
      ),
    ],
    answers: [
      ServerAnswer(
        'Keep the backup',
        change: () => settings.keepPublicBackup(network: network),
      ),
      ServerAnswer(
        'Only my node',
        recommended: true,
        change: () => settings.useOwnNode(network: network, url: server.url),
      ),
    ],
  );
}

/// Asks once before [server]'s network turns to public servers.
Future<bool> confirmPublicServers(BuildContext context, ElectrumServer server) {
  final settings = SettingsContext.of(context)!.settings;
  final network = server.network;
  return askServerQuestion(
    context,
    title: 'Use public servers?',
    content: [
      const Text(
        'Frostsnap will connect to these servers. They can see the addresses '
        'in your wallet.',
      ),
      Text('${server.publicUrl}\n${server.backupUrl}'),
      Text(explorerSummaryWhenPublic(server)),
    ],
    answers: [
      const ServerAnswer('Cancel'),
      ServerAnswer(
        'Use public servers',
        recommended: true,
        change: () => settings.usePublicServers(
          network: network,
          primary: server.publicUrl,
          backup: server.backupUrl,
        ),
      ),
    ],
  );
}

/// Asks once before the node at [address] is used without encryption, and
/// uses it if the user agrees.
Future<bool> confirmUnencryptedNode(
  BuildContext context, {
  required BitcoinNetwork network,
  required OwnNodeAddress address,
}) {
  final settings = SettingsContext.of(context)!.settings;
  final onInternet = address.reach == Reach.internet;
  final warning = Theme.of(context).colorScheme.error;
  Future<void> use() => settings.useOwnNode(network: network, url: address.url);
  return askServerQuestion(
    context,
    title: onInternet
        ? 'Not safe without encryption'
        : 'This connection is not encrypted',
    content: [
      if (onInternet)
        Text(
          '${address.url} is not on your home network. Everyone on the way to '
          'it can see your addresses and transactions, and can change what '
          'your node tells you.',
          style: TextStyle(color: warning),
        )
      else
        const Text(
          'Other people and devices on your network can see your addresses '
          'and transactions.',
        ),
      const Text(
        'A false server could show you a payment that never arrived. It can\'t '
        'take your coins: your Frostsnap device still checks where money goes.',
      ),
      if (onInternet)
        const Text(
          'Use TLS if your node offers it. A VPN such as WireGuard or '
          'Tailscale also encrypts the connection.',
        ),
    ],
    answers: onInternet
        ? [
            ServerAnswer('Use it anyway', change: use),
            const ServerAnswer('Go back', recommended: true),
          ]
        : [
            const ServerAnswer('Go back'),
            ServerAnswer('Use my node', recommended: true, change: use),
          ],
  );
}
