import 'package:flutter/material.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/progress_indicator.dart';
import 'package:frostsnap/dialog_content_with_actions.dart';
import 'package:frostsnap/bitcoin_network_ext.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/tofu_certificate_dialog.dart';
import 'package:rxdart/rxdart.dart';

/// The state of one of a network's servers, primary or backup, given the
/// network's status. Only the server in use shows as connected.
ChainStatusState? serverStatus(
  ChainStatus? chainStatus, {
  required bool isBackup,
}) {
  if (chainStatus == null) return null;
  final state = chainStatus.state;
  if (state == ChainStatusState.idle) return ChainStatusState.idle;
  if (state == ChainStatusState.connected) {
    return chainStatus.onBackup == isBackup
        ? ChainStatusState.connected
        : ChainStatusState.idle;
  }
  if (state == ChainStatusState.connecting) {
    return ChainStatusState.connecting;
  }
  return state;
}

/// The colour of a server's status dot. A switched-off server is grey.
Color serverStatusColor(
  ThemeData theme,
  ChainStatusState? status, {
  required bool enabled,
}) {
  if (!enabled) return theme.colorScheme.outline;
  return switch (status) {
    ChainStatusState.connected => theme.colorScheme.primary,
    ChainStatusState.connecting => theme.colorScheme.tertiary,
    ChainStatusState.disconnected => theme.colorScheme.error,
    ChainStatusState.idle || null => theme.colorScheme.outline,
  };
}

class ElectrumServerSettingsPage extends StatelessWidget {
  const ElectrumServerSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!;
    final settingsStream = Rx.combineLatest2(
      settings.electrumSettings,
      settings.developerSettings,
      (ElectrumSettings electrum, DeveloperSettings developer) {
        return (
          developerMode: developer.developerMode,
          servers: electrum.electrumServers,
        );
      },
    );

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: StreamBuilder(
        stream: settingsStream,
        builder: (context, snap) {
          final servers = snap.data?.servers ?? [];
          final developerMode = snap.data?.developerMode ?? false;

          return ListView(
            children: servers.map((record) {
              final network = record.network;
              if (!network.isMainnet() && !developerMode) {
                return const SizedBox.shrink();
              }

              return _NetworkServerCard(
                network: network,
                primaryUrl: record.url,
                backupUrl: record.backupUrl,
                enabled: record.enabled,
              );
            }).toList(),
          );
        },
      ),
    );
  }
}

class _NetworkServerCard extends StatelessWidget {
  final BitcoinNetwork network;
  final String primaryUrl;
  final String backupUrl;
  final ElectrumEnabled enabled;

  const _NetworkServerCard({
    required this.network,
    required this.primaryUrl,
    required this.backupUrl,
    required this.enabled,
  });

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!;
    final primaryEnabled = enabled != ElectrumEnabled.none;
    final backupEnabled = enabled == ElectrumEnabled.all;

    return StreamBuilder<ChainStatus>(
      stream: settings.chainStatusStream(network),
      builder: (context, chainSnap) {
        final chainStatus = chainSnap.data;

        return Card(
          margin: const EdgeInsets.only(bottom: 16),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Text(
                  network.displayName,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ServerListTile(
                network: network,
                url: primaryUrl,
                isBackup: false,
                status: serverStatus(chainStatus, isBackup: false),
                enabled: primaryEnabled,
                onEnabledChanged: (value) async {
                  final newEnabled = value
                      ? ElectrumEnabled.primaryOnly
                      : ElectrumEnabled.none;
                  await settings.settings.setElectrumEnabled(
                    network: network,
                    enabled: newEnabled,
                  );
                },
              ),
              Center(
                child: IconButton(
                  icon: const Icon(Icons.swap_vert),
                  tooltip: 'Swap primary and backup',
                  onPressed: () async {
                    await settings.settings.setElectrumServers(
                      network: network,
                      primary: backupUrl,
                      backup: primaryUrl,
                    );
                  },
                ),
              ),
              ServerListTile(
                network: network,
                url: backupUrl,
                isBackup: true,
                status: serverStatus(chainStatus, isBackup: true),
                enabled: backupEnabled,
                onEnabledChanged: primaryEnabled
                    ? (value) async {
                        final newEnabled = value
                            ? ElectrumEnabled.all
                            : ElectrumEnabled.primaryOnly;
                        await settings.settings.setElectrumEnabled(
                          network: network,
                          enabled: newEnabled,
                        );
                      }
                    : null,
              ),
            ],
          ),
        );
      },
    );
  }
}

