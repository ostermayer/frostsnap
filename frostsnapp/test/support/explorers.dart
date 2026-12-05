import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// The app's default explorers: mempool.space on mainnet and signet.
final mempoolExplorers = ExplorerSettings(
  explorers: [
    for (final (network, base) in [
      (BitcoinNetwork.bitcoin, 'https://mempool.space/tx/'),
      (BitcoinNetwork.signet, 'https://mempool.space/signet/tx/'),
    ])
      NetworkExplorer(
        network: network,
        explorer: const BlockExplorer.mempoolSpace(),
        txUrlBase: base,
      ),
  ],
);
