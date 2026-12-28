import 'package:flutter/material.dart';
import 'package:frostsnap/servers/node_check_message.dart';
import 'package:frostsnap/servers/own_node_setup_controller.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// Searches this computer for a node when the user asks, and lets them pick
/// from what was found. Picking only fills in the address.
class FoundNodes extends StatelessWidget {
  final OwnNodeSetupController setup;
  final bool enabled;

  const FoundNodes({super.key, required this.setup, required this.enabled});

  @override
  Widget build(BuildContext context) {
    final found = setup.found;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilledButton.tonalIcon(
            onPressed: enabled && !setup.isSearching ? setup.find : null,
            icon: const Icon(Icons.search),
            label: Text(
              setup.isSearching ? 'Searching…' : 'Find node on this computer',
            ),
          ),
        ),
        if (setup.searchError case final error?)
          _Outcome(error)
        else if (found != null && found.isEmpty)
          const _Outcome(
            'No node found on this computer. It may be stopped, or still doing '
            'its first sync. If it runs on another computer, type its address '
            'below.',
          )
        else if (found != null) ...[
          const _Outcome('Is one of these yours? Choose it.'),
          for (final node in found) _tile(context, node),
        ],
      ],
    );
  }

  Widget _tile(BuildContext context, FoundNode node) {
    final check = node.check;
    final summary = nodeCheckSummary(MaterialLocalizations.of(context), check);
    final colors = Theme.of(context).colorScheme;
    return Card.outlined(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        enabled: enabled,
        leading: Icon(
          isUsable(check) ? Icons.dns : Icons.warning_amber,
          color: isUsable(check) ? colors.primary : colors.error,
        ),
        title: Text(check is NodeCheck_Ready ? check.software : 'A node'),
        subtitle: Text('${node.url}\n$summary'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => setup.pick(node),
      ),
    );
  }
}

class _Outcome extends StatelessWidget {
  final String text;

  const _Outcome(this.text);

  @override
  Widget build(BuildContext context) =>
      Semantics(liveRegion: true, child: Text(text));
}