class ServerListTile extends StatelessWidget {
  final BitcoinNetwork network;
  final String url;
  final bool isBackup;
  final ChainStatusState? status;
  final bool enabled;
  final ValueChanged<bool>? onEnabledChanged;

  const ServerListTile({
    super.key,
    required this.network,
    required this.url,
    required this.isBackup,
    required this.status,
    required this.enabled,
    this.onEnabledChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final statusColor = serverStatusColor(theme, status, enabled: enabled);

    return ListTile(
      leading: Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(shape: BoxShape.circle, color: statusColor),
      ),
      title: Text(isBackup ? 'Backup Server' : 'Primary Server'),
      subtitle: Text(url, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Switch(value: enabled, onChanged: onEnabledChanged),
          const Icon(Icons.chevron_right),
        ],
      ),
      onTap: () => _showEditDialog(context),
    );
  }

  void _showEditDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (context) => EditServerDialog(
        network: network,
        initialUrl: url,
        isBackup: isBackup,
      ),
    );
  }
}

enum _EditServerState { input, connecting, certificate, success, failure }

class EditServerDialog extends StatefulWidget {
  final BitcoinNetwork network;
  final String initialUrl;
  final bool isBackup;

  /// Servers to pick from instead of typing an address. The desktop window
  /// offers the network's public servers here.
  final List<PublicElectrumServer> publicServers;

  const EditServerDialog({
    super.key,
    required this.network,
    required this.initialUrl,
    required this.isBackup,
    this.publicServers = const [],
  });

  @override
  State<EditServerDialog> createState() => _EditServerDialogState();
}

/// Stacks the pages like [AnimatedSwitcher.defaultLayoutBuilder], but a page
/// fading out takes no taps, keys or focus, and screen readers skip the
/// page. A tap on a fading Reject or Connect & Save would otherwise act on
/// an attempt that has moved on.
Widget _fadingPagesInert(Widget? current, List<Widget> previous) {
  // Every page keeps the same wrappers, keyed like the page, so a page
  // keeps its state when it starts to fade.
  Widget page(Widget child, {required bool fading}) => IgnorePointer(
    key: child.key,
    ignoring: fading,
    child: ExcludeFocus(
      excluding: fading,
      child: ExcludeSemantics(excluding: fading, child: child),
    ),
  );
  return Stack(
    alignment: Alignment.center,
    children: [
      for (final child in previous) page(child, fading: true),
      if (current != null) page(current, fading: false),
    ],
  );
}

class _EditServerDialogState extends State<EditServerDialog> {
  late TextEditingController _controller;
  _EditServerState _shown = _EditServerState.input;

  /// Goes up each time the dialog moves to another page. Each page is keyed
  /// by it, so a page that shows again, such as a second certificate, fades
  /// in as a new page rather than taking over the old page's held taps.
  int _page = 0;

  _EditServerState get _state => _shown;
  set _state(_EditServerState next) {
    _shown = next;
    _page++;
  }

