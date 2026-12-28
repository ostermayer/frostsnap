import 'package:flutter/material.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/servers/server_status.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

const notUsingPublicServers = 'Not using public servers.';

/// The user's own node as the only server of its network: what it is doing,
/// and a switch.
class OwnNodeTile extends StatelessWidget {
  final ElectrumServer server;

  /// `null` until the app knows.
  final ChainStatus? status;

  const OwnNodeTile({super.key, required this.server, required this.status});

  bool get _isOn => server.enabled != ElectrumEnabled.none;

  @override
  Widget build(BuildContext context) {
    final status = this.status;
    if (status == null) return _tile(context, null);
    return OwnNodeAway(status: status, builder: _tile);
  }

  String _state(ChainStatus? away) {
    if (!_isOn) return 'Turned off. $notUsingPublicServers';
    if (away != null) return 'Can\'t reach your node. $notUsingPublicServers';
    return switch (status?.state) {
      ChainStatusState.connected => 'Connected',
      ChainStatusState.connecting => 'Connecting…',
      _ => 'Not connected',
    };
  }

  Widget _tile(BuildContext context, ChainStatus? away) {
    final settings = SettingsContext.of(context)!.settings;
    final network = server.network;
    final problem = _isOn ? away?.problem : null;
    final dot = away?.state ?? status?.state;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: ServerDot(state: _isOn ? dot : null),
          title: const Text('My node'),
          subtitle: Text([server.url, _state(away), ?problem].join('\n')),
          trailing: Semantics(
            label: 'Use my node',
            child: Switch(
              value: _isOn,
              onChanged: (on) => changeServers(
                context,
                () => settings.setElectrumEnabled(
                  network: network,
                  enabled: on
                      ? ElectrumEnabled.primaryOnly
                      : ElectrumEnabled.none,
                ),
              ),
            ),
          ),
        ),
        if (_isOn && away != null)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TryNodeAgain(server: server),
            ),
          ),
      ],
    );
  }
}

class TryNodeAgain extends StatelessWidget {
  final ElectrumServer server;

  const TryNodeAgain({super.key, required this.server});

  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: () => changeServers(
      context,
      () => SettingsContext.of(
        context,
      )!.settings.connectTo(network: server.network, useBackup: false),
    ),
    child: const Text('Try again'),
  );
}
