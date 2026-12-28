import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/servers/held_network.dart';
import 'package:frostsnap/servers/own_node.dart';
import 'package:frostsnap/servers/server_choices.dart';
import 'package:frostsnap/servers/server_status.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

const _staleBalance = 'Your balance may be out of date.';

/// Says under a wallet's balance that the balance may be old, when the app
/// stays offline rather than use a server the user has not agreed to, and
/// while the user's own node is still syncing. Asks
/// the open question about a public backup once in each run of the app.
class OfflineBanner extends StatelessWidget {
  final BitcoinNetwork network;

  const OfflineBanner({super.key, required this.network});

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!;
    return NetworkServerBuilder(
      network: network,
      builder: (context, server) => AnimatedSize(
        duration: Durations.medium4,
        curve: Curves.easeInOutCubicEmphasized,
        alignment: Alignment.topCenter,
        child: switch (server) {
          ElectrumServer(:final held?) => _HeldBanner(
            key: ValueKey(network),
            server: server,
            held: held,
          ),
          ElectrumServer(mode: ServerMode.ownNode) => _ownNode(
            settings,
            server,
          ),
          _ => const SizedBox(width: double.infinity),
        },
      ),
    );
  }

  Widget _ownNode(SettingsContext settings, ElectrumServer server) =>
      StreamBuilder<ChainStatus>(
        stream: settings.chainStatusStream(network),
        builder: (context, snap) {
          final status = snap.data;
          if (status == null) return const SizedBox(width: double.infinity);
          if (status.syncingAt case final newest?) {
            return _BannerCard(
              icon: Icons.hourglass_top,
              title: 'Still syncing',
              text: 'Connected. ${stillSyncing(context, newest)}',
            );
          }
          return OwnNodeAway(
            status: status,
            builder: (context, away) => away == null
                ? const SizedBox(width: double.infinity)
                : _away(server, away.problem),
          );
        },
      );

  Widget _away(ElectrumServer server, ConnProblem? problem) {
    final isUnreachable =
        problem == null || problem.kind == ProblemKind.unreachable;
    final consequence = [
      notUsingPublicServers,
      _staleBalance,
      if (isUnreachable) ?_awayFromHome,
    ].join(' ');
    return _BannerCard(
      title: awayTitle(problem),
      text: [?problem?.text, consequence].join('\n'),
      actions: TryNodeAgain(server: server),
    );
  }

  static String? get _awayFromHome => switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.iOS =>
      'If you are not at home, connect to your home network or VPN.',
    _ => null,
  };
}

class _HeldBanner extends StatefulWidget {
  final ElectrumServer server;
  final HeldReason held;

  const _HeldBanner({super.key, required this.server, required this.held});

  @override
  State<_HeldBanner> createState() => _HeldBannerState();
}

class _HeldBannerState extends State<_HeldBanner> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _askOnce());
  }

  void _askOnce() {
    if (!mounted || widget.held != HeldReason.upgradeQuestion) return;
    final asked = SettingsContext.of(context)!.backupQuestionsAsked;
    // Never on top of something else the user is doing. The banner stays.
    final isInFront = ModalRoute.of(context)?.isCurrent ?? true;
    if (isInFront && !asked.contains(widget.server.network)) {
      askAboutPublicBackup(context, widget.server);
    }
  }

  @override
  Widget build(BuildContext context) => _BannerCard(
    title: heldTitle(widget.held),
    text: '${heldText(widget.server, widget.held)} $_staleBalance',
    actions: HeldNetworkActions(server: widget.server, held: widget.held),
  );
}

class _BannerCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;
  final Widget? actions;

  const _BannerCard({
    this.icon = Icons.link_off,
    required this.title,
    required this.text,
    this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      shape: cardShape(context),
      color: tintSurfaceContainer(context, tint: theme.colorScheme.error),
      clipBehavior: Clip.hardEdge,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Row(
              spacing: 12,
              children: [
                ExcludeSemantics(
                  child: Icon(icon, color: theme.colorScheme.error),
                ),
                Expanded(
                  child: Text(title, style: theme.textTheme.titleMedium),
                ),
              ],
            ),
            Text(text, style: theme.textTheme.bodyMedium),
            if (actions case final actions?)
              Align(alignment: AlignmentDirectional.centerEnd, child: actions),
          ],
        ),
      ),
    );
  }
}
