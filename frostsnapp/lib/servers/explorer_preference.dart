import 'package:flutter/material.dart';
import 'package:frostsnap/servers/server_sheet.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

String _name(BlockExplorer explorer) => switch (explorer) {
  BlockExplorer_MempoolSpace() => 'mempool.space',
  BlockExplorer_Blockstream() => 'blockstream.info',
  BlockExplorer_None() => 'None',
  BlockExplorer_Custom(:final field0) => field0,
};

/// Where transaction links go, in one sentence.
String explorerSummary(BlockExplorer explorer) => switch (explorer) {
  BlockExplorer_None() => 'Links to a block explorer are off.',
  _ =>
    'Links to a block explorer open ${_name(explorer)}, which then sees the '
        'transaction you look at.',
};

/// The same for right after [server] turned to public servers.
String explorerSummaryWhenPublic(ElectrumServer server) =>
    server.explorer == server.publicExplorer
    ? explorerSummary(server.explorer)
    : 'Links to a block explorer will be on. They open '
          '${_name(server.publicExplorer)}, which then sees the transaction you '
          'look at.';

String _summaryNow(ElectrumServer server) {
  final waits =
      server.held != null &&
      server.explorer is BlockExplorer_None &&
      server.publicExplorer is! BlockExplorer_None;
  return waits
      ? 'Links to a block explorer are off until you choose a server.'
      : explorerSummary(server.explorer);
}

/// The server page's setting for where [server]'s transaction links go.
class ExplorerPreference extends StatelessWidget {
  final ElectrumServer server;

  const ExplorerPreference({super.key, required this.server});

  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.travel_explore),
    title: const Text('Block explorer'),
    subtitle: Text(_summaryNow(server)),
    trailing: const Icon(Icons.chevron_right),
    onTap: () => showBottomSheetOrDialog(
      context,
      title: const Text('Block explorer'),
      builder: (context, scrollController) => ExplorerChoice(
        network: server.network,
        saved: server.explorer,
        scrollController: scrollController,
      ),
    ),
  );
}

enum _Kind { none, custom, mempoolSpace, blockstream }

/// Lets the user choose an explorer. Nothing is saved before "Save".
class ExplorerChoice extends StatefulWidget {
  final BitcoinNetwork network;
  final BlockExplorer saved;
  final ScrollController scrollController;

  const ExplorerChoice({
    super.key,
    required this.network,
    required this.saved,
    required this.scrollController,
  });

  @override
  State<ExplorerChoice> createState() => _ExplorerChoiceState();
}

class _ExplorerChoiceState extends State<ExplorerChoice> {
  late _Kind _kind = _kindOf(widget.saved);
  late final _address = TextEditingController(
    text: switch (widget.saved) {
      BlockExplorer_Custom(:final field0) => field0,
      _ => '',
    },
  );
  late final _public = knownBlockExplorers(network: widget.network);
  bool _saving = false;
  String? _error;

  static _Kind _kindOf(BlockExplorer explorer) => switch (explorer) {
    BlockExplorer_None() => _Kind.none,
    BlockExplorer_Custom() => _Kind.custom,
    BlockExplorer_MempoolSpace() => _Kind.mempoolSpace,
    BlockExplorer_Blockstream() => _Kind.blockstream,
  };

  BlockExplorer get _chosen => switch (_kind) {
    _Kind.none => const BlockExplorer.none(),
    _Kind.custom => BlockExplorer.custom(_address.text),
    _Kind.mempoolSpace => const BlockExplorer.mempoolSpace(),
    _Kind.blockstream => const BlockExplorer.blockstream(),
  };

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final route = ModalRoute.of(context)!;
    final settings = SettingsContext.of(context)!.settings;
    setState(() {
      _saving = true;
      _error = null;
    });
    final sheet = context;
    String? error;
    try {
      await settings.setBlockExplorer(
        network: widget.network,
        explorer: _chosen,
      );
      if (mounted && route.isCurrent) return Navigator.pop(sheet);
    } catch (e) {
      error = displayExceptionMessage(e);
      // A sheet can still be dragged away, or be under another page.
      if (!mounted || !route.isCurrent) showErrorSnackbar(sheet, error);
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  void _choose(_Kind? kind) => setState(() {
    _kind = kind ?? _kind;
    _error = null;
  });

  @override
  Widget build(BuildContext context) {
    final error = _error;
    return PopScope(
      canPop: !_saving,
      child: RadioGroup<_Kind>(
        groupValue: _kind,
        onChanged: _choose,
        child: ServerSheetBody(
          scrollController: widget.scrollController,
          actions: [
            FilledButton(
              onPressed: _saving ? null : _save,
              child: const Text('Save'),
            ),
          ],
          children: [
            const Text(
              'A transaction can link to a website that shows it. That website '
              'then knows that you are interested in the transaction.',
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const _Option(_Kind.none, 'None', 'No links. Most private.'),
                const _Option(
                  _Kind.custom,
                  'My own explorer',
                  'For example mempool on your own node.',
                ),
                if (_kind == _Kind.custom) _addressField(),
                for (final explorer in _public)
                  _Option(
                    _kindOf(explorer),
                    _name(explorer),
                    'Public website. It sees the transactions you look at.',
                  ),
              ],
            ),
            if (error != null && _kind != _Kind.custom)
              Semantics(
                liveRegion: true,
                child: Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _addressField() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: TextField(
      controller: _address,
      autofocus: _address.text.isEmpty,
      keyboardType: TextInputType.url,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        border: const OutlineInputBorder(),
        labelText: 'Explorer address',
        hintText: 'http://umbrel.local:3006',
        errorText: _error,
        errorMaxLines: 4,
      ),
      onSubmitted: (_) => _save(),
    ),
  );
}

class _Option extends StatelessWidget {
  final _Kind kind;
  final String title;
  final String subtitle;

  const _Option(this.kind, this.title, this.subtitle);

  @override
  Widget build(BuildContext context) => RadioListTile<_Kind>(
    value: kind,
    contentPadding: EdgeInsets.zero,
    title: Text(title),
    subtitle: Text(subtitle),
  );
}