  String? _errorMessage;
  UntrustedCertificate? _certificateInfo;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialUrl);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Counts attempts, so an attempt the user cancelled, or one that a newer
  /// attempt replaced, changes nothing when it finishes.
  int _attempt = 0;

  /// The address the current attempt tests, which a certificate it returns
  /// belongs to, whatever the field says by then.
  String _attemptUrl = '';

  /// A trust or a save on the way. Neither can be taken back, so Cancel
  /// waits until the write lands, and the dialog stays open meanwhile.
  bool _writing = false;

  Future<void> _connect() => _run();

  /// Runs [action] only while the page that built the button still shows
  /// and no write is on its way. A page fading out still gets the release
  /// of a tap that started on the page, and that tap mustn't act on a later
  /// attempt or undo a write.
  VoidCallback _onThisPage(VoidCallback action) {
    final page = _page;
    return () {
      if (page == _page && !_writing) action();
    };
  }

  /// Trusts the certificate the last attempt returned, then tries again.
  Future<void> _acceptCertificate() async {
    final certificate = _certificateInfo;
    if (certificate == null) return;
    final url = _attemptUrl;
    await _run(
      trust: () => SettingsContext.of(context)!.serverCheck.trustCertificate(
        network: widget.network,
        serverUrl: url,
        certificate: certificate.certificateDer,
      ),
      url: url,
    );
  }

  Future<void> _write(Future<void> Function() write) async {
    setState(() => _writing = true);
    try {
      await write();
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  /// Tests the server and saves the server once the test passes. Testing
  /// goes through the check handle, so the other settings never wait on the
  /// network, and Cancel during the test abandons the attempt before
  /// anything is saved.
  Future<void> _run({Future<void> Function()? trust, String? url}) async {
    if (_state == _EditServerState.connecting || _writing) return;
    final attempt = ++_attempt;
    final address = _attemptUrl = url ?? _controller.text;
    final settingsCtx = SettingsContext.of(context)!;
    bool current() => mounted && attempt == _attempt;
    setState(() {
      _state = _EditServerState.connecting;
      _errorMessage = null;
    });
    try {
      if (trust != null) await _write(trust);
      if (!current()) return;
      final result = await settingsCtx.serverCheck.test(
        network: widget.network,
        url: address,
      );
      if (!current()) return;
      if (result is ConnectionResult_Success) {
        await _write(
          () => settingsCtx.settings.setElectrumServer(
            network: widget.network,
            url: address,
            isBackup: widget.isBackup,
          ),
        );
        if (!current()) return;
      }
      _handleResult(result);
    } catch (e) {
      if (!current()) return;
      setState(() {
        _state = _EditServerState.failure;
        _errorMessage = e.toString();
      });
    }
  }

  void _handleResult(ConnectionResult result) {
    switch (result) {
      case ConnectionResult_Success():
        setState(() {
          _state = _EditServerState.success;
        });
        break;

      case ConnectionResult_CertificatePromptNeeded(:final field0):
        setState(() {
          _state = _EditServerState.certificate;
          _certificateInfo = field0;
        });
        break;

      case ConnectionResult_Failed(:final field0):
        setState(() {
          _state = _EditServerState.failure;
          _errorMessage = field0;
        });
        break;
    }
  }

  void _rejectCertificate() {
    _attempt++;
    setState(() {
      _state = _EditServerState.input;
      _certificateInfo = null;
    });
  }

  void _restoreDefault() {
    final defaultUrl = widget.isBackup
        ? widget.network.defaultBackupElectrumServer()
        : widget.network.defaultElectrumServer();
    setState(() => _controller.text = defaultUrl);
  }

  void _tryAgain() {
    setState(() {
      _state = _EditServerState.input;
      _errorMessage = null;
    });
  }

  void _cancel() {
    _attempt++;
    setState(() {
      _state = _EditServerState.input;
    });
  }

  String get _title =>
      widget.isBackup ? 'Edit Backup Server' : 'Edit Primary Server';

  @override
  Widget build(BuildContext context) {
    // While it connects, the dialog closes only through Cancel, so a trust
    // or a save the user started has finished when the dialog is gone.
    return PopScope(
      canPop: _state != _EditServerState.connecting && !_writing,
      child: _dialog(context),
    );
  }

  Widget _dialog(BuildContext context) {
    return Dialog(
      constraints: dialogConstraints,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
            child: Text(
              _title,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
          ),
          Flexible(
            child: AnimatedSwitcher(
              duration: Durations.medium4,
              transitionBuilder: (child, animation) {
                return FadeTransition(opacity: animation, child: child);
              },
              layoutBuilder: _fadingPagesInert,
              child: _buildContent(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContent() {
    switch (_state) {
      case _EditServerState.input:
        return _buildInputContent();
      case _EditServerState.connecting:
        return _buildConnectingContent();
      case _EditServerState.certificate:
        return _buildCertificateContent();
      case _EditServerState.success:
        return _buildSuccessContent();
      case _EditServerState.failure:
        return _buildFailureContent();
    }
  }

  Widget _buildInputContent() {
    final connect = _onThisPage(_connect);
    final page = _page;
    bool isCurrent() => mounted && page == _page && !_writing;
    return DialogContentWithActions(
      key: ValueKey((_EditServerState.input, _page)),
      content: TextField(
        controller: _controller,
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          labelText: 'Server URL',
          suffixIcon: widget.publicServers.isEmpty
              ? null
              : _PublicServerMenu(
                  servers: widget.publicServers,
                  isCurrent: isCurrent,
                  onPicked: (url) => setState(() => _controller.text = url),
                ),
        ),
        onSubmitted: (_) => connect(),
      ),
      actions: [
        TextButton(
          onPressed: _onThisPage(_restoreDefault),
          child: const Text('Restore Default'),
        ),
        FilledButton(onPressed: connect, child: const Text('Connect & Save')),
      ],
    );
  }

  Widget _buildConnectingContent() {
    final theme = Theme.of(context);

    return DialogContentWithActions(
      key: ValueKey((_EditServerState.connecting, _page)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const FsProgressIndicator(),
          const SizedBox(height: 24),
          Text('Connecting to server...', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            _attemptUrl,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _writing ? null : _onThisPage(_cancel),
          child: const Text('Cancel'),
        ),
      ],
    );
  }

  Widget _buildCertificateContent() {
    if (_certificateInfo == null) {
      return const SizedBox.shrink();
    }

    return TofuCertificateDialog(
      key: ValueKey((_EditServerState.certificate, _page)),
      certificateInfo: _certificateInfo!,
      serverUrl: _attemptUrl,
      onAccept: _onThisPage(_acceptCertificate),
      onReject: _onThisPage(_rejectCertificate),
    );
  }

  Widget _buildSuccessContent() {
    final theme = Theme.of(context);

    return DialogContentWithActions(
      key: ValueKey((_EditServerState.success, _page)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.check_circle_outline,
            size: 56,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(height: 8),
          Text('Server saved', style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            _attemptUrl,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: _onThisPage(() => Navigator.of(context).pop()),
          child: const Text('Done'),
        ),
      ],
    );
  }

  Widget _buildFailureContent() {
    final theme = Theme.of(context);

    return DialogContentWithActions(
      key: ValueKey((_EditServerState.failure, _page)),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, size: 56, color: theme.colorScheme.error),
          const SizedBox(height: 8),
          Text('Connection failed', style: theme.textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            _errorMessage ?? 'Unknown error',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: _onThisPage(_tryAgain),
          child: const Text('Try Again'),
        ),
      ],
    );
  }
}

/// Fills the server field with a public server, listed by who runs it.
class _PublicServerMenu extends StatelessWidget {
  final List<PublicElectrumServer> servers;

  /// Whether the page that built the menu still shows. A tap held on the
  /// button can land after the dialog moved on, and then opens nothing.
  final bool Function() isCurrent;
  final ValueChanged<String> onPicked;

  const _PublicServerMenu({
    required this.servers,
    required this.isCurrent,
    required this.onPicked,
  });

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      tooltip: 'Public servers',
      icon: const Icon(Icons.arrow_drop_down),
      onSelected: (url) {
        if (isCurrent()) onPicked(url);
      },
      // A menu with no items doesn't open.
      itemBuilder: (context) => !isCurrent()
          ? const []
          : [
              for (final server in servers)
                PopupMenuItem(
                  value: server.url,
                  child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(server.name),
                    subtitle: Text(server.url),
                  ),
                ),
            ],
    );
  }
}
