import 'package:flutter/material.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet_tx_details.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';

/// How wide the QR code shows beside the address.
const _qrSize = 240.0;

/// When `address` was last paid, from the wallet's transactions, or null
/// when none of them pays it.
DateTime? lastPaidAt(List<Transaction> txs, AddressInfo address) {
  final spk = address.address.spk();
  int? latest;
  for (final tx in txs) {
    if (tx.sumOutputsToSpk(spk: spk) <= 0) continue;
    // When it confirmed, else when the wallet first saw it.
    final seconds = tx.timestamp();
    if (seconds != null && (latest == null || seconds > latest)) {
      latest = seconds;
    }
  }
  return latest == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(latest * 1000);
}

/// The Receive pane's body: the address and what the wallet knows of it
/// beside its QR code.
class ReceiveLayout extends StatelessWidget {
  final AddressInfo address;

  /// When the address was last paid, for the reuse warning.
  final DateTime? lastUsed;

  /// Whether the user told the device check the payer has this address.
  final bool checked;
  final Widget label;
  final Widget qr;

  const ReceiveLayout({
    super.key,
    required this.address,
    required this.lastUsed,
    required this.checked,
    required this.label,
    required this.qr,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 24,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 16,
            children: [
              _AddressHeading(address: address),
              _AddressText(address: address),
              if (address.used) _ReuseWarning(lastUsed: lastUsed),
              label,
              if (checked) const _Checked(),
            ],
          ),
        ),
        SizedBox(width: _qrSize, child: qr),
      ],
    );
  }
}

class _AddressHeading extends StatelessWidget {
  final AddressInfo address;

  const _AddressHeading({required this.address});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final path = address.derivationPath;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Text(
          'Receive address #${address.index}',
          style: theme.textTheme.titleMedium,
        ),
        if (path.isNotEmpty)
          Text.rich(
            TextSpan(
              text: 'Derivation path  ',
              children: [
                TextSpan(text: path.join('/'), style: monospaceTextStyle),
              ],
            ),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    );
  }
}

class _AddressText extends StatelessWidget {
  final AddressInfo address;

  const _AddressText({required this.address});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      spacedHex(address.address.toString()),
      style: theme.textTheme.titleLarge?.copyWith(
        fontFamily: monospaceTextStyle.fontFamily,
        decoration: address.used ? TextDecoration.lineThrough : null,
      ),
    );
  }
}

/// The address was paid before. Paying it again links the payments, so the
/// pane says so and points at Next address.
class _ReuseWarning extends StatelessWidget {
  final DateTime? lastUsed;

  const _ReuseWarning({required this.lastUsed});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lastUsed = this.lastUsed;
    final when = lastUsed == null
        ? null
        : humanReadableTimeDifference(DateTime.now(), lastUsed);
    return Card.filled(
      margin: EdgeInsets.zero,
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            Icon(
              Icons.warning_amber_rounded,
              color: theme.colorScheme.onErrorContainer,
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4,
                children: [
                  Text(
                    when == null
                        ? 'This address was paid already.'
                        : 'This address was paid ${when.toLowerCase()}.',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                  Text(
                    'Paying it again links both payments to you for anyone '
                    'watching the chain. Next address gives a fresh address.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Checked extends StatelessWidget {
  const _Checked();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      spacing: 8,
      children: [
        Icon(Icons.verified_rounded, color: theme.colorScheme.primary),
        Expanded(
          child: Text(
            'You checked this address on a device.',
            style: theme.textTheme.bodyMedium,
          ),
        ),
      ],
    );
  }
}

/// The address's QR code, once the address is handed out. Before, a button
/// that hands it out to show the code, which waits for a label.
class ReceiveQr extends StatelessWidget {
  final AddressInfo address;
  final bool shown;
  final VoidCallback? onShow;

  const ReceiveQr({
    super.key,
    required this.address,
    required this.shown,
    required this.onShow,
  });

  @override
  Widget build(BuildContext context) {
    if (!shown) {
      return AspectRatio(
        aspectRatio: 1,
        child: Card.outlined(
          margin: EdgeInsets.zero,
          child: Center(
            child: TextButton.icon(
              onPressed: onShow,
              icon: const Icon(Icons.qr_code_2_rounded),
              label: const Text('Show QR code'),
            ),
          ),
        ),
      );
    }
    final image = QrImage(
      QrCode.fromData(
        // Uppercase packs smaller, but the gain is too small to matter.
        data: address.address.bip21Uri(),
        errorCorrectLevel: QrErrorCorrectLevel.M,
      ),
    );
    // Dark on light in either appearance: QR codes scan most reliably so.
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
      ),
      child: AspectRatio(
        aspectRatio: 1,
        child: PrettyQrView(
          qrImage: image,
          decoration: const PrettyQrDecoration(
            shape: PrettyQrSmoothSymbol(color: Colors.black),
          ),
        ),
      ),
    );
  }
}
