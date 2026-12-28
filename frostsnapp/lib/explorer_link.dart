import 'package:flutter/material.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:url_launcher/url_launcher.dart';

/// Builds [builder] with whether [network]'s "View in explorer" links show,
/// again each time the user picks another explorer. They hide when the user
/// picked none, or one that shows nothing for [network].
class ExplorerLinks extends StatelessWidget {
  final BitcoinNetwork network;
  final Widget Function(BuildContext context, bool shown) builder;

  const ExplorerLinks({
    super.key,
    required this.network,
    required this.builder,
  });

  @override
  Widget build(BuildContext context) => NetworkServerBuilder(
    network: network,
    builder: (context, server) => builder(context, server?.txUrlBase != null),
  );
}

/// Opens [txid] on [network] in the user's block explorer. With no explorer
/// for [network], nothing opens. A link that fails to open says so, rather
/// than do nothing.
Future<void> openInExplorer(
  BuildContext context, {
  required BitcoinNetwork network,
  required String txid,
}) async {
  final base = SettingsContext.of(context)!.serverOf(network)?.txUrlBase;
  if (base == null) return;
  final url = Uri.tryParse('$base$txid');
  var opened = false;
  // Rust checked the address, and only a web page may open here.
  if (url != null && (url.isScheme('https') || url.isScheme('http'))) {
    try {
      opened = await launchUrl(url);
    } catch (_) {
      opened = false;
    }
  }
  if (!opened && context.mounted) {
    showErrorSnackbar(
      context,
      'The block explorer didn\'t open. Check its address in Settings.',
    );
  }
}
