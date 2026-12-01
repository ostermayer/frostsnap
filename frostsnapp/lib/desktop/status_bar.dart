import 'package:flutter/material.dart';
import 'package:frostsnap/backup_workflow.dart';
import 'package:frostsnap/bitcoin_network_ext.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/desktop/desktop_layout.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/wallet.dart';

/// The window content, with [statusBar] under it in the desktop layout.
///
/// One shape for both layouts, so resizing across the breakpoint never
/// rebuilds [child].
class DesktopFrame extends StatelessWidget {
  final Widget statusBar;
  final Widget child;

  const DesktopFrame({super.key, required this.statusBar, required this.child});

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Expanded(child: child),
      if (isDesktopLayout(context)) statusBar,
    ],
  );
}

/// The status bar's colours: each M3 "on" role clears 4.5:1 on the
/// container in both themes.
class StatusBarColors {
  final Color background;
  final Color text;
  final Color link;
  final Color warning;

  StatusBarColors.of(ColorScheme scheme)
    : background = scheme.surfaceContainer,
      text = scheme.onSurfaceVariant,
      link = scheme.primary,
      warning = scheme.error;
}

/// The status bar for the wallet [context] is in, or the devices alone
/// when no wallet is selected.
class WalletStatusBar extends StatelessWidget {
  const WalletStatusBar({super.key});

  @override
  Widget build(BuildContext context) {
    final deviceCount = GlobalStreams.deviceListSubject.map(
      (update) => update.state.devices.length,
    );
    final walletCtx = WalletContext.of(context);
    if (walletCtx == null) return DesktopStatusBar(deviceCount: deviceCount);

    final settingsCtx = SettingsContext.of(context)!;
    final frostKey = coord.getFrostKey(keyId: walletCtx.keyId);
    return DesktopStatusBar(
      chainStatus: settingsCtx.chainStatusStream(walletCtx.network),
      network: walletCtx.network.displayName,
      blockHeight: walletCtx.txStream.map(
        (_) => walletCtx.superWallet.height(),
      ),
      deviceCount: deviceCount,
      backupsUnfinished: walletCtx.backupStream.map((run) => !run.isComplete),
      onOpenBackups: frostKey == null
          ? null
          : () => showBackupChecklist(context, walletCtx, frostKey),
      onOpenServerStatus: (status) =>
          ChainStatusIcon.showServerStatusSheet(context, status),
    );
  }
}

/// Connection, chain tip, devices and unfinished backups along the bottom of
/// the desktop window. Each part is a stream, so it stays current.
class DesktopStatusBar extends StatelessWidget {
  static const height = 28.0;

  final Stream<ChainStatus>? chainStatus;
  final String? network;
  final Stream<int>? blockHeight;
  final Stream<int> deviceCount;
  final Stream<bool>? backupsUnfinished;
  final VoidCallback? onOpenBackups;
  final ValueChanged<ChainStatus>? onOpenServerStatus;

  const DesktopStatusBar({
    super.key,
    this.chainStatus,
    this.network,
    this.blockHeight,
    required this.deviceCount,
    this.backupsUnfinished,
    this.onOpenBackups,
    this.onOpenServerStatus,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = StatusBarColors.of(theme.colorScheme);
    final chainStatus = this.chainStatus;
    final blockHeight = this.blockHeight;
    final backupsUnfinished = this.backupsUnfinished;

    return Semantics(
      container: true,
      label: 'Status',
      child: Material(
        color: colors.background,
        child: Container(
          height: height,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: theme.colorScheme.outlineVariant),
            ),
          ),
          child: DefaultTextStyle(
            style: theme.textTheme.labelMedium!.copyWith(color: colors.text),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            child: Row(
              spacing: 20,
              children: [
                if (chainStatus != null)
                  Flexible(
                    child: StreamBuilder<ChainStatus>(
                      stream: chainStatus,
                      builder: (context, snapshot) => snapshot.hasData
                          ? _Connection(
                              status: snapshot.data!,
                              onTap: onOpenServerStatus,
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                if (network != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      Text(network!),
                      if (blockHeight != null)
                        StreamBuilder<int>(
                          stream: blockHeight,
                          builder: (context, snapshot) {
                            final height = snapshot.data ?? 0;
                            return height > 0
                                ? Text('Block ${_grouped(height)}')
                                : const SizedBox.shrink();
                          },
                        ),
                    ],
                  ),
                StreamBuilder<int>(
                  stream: deviceCount,
                  builder: (context, snapshot) => Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4,
                    children: [
                      Icon(Icons.usb_rounded, size: 14, color: colors.text),
                      Text(_devicesLabel(snapshot.data ?? 0)),
                    ],
                  ),
                ),
                const Spacer(),
                if (backupsUnfinished != null)
                  Flexible(
                    child: StreamBuilder<bool>(
                      stream: backupsUnfinished,
                      builder: (context, snapshot) => snapshot.data == true
                          ? _BackupsLink(
                              color: colors.warning,
                              onTap: onOpenBackups,
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _devicesLabel(int count) => switch (count) {
    0 => 'No devices',
    1 => '1 device',
    _ => '$count devices',
  };

  static String _grouped(int n) => n.toString().replaceAllMapped(
    RegExp(r'\B(?=(\d{3})+(?!\d))'),
    (_) => ',',
  );
}

class _Connection extends StatelessWidget {
  final ChainStatus status;
  final ValueChanged<ChainStatus>? onTap;

  const _Connection({required this.status, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (label, dot) = switch (status.state) {
      ChainStatusState.connected => ('Connected', scheme.primary),
      ChainStatusState.connecting => ('Connecting', scheme.tertiary),
      ChainStatusState.disconnected => ('Disconnected', scheme.error),
      ChainStatusState.idle => ('Idle', scheme.outline),
    };
    final url = status.onBackup ? status.backupUrl : status.primaryUrl;
    final onTap = this.onTap;

    return InkWell(
      onTap: onTap == null ? null : () => onTap(status),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(shape: BoxShape.circle, color: dot),
          ),
          Text(label),
          Flexible(child: Text(url)),
        ],
      ),
    );
  }
}

class _BackupsLink extends StatelessWidget {
  final Color color;
  final VoidCallback? onTap;

  const _BackupsLink({required this.color, required this.onTap});

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        Icon(Icons.warning_rounded, size: 14, color: color),
        Flexible(
          child: Text(
            'Backups unfinished',
            style: TextStyle(
              color: color,
              decoration: TextDecoration.underline,
            ),
          ),
        ),
      ],
    ),
  );
}
