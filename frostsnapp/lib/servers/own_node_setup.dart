import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/progress_indicator.dart';
import 'package:frostsnap/servers/found_nodes.dart';
import 'package:frostsnap/servers/node_check_message.dart';
import 'package:frostsnap/servers/own_node_setup_controller.dart';
import 'package:frostsnap/servers/server_choices.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/tofu_certificate_dialog.dart';

/// Lets the user choose their own node for [server]'s network, or another
/// address for it. Nothing changes before "Use my node".
Future<void> showOwnNodeSetup(BuildContext context, ElectrumServer server) {
  final isOwnNode = server.mode == ServerMode.ownNode;
  final isQuestion = server.held == HeldReason.upgradeQuestion;
  return showBottomSheetOrDialog(
    context,
    title: Text(isOwnNode ? 'Change my node' : 'Use my own node'),
    builder: (context, scrollController) => OwnNodeSetup(
      network: server.network,
      initialUrl: isOwnNode || isQuestion ? server.url : '',
      scrollController: scrollController,
    ),
  );
}

class OwnNodeSetup extends StatefulWidget {
  final BitcoinNetwork network;
  final String initialUrl;
  final ScrollController scrollController;

  const OwnNodeSetup({
    super.key,
    required this.network,
    this.initialUrl = '',
    required this.scrollController,
  });

  @override
  State<OwnNodeSetup> createState() => _OwnNodeSetupState();
}

class _OwnNodeSetupState extends State<OwnNodeSetup> {
  late final _setup = OwnNodeSetupController(
    settings: SettingsContext.of(context)!.settings,
    network: widget.network,
    initialUrl: widget.initialUrl,
  );
  final _resultKey = GlobalKey();
  bool _saving = false;

  /// Other computers on the network are never searched, and a phone doesn't
  /// run a node.
  static bool get _canSearch => switch (defaultTargetPlatform) {
    TargetPlatform.linux ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    _setup.addListener(_showResult);
  }

  @override
  void dispose() {
    _setup.dispose();
    super.dispose();
  }

  /// Scrolls to the test and what it found, which on a phone may be out of sight.
  void _showResult() {
    final hasNews = _setup.isTesting || _setup.check != null;
    if (!hasNews && _setup.error == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final result = _resultKey.currentContext;
      if (result == null) return;
      Scrollable.ensureVisible(
        result,
        duration: Durations.short4,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  Future<void> _use() async {
    // The button may still show what held before the last edit.
    final address = _setup.usable;
    if (_saving || address == null) return;
    final sheet = context;
    final route = ModalRoute.of(sheet)!;
    if (!route.isCurrent) return;
    setState(() => _saving = true);
    var used = false;
    try {
      if (address.tls || address.reach == Reach.thisComputer) {
        final settings = SettingsContext.of(sheet)!.settings;
        await settings.useOwnNode(network: widget.network, url: address.url);
        used = true;
      } else {
        used = await confirmUnencryptedNode(
          sheet,
          network: widget.network,
          address: address,
        );
      }
    } catch (e) {
      showErrorSnackbar(sheet, displayExceptionMessage(e));
    }
    if (!mounted) return;
    if (used && route.isCurrent) return Navigator.pop(sheet);
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_saving,
      child: ListenableBuilder(
        listenable: _setup,
        builder: (context, _) {
          final untrusted = _setup.untrusted;
          return untrusted == null
              ? _form(context)
              : TofuCertificateDialog(
                  certificateInfo: untrusted,
                  serverUrl: _setup.tested!.url,
                  onAccept: () => _setup.trust(untrusted),
                  onReject: _setup.rejectCertificate,
                );
        },
      ),
    );
  }

  Widget _form(BuildContext context) {
    final busy = _setup.isTesting || _saving;
    return ServerSheetBody(
      scrollController: widget.scrollController,
      actions: [
        OutlinedButton(
          onPressed: busy ? null : _setup.test,
          child: const Text('Test connection'),
        ),
        FilledButton(
          onPressed: _setup.usable == null || busy ? null : _use,
          child: const Text('Use my node'),
        ),
      ],
      children: [
        const Text(
          'Frostsnap can read your wallet from your own node, so that no '
          'public server sees your addresses.',
        ),
        const Text(
          'It works with rbitcoin, electrs and Fulcrum. Bitcoin Core alone is '
          'not enough: it needs electrs or Fulcrum beside it.',
        ),
        if (_canSearch) FoundNodes(setup: _setup, enabled: !busy),
        NodeAddressFields(setup: _setup, enabled: !_saving),
        KeyedSubtree(key: _resultKey, child: _result(context)),
      ],
    );
  }

  Widget _result(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (_setup.isTesting) {
      return Semantics(
        liveRegion: true,
        label: 'Testing the connection',
        child: const Center(child: FsProgressIndicator()),
      );
    }
    if (_setup.check case final check?) {
      return NodeCheckMessage(check: check, network: widget.network);
    }
    if (_setup.error case final error?) {
      return ServerNotice(
        icon: Icons.error_outline,
        color: colors.error,
        title: 'This address can\'t be used',
        body: error,
      );
    }
    return Text(
      'Test the connection first. Nothing changes until you press '
      '“Use my node”.',
      style: TextStyle(color: colors.onSurfaceVariant),
    );
  }
}

/// Where the node is, and whether the connection to it is encrypted.
class NodeAddressFields extends StatelessWidget {
  final OwnNodeSetupController setup;
  final bool enabled;

  const NodeAddressFields({
    super.key,
    required this.setup,
    required this.enabled,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        TextField(
          controller: setup.text,
          enabled: enabled,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'Address of your node',
            hintText: '192.168.1.50:50001',
          ),
          onSubmitted: (_) => setup.test(),
        ),
        const SizedBox(height: 4),
        Text('Encryption', style: theme.textTheme.labelLarge),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('None')),
            ButtonSegment(value: true, label: Text('TLS')),
          ],
          selected: {setup.tls},
          onSelectionChanged: enabled
              ? (choice) => setup.setTls(choice.single)
              : null,
        ),
        Text(
          'Most nodes at home use port 50001 without encryption and port '
          '50002 with TLS. rbitcoin has no encryption.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}
