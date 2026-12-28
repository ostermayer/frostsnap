import 'package:flutter/material.dart';
import 'package:frostsnap/bitcoin_network_ext.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// Whether a node with this result can be chosen. It may still have to catch
/// up before it shows a balance.
bool isUsable(NodeCheck check) =>
    check is NodeCheck_Ready ||
    check is NodeCheck_Syncing ||
    check is NodeCheck_IndexBusy;

/// What was found, in a few words, for a list of nodes.
String nodeCheckSummary(MaterialLocalizations words, NodeCheck check) =>
    switch (check) {
      NodeCheck_Ready(:final height) =>
        'Ready · block ${words.formatDecimal(height)}',
      NodeCheck_Syncing(:final height) =>
        'Still catching up · block ${words.formatDecimal(height)}',
      NodeCheck_MissingAddressIndex() => 'Has no address index',
      NodeCheck_IndexBusy() => 'Still building its address index',
      NodeCheck_WrongNetwork() => 'For another Bitcoin network',
      NodeCheck_CertificatePromptNeeded() =>
        'Needs you to trust its certificate',
      NodeCheck_Failed() => 'Does not work',
    };

/// Says what a test of the user's own node found, and what to do about it.
class NodeCheckMessage extends StatelessWidget {
  final NodeCheck check;
  final BitcoinNetwork network;

  const NodeCheckMessage({
    super.key,
    required this.check,
    required this.network,
  });

  (String, String) _words(MaterialLocalizations words) => switch (check) {
    NodeCheck_Ready(:final software, :final height) => (
      'Your node is ready',
      '$software · block ${words.formatDecimal(height)}',
    ),
    NodeCheck_Syncing(:final height, :final tipTime) => (
      'Your node is still catching up',
      'Its newest block, ${words.formatDecimal(height)}, is from ${_date(words, tipTime)}. You '
          'can use it now. Your balance comes later, when it has caught up.',
    ),
    NodeCheck_IndexBusy() => (
      'Your node is still building its address index',
      'You can use it now. Your balance comes later, when the index is ready.',
    ),
    NodeCheck_MissingAddressIndex() => (
      'Your node can\'t look up addresses',
      'If it is rbitcoin, restart it with --sh-index. Then test it again.',
    ),
    NodeCheck_WrongNetwork() => (
      'This node is for another Bitcoin network',
      'Frostsnap needs a ${network.displayName} node here. Check the port: '
          'each network has its own.',
    ),
    NodeCheck_CertificatePromptNeeded() => (
      'The certificate is not trusted yet',
      'Test the node again to look at its certificate.',
    ),
    NodeCheck_Failed(:final field0) => (
      'Can\'t connect to your node',
      [
        field0,
        'rbitcoin does not answer until its first sync is done.',
        'Also check the address, the port and the encryption.',
      ].join('\n'),
    ),
  };

  static String _date(MaterialLocalizations words, int unixSeconds) => words
      .formatShortDate(DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000));

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (icon, color) = switch (check) {
      NodeCheck_Ready() => (Icons.check_circle_outline, colors.primary),
      NodeCheck_Syncing() ||
      NodeCheck_IndexBusy() => (Icons.hourglass_top, colors.tertiary),
      _ => (Icons.error_outline, colors.error),
    };
    final (title, body) = _words(MaterialLocalizations.of(context));
    return ServerNotice(icon: icon, color: color, title: title, body: body);
  }
}

/// A box that says one thing, read aloud when it appears.
class ServerNotice extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String body;
  final Widget? action;

  const ServerNotice({
    super.key,
    required this.icon,
    required this.color,
    required this.title,
    required this.body,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      liveRegion: true,
      container: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              ExcludeSemantics(child: Icon(icon, color: color)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 4,
                  children: [
                    Text(title, style: theme.textTheme.titleSmall),
                    Text(body, style: theme.textTheme.bodyMedium),
                    if (action case final action?)
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: action,
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
