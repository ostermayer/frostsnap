import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/icons.dart';
import 'package:frostsnap/servers/held_network.dart';
import 'package:frostsnap/servers/own_node.dart';
import 'package:frostsnap/servers/public_servers.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/servers/server_status.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

/// Whether the wallet is connected, and the way to more about it.
class ChainStatusIcon extends StatelessWidget {
  final ChainStatus chainStatus;

  const ChainStatusIcon({super.key, required this.chainStatus});

  String _summary(BuildContext context) {
    final held = chainStatus.held;
    if (held != null) return heldTitle(held);
    final url = chainStatus.onBackup
        ? chainStatus.backupUrl
        : chainStatus.primaryUrl;
    final ownNode = chainStatus.mode == ServerMode.ownNode;
    return [
      if (ownNode) 'My node, ',
      if (chainStatus.state == ChainStatusState.idle)
        'Idle'
      else
        stateName(chainStatus.state),
      ': $url',
      if (ownNode && chainStatus.state == ChainStatusState.disconnected)
        '. $notUsingPublicServers',
      if (chainStatus.syncingAt case final newest?)
        '. ${stillSyncing(context, newest)}',
    ].join();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final double iconSize = IconTheme.of(context).size ?? 30.0;
    final state = chainStatus.state;
    final connected = state == ChainStatusState.connected;

    return Tooltip(
      message: _summary(context),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          IconButton(
            iconSize: iconSize,
            icon: Icon(
              connected ? Icons.link : Icons.link_off,
              color: chainStatus.held == null
                  ? stateColor(colors, state)
                  : colors.error,
            ),
            onPressed: () => _showServerStatusSheet(context),
          ),
          if (state == ChainStatusState.connecting)
            Positioned(
              bottom: 0,
              right: 0,
              child: SpinningSyncIcon.always(size: iconSize * 0.7),
            ),
          if (connected &&
              (chainStatus.onBackup || chainStatus.syncingAt != null))
            Positioned(
              top: 2,
              right: 2,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: colors.tertiary,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.priority_high,
                  size: iconSize * 0.4,
                  color: colors.onTertiary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _showServerStatusSheet(BuildContext context) {
    final network = WalletContext.of(context)?.superWallet.network;
    if (network == null) return;
    showAppBottomSheet(
      context,
      builder: (context) =>
          ServerStatusSheet(network: network, lastStatus: chainStatus),
    );
  }
}

/// The servers of [network] and what they are doing, with switches.
class ServerStatusSheet extends StatelessWidget {
  final BitcoinNetwork network;
  final ChainStatus lastStatus;

  const ServerStatusSheet({
    super.key,
    required this.network,
    required this.lastStatus,
  });

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              'Server Status',
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          NetworkServerBuilder(
            network: network,
            builder: (context, server) => StreamBuilder<ChainStatus>(
              stream: settings.chainStatusStream(network),
              initialData: lastStatus,
              builder: (context, snap) => server == null
                  ? const SizedBox.shrink()
                  : _servers(context, server, snap.data ?? lastStatus),
            ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _servers(
    BuildContext context,
    ElectrumServer server,
    ChainStatus status,
  ) {
    final held = server.held;
    if (held != null) return _held(server, held);
    if (server.mode == ServerMode.ownNode) {
      return OwnNodeTile(server: server, status: status);
    }
    return Column(
      children: [
        for (final isBackup in [false, true])
          PublicServerTile(
            server: server,
            isBackup: isBackup,
            status: status,
            onTap: server.uses(isBackup: isBackup)
                ? () => _connectTo(context, useBackup: isBackup)
                : null,
          ),
      ],
    );
  }

  void _connectTo(BuildContext context, {required bool useBackup}) {
    final settings = SettingsContext.of(context)!.settings;
    Navigator.pop(context);
    changeServers(
      context,
      () => settings.connectTo(network: network, useBackup: useBackup),
    );
  }

  Widget _held(ElectrumServer server, HeldReason held) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(heldTitle(held)),
        Text(heldText(server, held)),
        HeldNetworkActions(server: server, held: held),
      ],
    ),
  );
}
