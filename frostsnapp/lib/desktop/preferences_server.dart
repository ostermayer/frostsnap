import 'package:flutter/material.dart';
import 'package:frostsnap/bitcoin_network_ext.dart';
import 'package:frostsnap/desktop/preferences_explorer.dart';
import 'package:frostsnap/desktop/preferences_sections.dart';
import 'package:frostsnap/desktop/preferences_window.dart';
import 'package:frostsnap/electrum_server_settings.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';
import 'package:rxdart/rxdart.dart';

/// The Server section: each network's primary and backup Electrum servers,
/// how each connection is protected, and its block explorer. Test networks
/// show only in developer mode, as on the phone.
class ServerPreferences extends StatefulWidget {
  const ServerPreferences({super.key});

  @override
  State<ServerPreferences> createState() => _ServerPreferencesState();
}

class _ServerPreferencesState extends State<ServerPreferences> {
  late final SettingsContext _settings = SettingsContext.of(context)!;

  /// The networks to show. Made once, and started from the latest values, so
  /// the section never opens empty for a frame.
  late final _shown = Rx.combineLatest2(
    _settings.electrumSettings,
    _settings.developerSettings,
    _networksShown,
  );

  static List<ElectrumServer> _networksShown(
    ElectrumSettings electrum,
    DeveloperSettings developer,
  ) => [
    for (final server in electrum.electrumServers)
      if (developer.developerMode || server.network.isMainnet()) server,
  ];

  List<ElectrumServer>? get _initial {
    final electrum = _settings.electrumSettings.valueOrNull;
    final developer = _settings.developerSettings.valueOrNull;
    if (electrum == null || developer == null) return null;
    return _networksShown(electrum, developer);
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<ElectrumServer>>(
      stream: _shown,
      initialData: _initial,
      builder: (context, snap) => PreferencesPage(
        title: PreferencesSection.server.label,
        children: [
          Text(
            'The wallet learns about its transactions from an Electrum '
            'server. When the primary server doesn\'t answer, the app '
            'switches to the backup server.',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          for (final server in snap.data ?? const <ElectrumServer>[])
            _NetworkServers(key: ValueKey(server.network), server: server),
        ],
      ),
    );
  }
}

class _NetworkServers extends StatefulWidget {
  final ElectrumServer server;

  const _NetworkServers({super.key, required this.server});

  @override
  State<_NetworkServers> createState() => _NetworkServersState();
}

class _NetworkServersState extends State<_NetworkServers> {
  /// Goes up each time a certificate may have been trusted. A pin covers
  /// every port on its host, so both servers read their trust again.
  var _trustRevision = 0;

  void _trustMayHaveChanged() {
    if (mounted) setState(() => _trustRevision++);
  }

  /// The switches and the order of the servers the user set last, while
  /// the writes are on the way. The stored state only catches up once a
  /// write lands, so a quick second flip or swap builds on the first, and
  /// off then on ends on.
  ElectrumEnabled? _requestedEnabled;
  (String, String)? _requestedOrder;
  var _writes = 0;

  ElectrumEnabled get _enabled => _requestedEnabled ?? widget.server.enabled;

  (String, String) get _order =>
      _requestedOrder ?? (widget.server.url, widget.server.backupUrl);

  Future<void> _write(
    VoidCallback request,
    Future<void> Function(SettingsContext) write,
  ) async {
    final settings = SettingsContext.of(context)!;
    setState(() {
      request();
      _writes++;
    });
    try {
      await write(settings);
    } catch (e) {
      if (mounted) {
        showErrorSnackbar(
          context,
          // Rust's error text goes on a line of its own, apart from the
          // sentence.
          'Frostsnap couldn\'t save the change.\n'
          '${displayExceptionMessage(e)}',
        );
      }
    } finally {
      _writes--;
      if (mounted && _writes == 0) _dropRequestsAfterNextFrame();
    }
  }

