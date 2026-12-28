import 'package:flutter/material.dart';
import 'package:frostsnap/dialog_content_with_actions.dart';
import 'package:frostsnap/progress_indicator.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/tofu_certificate_dialog.dart';

enum _EditServerState {
  input,
  connecting,
  saving,
  certificate,
  success,
  failure,
}

class EditServerDialog extends StatefulWidget {
  final BitcoinNetwork network;
  final String initialUrl;
  final bool isBackup;

  const EditServerDialog({
    super.key,
    required this.network,
    required this.initialUrl,
    required this.isBackup,
  });

  @override
  State<EditServerDialog> createState() => _EditServerDialogState();
}

class _EditServerDialogState extends State<EditServerDialog> {
  late TextEditingController _controller;
  _EditServerState _state = _EditServerState.input;
  String? _errorMessage;
  UntrustedCertificate? _certificateInfo;
  int _attempts = 0;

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

  Future<void> _connect() => _attempt((settings, url) async {
    return settings.probeElectrumServer(network: widget.network, url: url);
  });

  Future<void> _acceptCertificate() async {
    final certificate = _certificateInfo;
    if (certificate == null) return;
    await _attempt((settings, url) async {
      await settings.trustElectrumCertificate(
        network: widget.network,
        serverUrl: url,
        certificate: certificate.certificateDer,
      );
      return settings.probeElectrumServer(network: widget.network, url: url);
    });
  }

  // Cancel and dismissal can't stop a probe already running in Rust, so each attempt is numbered
  // and only the current one may go on. Saving is the commit point: once it is sent it can't be
  // withdrawn, so from then on the dialog offers no Cancel and can't be dismissed.
  Future<void> _attempt(
    Future<ConnectionResult> Function(Settings settings, String url) probe,
  ) async {
    final attempt = ++_attempts;
    final settings = SettingsContext.of(context)!.settings;
    final url = _controller.text;
    setState(() {
      _state = _EditServerState.connecting;
      _errorMessage = null;
    });

    try {
      final result = await probe(settings, url);
      if (!_isCurrent(attempt)) return;
      switch (result) {
        case ConnectionResult_Success():
          setState(() => _state = _EditServerState.saving);
          await settings.setElectrumServer(
            network: widget.network,
            url: url,
            isBackup: widget.isBackup,
          );
          if (!_isCurrent(attempt)) return;
          setState(() => _state = _EditServerState.success);
        case ConnectionResult_CertificatePromptNeeded(:final field0):
          setState(() {
            _state = _EditServerState.certificate;
            _certificateInfo = field0;
          });
        case ConnectionResult_Failed(:final field0):
          setState(() {
            _state = _EditServerState.failure;
            _errorMessage = field0;
          });
      }
    } catch (e) {
      if (!_isCurrent(attempt)) return;
      setState(() {
        _state = _EditServerState.failure;
        _errorMessage = e.toString();
      });
    }
  }

  bool _isCurrent(int attempt) => mounted && attempt == _attempts;

  void _rejectCertificate() {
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
    _attempts++;
    setState(() {
      _state = _EditServerState.input;
    });
  }

  String get _title =>
      widget.isBackup ? 'Edit Backup Server' : 'Edit Primary Server';

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _state != _EditServerState.saving,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _attempts++;
      },
      child: Dialog(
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
                child: _buildContent(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildContent() {
    switch (_state) {
      case _EditServerState.input:
        return _buildInputContent();
      case _EditServerState.connecting:
        return _buildConnectingContent(cancellable: true);
      case _EditServerState.saving:
        return _buildConnectingContent(cancellable: false);
      case _EditServerState.certificate:
        return _buildCertificateContent();
      case _EditServerState.success:
        return _buildSuccessContent();
      case _EditServerState.failure:
        return _buildFailureContent();
    }
  }

  Widget _buildInputContent() {
    return DialogContentWithActions(
      key: const ValueKey(_EditServerState.input),
      content: TextField(
        controller: _controller,
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          labelText: 'Server URL',
          helperText: widget.isBackup
              ? null
              : 'For a node of your own, choose “My own node” instead. Then no '
                    'public backup is used.',
          helperMaxLines: 4,
        ),
        onSubmitted: (_) => _connect(),
      ),
      actions: [
        TextButton(
          onPressed: _restoreDefault,
          child: const Text('Restore Default'),
        ),
        FilledButton(onPressed: _connect, child: const Text('Connect & Save')),
      ],
    );
  }

  Widget _buildConnectingContent({required bool cancellable}) {
    final theme = Theme.of(context);

    return DialogContentWithActions(
      key: const ValueKey(_EditServerState.connecting),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const FsProgressIndicator(),
          const SizedBox(height: 24),
          Text('Connecting to server...', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            _controller.text,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: cancellable ? _cancel : null,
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
      key: const ValueKey(_EditServerState.certificate),
      certificateInfo: _certificateInfo!,
      serverUrl: _controller.text,
      onAccept: _acceptCertificate,
      onReject: _rejectCertificate,
    );
  }

  Widget _buildSuccessContent() {
    final theme = Theme.of(context);

    return DialogContentWithActions(
      key: const ValueKey(_EditServerState.success),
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
            _controller.text,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    );
  }

  Widget _buildFailureContent() {
    final theme = Theme.of(context);

    return DialogContentWithActions(
      key: const ValueKey(_EditServerState.failure),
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
        FilledButton(onPressed: _tryAgain, child: const Text('Try Again')),
      ],
    );
  }
}
