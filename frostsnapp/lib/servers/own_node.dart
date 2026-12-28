import 'package:flutter/material.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/servers/server_status.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

const notUsingPublicServers = 'Not using public servers.';

/// Says that a node that has only got to block [newest] gives an old balance.
String stillSyncing(BuildContext context, int newest) {
  final block = MaterialLocalizations.of(context).formatDecimal(newest);
  return 'Your node is still syncing (block $block), so your balance may be '
      'out of date.';
}

/// What is wrong with a node that is not connected because of [problem].
String awayTitle(ConnProblem? problem) => switch (problem?.kind) {
  ProblemKind.unreachable || null => 'Can\'t reach your node',
  ProblemKind.notReady => 'Your node isn\'t ready',
  ProblemKind.unusable => 'Can\'t use your node',
};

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

  String _state(BuildContext context, ChainStatus? away) {
    if (!_isOn) return 'Turned off. $notUsingPublicServers';
    if (away != null) {
      return '${awayTitle(away.problem)}. $notUsingPublicServers';
    }
    if (status?.syncingAt case final newest?) {
      return 'Connected. ${stillSyncing(context, newest)}';
    }
    return switch (status?.state) {
      ChainStatusState.connected => 'Connected',
      ChainStatusState.connecting => 'Connecting…',
      _ => 'Not connected',
    };
  }

  Widget _tile(BuildContext context, ChainStatus? away) {
    final settings = SettingsContext.of(context)!.settings;
    final network = server.network;
    final problem = _isOn ? away?.problem?.text : null;
    final dot = away?.state ?? status?.state;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: ServerDot(state: _isOn ? dot : null),
          title: const Text('My node'),
          subtitle: Text(
            [server.url, _state(context, away), ?problem].join('\n'),
          ),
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
