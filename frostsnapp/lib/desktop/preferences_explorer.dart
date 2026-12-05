import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// The choices in the explorer menu. Custom stands for whichever address the
/// user types.
enum _Choice {
  mempoolSpace('mempool.space'),
  blockstream('Blockstream'),
  none('None'),
  custom('Custom…');

  final String label;

  const _Choice(this.label);

  /// What picking this stores, or `null` for Custom, which waits for an
  /// address.
  BlockExplorer? get explorer => switch (this) {
    mempoolSpace => const BlockExplorer.mempoolSpace(),
    blockstream => const BlockExplorer.blockstream(),
    none => const BlockExplorer.none(),
    custom => null,
  };

  static _Choice of(BlockExplorer explorer) => switch (explorer) {
    BlockExplorer_MempoolSpace() => mempoolSpace,
    BlockExplorer_Blockstream() => blockstream,
    BlockExplorer_None() => none,
    BlockExplorer_Custom() => custom,
  };
}

/// Where [network]'s "View in Explorer" links go: a known explorer, none,
/// which hides the links, or an address the user types.
class ExplorerPreference extends StatefulWidget {
  final BitcoinNetwork network;

  const ExplorerPreference({super.key, required this.network});

  @override
  State<ExplorerPreference> createState() => _ExplorerPreferenceState();
}

class _ExplorerPreferenceState extends State<ExplorerPreference> {
  /// Custom was picked but no address saved yet, so the field shows.
  bool _editingCustom = false;
  String? _error;

  /// Counts picks, so a save that finishes after a later pick leaves the
  /// later pick's state alone.
  int _picks = 0;

  late final List<_Choice> _choices = [
    for (final known in knownBlockExplorers(network: widget.network))
      _Choice.of(known),
    _Choice.none,
    _Choice.custom,
  ];

  /// Stores [explorer], and says whether the save landed while it was still
  /// the latest pick.
  Future<bool> _save(BlockExplorer explorer) async {
    final pick = ++_picks;
    try {
      await SettingsContext.of(
        context,
      )!.setBlockExplorer(widget.network, explorer);
      if (!mounted || pick != _picks) return false;
      // A custom address keeps its field even if the stored choice hasn't
      // reached the menu yet, so the field never closes under the user.
      setState(() => _error = null);
      return true;
    } catch (e) {
      if (!mounted || pick != _picks) return false;
      setState(() => _error = displayExceptionMessage(e));
      return false;
    }
  }

  /// Stores a custom address, and returns the address as Rust stored the
  /// address, tidied, once the save lands as the latest pick.
  Future<String?> _saveCustom(String address) async {
    final settings = SettingsContext.of(context)!;
    if (!await _save(BlockExplorer.custom(address))) return null;
    // Read from Rust, since the stream may not have the stored value yet.
    final stored = settings.settings
        .explorerSettings()
        .explorers
        .firstWhereOrNull((e) => e.network == widget.network)
        ?.explorer;
    return stored is BlockExplorer_Custom ? stored.field0 : null;
  }

  void _pick(_Choice? choice) {
    if (choice == null) return;
    final explorer = choice.explorer;
    setState(() {
      _editingCustom = explorer == null;
      _error = null;
    });
    if (explorer == null) {
      // Custom saves nothing until an address comes, and no earlier save
      // may close its field.
      _picks++;
      return;
    }
    _save(explorer);
  }

  @override
  Widget build(BuildContext context) {
    final explorers = SettingsContext.of(context)!.explorerSettings;
    return StreamBuilder<ExplorerSettings>(
      stream: explorers,
      initialData: explorers.valueOrNull,
      builder: (context, snap) {
        final current =
            snap.data?.explorers
                .firstWhereOrNull((e) => e.network == widget.network)
                ?.explorer ??
            const BlockExplorer.mempoolSpace();
        // An explorer that shows nothing on this network links nowhere,
        // which None says plainly.
        final stored = _Choice.of(current);
        final shown = _editingCustom
            ? _Choice.custom
            : (_choices.contains(stored) ? stored : _Choice.none);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              leading: const Icon(Icons.travel_explore),
              title: const Text('Block explorer'),
              subtitle: const Text(
                'View in Explorer links open this explorer. None hides the '
                'links.',
              ),
              trailing: DropdownButton<_Choice>(
                value: shown,
                underline: const SizedBox(),
                items: [
                  for (final choice in _choices)
                    DropdownMenuItem(value: choice, child: Text(choice.label)),
                ],
                onChanged: _pick,
              ),
            ),
            if (shown == _Choice.custom)
              _CustomAddress(
                saved: current is BlockExplorer_Custom ? current.field0 : '',
                error: _error,
                onSave: _saveCustom,
              )
            else if (_error case final error?)
              Padding(
                padding: const EdgeInsets.fromLTRB(72, 0, 16, 16),
                child: Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// The address of a custom explorer, starting from the saved one.
class _CustomAddress extends StatefulWidget {
  final String saved;
  final String? error;

  /// Saves an address, and completes with the stored form of the address,
  /// or `null` if the save failed or a later pick replaced the save.
  final Future<String?> Function(String) onSave;

  const _CustomAddress({
    required this.saved,
    required this.error,
    required this.onSave,
  });

  @override
  State<_CustomAddress> createState() => _CustomAddressState();
}

class _CustomAddressState extends State<_CustomAddress> {
  late final _address = TextEditingController(text: widget.saved);

  /// Whether the user has typed since the field last showed a stored
  /// address. Typed text is never replaced, even text that happens to match
  /// the stored address.
  bool _edited = false;

  Future<void> _save(String address) async {
    final stored = await widget.onSave(address);
    // Shows the tidied form Rust stored, unless the user has typed something
    // else since.
    if (stored != null && mounted && _address.text == address) {
      _address.text = stored;
      _edited = false;
    }
  }

  @override
  void didUpdateWidget(_CustomAddress oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Follows an address saved elsewhere while the field is untouched.
    if (widget.saved != oldWidget.saved && !_edited) {
      _address.text = widget.saved;
    }
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(72, 0, 16, 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: TextField(
              controller: _address,
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                isDense: true,
                labelText: 'Explorer address',
                hintText: 'https://mempool.example',
                helperText:
                    'Use an explorer with mempool.space\'s paths, such as '
                    'one you run at home.',
                errorText: widget.error,
              ),
              onChanged: (_) => _edited = true,
              onSubmitted: _save,
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: () => _save(_address.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }
}