  /// The stored settings reach [widget] on the next frame, so the requests
  /// stay until that frame is drawn. A tap before then still builds on them.
  void _dropRequestsAfterNextFrame() {
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _writes > 0) return;
      setState(() {
        _requestedEnabled = null;
        _requestedOrder = null;
      });
    });
  }

  Future<void> _enable(ElectrumEnabled enabled) => _write(
    () => _requestedEnabled = enabled,
    (settings) => settings.setElectrumEnabled(widget.server.network, enabled),
  );

  Future<void> _swap() {
    final (primary, backup) = _order;
    return _write(
      () => _requestedOrder = (backup, primary),
      (settings) => settings.setElectrumServers(
        widget.server.network,
        primary: backup,
        backup: primary,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final server = widget.server;
    final settings = SettingsContext.of(context)!;
    final network = server.network;
    final enabled = _enabled;
    final (primaryUrl, backupUrl) = _order;
    final primaryOn = enabled != ElectrumEnabled.none;
    final backupOn = enabled == ElectrumEnabled.all;

    return StreamBuilder<ChainStatus>(
      stream: settings.chainStatusStream(network),
      builder: (context, status) => PreferenceGroup(
        title: network.displayName,
        children: [
          ServerSlot(
            network: network,
            url: primaryUrl,
            trustRevision: _trustRevision,
            onTrustMayHaveChanged: _trustMayHaveChanged,
            isBackup: false,
            enabled: primaryOn,
            status: serverStatus(status.data, isBackup: false),
            onEnabledChanged: (on) => _enable(
              on ? ElectrumEnabled.primaryOnly : ElectrumEnabled.none,
            ),
          ),
          const Divider(height: 1),
          ServerSlot(
            network: network,
            url: backupUrl,
            trustRevision: _trustRevision,
            onTrustMayHaveChanged: _trustMayHaveChanged,
            isBackup: true,
            enabled: backupOn,
            status: serverStatus(status.data, isBackup: true),
            // The backup only stands in for a primary that's on.
            onEnabledChanged: primaryOn
                ? (on) => _enable(
                    on ? ElectrumEnabled.all : ElectrumEnabled.primaryOnly,
                  )
                : null,
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: TextButton.icon(
                icon: const Icon(Icons.swap_vert),
                label: const Text('Swap primary and backup'),
                onPressed: _swap,
              ),
            ),
          ),
          const Divider(height: 1),
          ExplorerPreference(key: ValueKey(network), network: network),
        ],
      ),
    );
  }
}

/// One server, primary or backup: its address and state, how the
/// connection is protected, a switch, and buttons to test or change it.
class ServerSlot extends StatefulWidget {
  final BitcoinNetwork network;
  final String url;

  /// When it changes, the slot reads its trust again and drops its last
  /// test, which may describe a certificate that's trusted by now.
  final int trustRevision;
  final VoidCallback onTrustMayHaveChanged;
  final bool isBackup;
  final bool enabled;
  final ChainStatusState? status;
  final ValueChanged<bool>? onEnabledChanged;

  const ServerSlot({
    super.key,
    required this.network,
    required this.url,
    required this.trustRevision,
    required this.onTrustMayHaveChanged,
    required this.isBackup,
    required this.enabled,
    required this.status,
    required this.onEnabledChanged,
  });

  @override
  State<ServerSlot> createState() => _ServerSlotState();
}

class _ServerSlotState extends State<ServerSlot> {
  late Future<ServerTrust> _trust = _readTrust();

  /// The last test's outcome, while it still describes [ServerSlot.url].
  Future<ConnectionResult>? _test;

  /// A test is still connecting. Each one holds a worker until it's done,
  /// so the button waits for the outcome.
  bool _testing = false;

  Future<ServerTrust> _readTrust() => SettingsContext.of(
    context,
  )!.serverCheck.trust(network: widget.network, url: widget.url);

  @override
  void didUpdateWidget(ServerSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.network != widget.network ||
        oldWidget.url != widget.url ||
        oldWidget.trustRevision != widget.trustRevision) {
      _trust = _readTrust();
      _test = null;
      _testing = false;
    }
  }

  void _runTest() {
    final test = SettingsContext.of(
      context,
    )!.serverCheck.test(network: widget.network, url: widget.url);
    setState(() {
      _test = test;
      _testing = true;
    });
    test.whenComplete(() {
      // Only the latest test frees the button, not one a newer test or a
      // new address replaced.
      if (mounted && identical(_test, test)) {
        setState(() => _testing = false);
      }
    }).ignore();
  }

  Future<void> _change() async {
    await showDialog<void>(
      context: context,
      builder: (context) => EditServerDialog(
        network: widget.network,
        initialUrl: widget.url,
        isBackup: widget.isBackup,
        publicServers: publicElectrumServers(network: widget.network),
      ),
    );
    // Trusting a certificate there changes the trust, even for the same url,
    // and for the other server too when it's on the same host.
    widget.onTrustMayHaveChanged();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // One node for screen readers, so the switch says which server it
          // turns on or off.
          MergeSemantics(
            child: Row(
              children: [
                _StatusDot(status: widget.status, enabled: widget.enabled),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    widget.isBackup ? 'Backup server' : 'Primary server',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                Switch(
                  value: widget.enabled,
                  onChanged: widget.onEnabledChanged,
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(widget.url, style: monospaceTextStyle),
                const SizedBox(height: 4),
                FutureBuilder(
                  // Keyed so a new address never shows the old one's trust
                  // while its own loads.
                  key: ValueKey((widget.url, widget.trustRevision)),
                  future: _trust,
                  builder: (context, snap) => snap.hasError
                      ? Text(
                          'Frostsnap couldn\'t read how this connection is '
                          'protected.',
                          style: muted,
                        )
                      : ServerTrustText(trust: snap.data, style: muted),
                ),
                if (_test case final test?)
                  FutureBuilder(
                    future: test,
                    builder: (context, snap) =>
                        _TestOutcome(network: widget.network, outcome: snap),
                  ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: _testing ? null : _runTest,
                      child: const Text('Test connection'),
                    ),
                    TextButton(
                      onPressed: _change,
                      child: const Text('Change…'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  final ChainStatusState? status;
  final bool enabled;

  const _StatusDot({required this.status, required this.enabled});

  @override
  Widget build(BuildContext context) {
    final label = !enabled
        ? 'Off'
        : switch (status) {
            ChainStatusState.connected => 'Connected',
            ChainStatusState.connecting => 'Connecting',
            ChainStatusState.disconnected => 'Disconnected',
            ChainStatusState.idle || null => 'Not in use',
          };
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        child: Container(
          width: 12,
          height: 12,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: serverStatusColor(
              Theme.of(context),
              status,
              enabled: enabled,
            ),
          ),
        ),
      ),
    );
  }
}

/// How a connection to a server is protected, in a sentence or two.
class ServerTrustText extends StatelessWidget {
  final ServerTrust? trust;
  final TextStyle? style;

  const ServerTrustText({super.key, required this.trust, this.style});

  @override
  Widget build(BuildContext context) {
    final text = switch (trust) {
      null => '',
      ServerTrust_Unencrypted() =>
        'This connection isn\'t encrypted. Your network can see what the '
            'wallet asks this server.',
      ServerTrust_Unsupported() =>
        'Frostsnap can\'t connect to an address of this kind.',
      ServerTrust_PublicAuthorities() =>
        'This connection is encrypted. Frostsnap checks the certificate '
            'against the public certificate authorities and asks before '
            'trusting any other certificate.',
      ServerTrust_TrustedOnFirstUse(:final trustedSince) =>
        'This connection is encrypted, and Frostsnap accepts only the '
            'certificate pinned on ${_date(context, trustedSince)}.',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(text, style: style),
        if (trust case ServerTrust_TrustedOnFirstUse(:final fingerprint))
          SelectableText(
            'SHA-256 ${formatFingerprint(fingerprint)}',
            style: monospaceTextStyle.copyWith(
              fontSize: 11,
              color: style?.color,
            ),
          ),
      ],
    );
  }
}

String _date(BuildContext context, int unixSeconds) => MaterialLocalizations.of(
  context,
).formatFullDate(DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000));

/// `ab12…` as `AB:12:…`, the way certificate viewers show a fingerprint.
String formatFingerprint(String hex) => [
  for (var i = 0; i + 1 < hex.length; i += 2)
    hex.substring(i, i + 2).toUpperCase(),
].join(':');

class _TestOutcome extends StatelessWidget {
  final BitcoinNetwork network;
  final AsyncSnapshot<ConnectionResult> outcome;

  const _TestOutcome({required this.network, required this.outcome});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // A failure's error text comes from Rust as it is, so it shows on its
    // own line under a sentence of the app's.
    final detail = switch (outcome) {
      AsyncSnapshot(:final error?) => displayExceptionMessage(error),
      AsyncSnapshot(data: ConnectionResult_Failed(:final field0)) => field0,
      _ => null,
    };
    final (icon, color, text) = switch (outcome) {
      AsyncSnapshot(connectionState: ConnectionState.waiting) => (
        null,
        theme.colorScheme.onSurfaceVariant,
        'Frostsnap is testing the server…',
      ),
      AsyncSnapshot(:final error?) => (
        Icons.error_outline,
        theme.colorScheme.error,
        'The test failed with this error.',
      ),
      AsyncSnapshot(data: ConnectionResult_Success()) => (
        Icons.check_circle_outline,
        theme.colorScheme.primary,
        'The server answered on ${network.displayName}.',
      ),
      AsyncSnapshot(
        data: ConnectionResult_CertificatePromptNeeded(:final field0),
      ) =>
        (
          Icons.gpp_maybe_outlined,
          theme.colorScheme.tertiary,
          field0.isChanged
              ? 'The server\'s certificate changed since you first trusted '
                    'the server. Use Change… to review the new certificate.'
              : 'The server\'s certificate isn\'t trusted yet. Use Change… '
                    'to review the certificate.',
        ),
      AsyncSnapshot(data: ConnectionResult_Failed(:final field0)) => (
        Icons.error_outline,
        theme.colorScheme.error,
        'The test failed with this error.',
      ),
      _ => (null, theme.colorScheme.onSurfaceVariant, ''),
    };
    if (text.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (icon == null)
              const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(icon, size: 16, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    text,
                    style: theme.textTheme.bodySmall?.copyWith(color: color),
                  ),
                  if (detail case final detail?)
                    SelectableText(
                      detail,
                      style: monospaceTextStyle.copyWith(
                        fontSize: 11,
                        color: color,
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
