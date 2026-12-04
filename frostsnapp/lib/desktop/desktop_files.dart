import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/global.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/src/rust/api/open_request.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_list_controller.dart';
import 'package:frostsnap/wallet_more.dart';
import 'package:frostsnap/wallet_tx_details.dart';

/// Carries what the native runner is asked to open: files dropped on the window, and files and
/// `bitcoin:` links the system opens with the app. The runner holds them until the app says
/// it's ready, so one that launched the app isn't lost.
const desktopFilesChannel = MethodChannel('frostsnap/desktop_files');

/// The arguments the app started with. Windows and Linux pass a file or link opened with the
/// app this way.
List<String> launchArguments = const [];

/// Larger than any PSBT or transaction a wallet makes, so a bigger file is never read whole.
const maxOpenedFileBytes = 16 * 1024 * 1024;

/// Something the app was asked to open.
sealed class OpenRequest {
  const OpenRequest();

  /// What [item], a path or link from the runner or the command line, asks for. Only the
  /// `bitcoin:` scheme is looked at, to tell a link from a file. Options such as `--data-dir`
  /// ask for nothing.
  ///
  /// A Linux desktop entry hands over a file as a `file://` URI, which names the same path.
  static OpenRequest? of(String item) {
    final lower = item.toLowerCase();
    if (lower.startsWith('bitcoin:')) return OpenLink(item);
    if (lower.startsWith('file://')) {
      final path = _pathOf(item);
      return path == null ? null : OpenFile(path);
    }
    if (item.isEmpty || item.startsWith('-')) return null;
    return OpenFile(item);
  }
}

/// The local path a `file://` URI names, or null for one that names none. A file on another
/// host is never one: on Windows its path would reach out to that host when read.
String? _pathOf(String fileUri) {
  try {
    final uri = Uri.parse(fileUri);
    final host = uri.host.toLowerCase();
    if (host.isNotEmpty && host != 'localhost') return null;
    final path = uri.replace(host: '').toFilePath();
    return path.contains('\u0000') ? null : path;
  } on FormatException {
    return null;
  } on UnsupportedError {
    return null;
  }
}

class OpenFile extends OpenRequest {
  final String path;

  const OpenFile(this.path);
}

class OpenLink extends OpenRequest {
  final String link;

  const OpenLink(this.link);
}

/// Opens, in the selected wallet, what the desktop app is asked to open, and shows where a
/// dragged file can be dropped. A request waits while a page or dialog is open over the home
/// screen, and opens once it closes.
class DesktopOpenTarget extends StatefulWidget {
  final WalletListController wallets;
  final Widget child;

  /// What a request does. Tests replace it.
  @visibleForTesting
  static OpenRequestHandler open = openRequest;

  const DesktopOpenTarget({
    super.key,
    required this.wallets,
    required this.child,
  });

  @override
  State<DesktopOpenTarget> createState() => _DesktopOpenTargetState();
}

/// Opens a request in a wallet, and says false when it has to wait: when [stillThere] turns
/// false while a file is read, because the wallet or the screen changed.
typedef OpenRequestHandler =
    Future<bool> Function(
      BuildContext context,
      WalletContext walletCtx,
      OpenRequest request,
      bool Function() stillThere,
    );

/// Each launch argument is opened once, however often the home screen is rebuilt.
bool _launchArgumentsTaken = false;

/// What the app was started with that asks for something: a link, a file URI, or the path of
/// a local file that exists. Anything else, such as the value of an option, asks for nothing.
/// After a `--`, as the desktop entries pass them, only what follows counts. With a link among
/// them, only links count: a link with a stray quote can split into more arguments, and those
/// must open nothing.
List<OpenRequest> launchRequests(List<String> arguments) {
  final requested = arguments.contains('--')
      ? arguments.skipWhile((argument) => argument != '--').skip(1)
      : arguments;
  final requests = [
    for (final argument in requested)
      if (OpenRequest.of(argument) case final request?)
        if (request is OpenLink || _isLocalFile(argument)) request,
  ];
  return requests.any((request) => request is OpenLink)
      ? requests.whereType<OpenLink>().toList()
      : requests;
}

/// Whether [argument] names a regular file on this computer. A path to another computer, such
/// as `\\host\share`, would reach out to it just to look.
bool _isLocalFile(String argument) {
  if (argument.toLowerCase().startsWith('file://')) return true;
  if (argument.startsWith(r'\\') || argument.startsWith('//')) return false;
  try {
    return FileSystemEntity.typeSync(argument) == FileSystemEntityType.file;
  } on Object {
    return false;
  }
}

class _DesktopOpenTargetState extends State<DesktopOpenTarget> {
  final _queue = Queue<OpenRequest>();
  bool _dragging = false;
  bool _opening = false;

  @override
  void initState() {
    super.initState();
    if (!_launchArgumentsTaken) {
      _launchArgumentsTaken = true;
      _queue.addAll(launchRequests(launchArguments));
    }
    desktopFilesChannel.setMethodCallHandler(_onCall);
    widget.wallets.addListener(_openNext);
    unawaited(_sayReady());
  }

  @override
  void dispose() {
    widget.wallets.removeListener(_openNext);
    desktopFilesChannel.setMethodCallHandler(null);
    super.dispose();
  }

  /// A runner without the channel, as in a test, has nothing to hold back.
  Future<void> _sayReady() async {
    try {
      await desktopFilesChannel.invokeMethod<void>('ready');
    } on MissingPluginException {
      return;
    }
  }

  Future<void> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'open':
        final items = (call.arguments as List).cast<String>();
        _queue.addAll(items.map(OpenRequest.of).nonNulls);
        _setDragging(false);
        _openNext();
      case 'dragEntered':
        _setDragging(true);
      case 'dragExited':
        _setDragging(false);
    }
  }

  void _setDragging(bool dragging) {
    if (mounted && dragging != _dragging) {
      setState(() => _dragging = dragging);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The home screen is back on top: a request held while something covered it can open,
    // once this build is over.
    WidgetsBinding.instance.addPostFrameCallback((_) => _openNext());
  }

  bool get _idle => ModalRoute.of(context)?.isCurrent ?? true;

  /// Opens the next request once the wallets are known and nothing covers the home screen.
  void _openNext() {
    if (!mounted || _opening || _queue.isEmpty) return;
    if (!widget.wallets.gotInitialData || !_idle) return;
    final request = _queue.removeFirst();
    final walletCtx = _selectedWallet();
    if (walletCtx == null) {
      showErrorSnackbar(context, _noWalletMessage(request));
      _openNext();
      return;
    }
    _opening = true;
    bool stillThere() =>
        mounted && _idle && _selectedWallet()?.keyId == walletCtx.keyId;
    DesktopOpenTarget.open(context, walletCtx, request, stillThere)
        .then((opened) {
          // It opens again in the wallet on screen, once nothing covers it.
          if (!opened) _queue.addFirst(request);
        })
        .whenComplete(() {
          _opening = false;
          // Opening may have shown a page, and then the rest wait for it to close.
          WidgetsBinding.instance.addPostFrameCallback((_) => _openNext());
        });
  }

  WalletContext? _selectedWallet() => switch (widget.wallets.selected) {
    WalletItemKey item => SuperWalletContext.of(
      context,
    )?.walletContext(item.frostKey.keyId()),
    _ => null,
  };

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      widget.child,
      if (_dragging && _idle) const Positioned.fill(child: _DropHint()),
    ],
  );
}

String _noWalletMessage(OpenRequest request) => switch (request) {
  OpenFile() => 'Pick a wallet, then open the file again.',
  OpenLink() => 'Pick a wallet, then open the payment link again.',
};

/// Opens [request] in [walletCtx]: a PSBT in Sign PSBT, a transaction in its details, and a
/// link in Send. What a file holds is decided in Rust, from its bytes.
Future<bool> openRequest(
  BuildContext context,
  WalletContext walletCtx,
  OpenRequest request,
  bool Function() stillThere,
) async {
  switch (request) {
    case OpenLink(:final link):
      await showPickOutgoingTxDialog(context, walletCtx, link: link);
      return true;
    case OpenFile(:final path):
      return _openFile(context, walletCtx, path, stillThere);
  }
}

/// Why a file couldn't be read, or its bytes, read no further than [maxOpenedFileBytes]
/// whatever the file claims. Only a regular file is read: a pipe could wait forever.
Future<(Uint8List?, String?)> readOpenedFileBytes(String path) async {
  try {
    if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
      return (null, 'This isn\'t a file Frostsnap can open.');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in File(path).openRead(0, maxOpenedFileBytes + 1)) {
      bytes.add(chunk);
    }
    if (bytes.length > maxOpenedFileBytes) {
      return (null, 'This file is too large to be a PSBT or a transaction.');
    }
    return (bytes.takeBytes(), null);
  } on FileSystemException catch (e) {
    return (null, 'The file couldn\'t be read. ${e.message}.');
  } on ArgumentError {
    return (null, 'This isn\'t a file Frostsnap can open.');
  }
}

Future<bool> _openFile(
  BuildContext context,
  WalletContext walletCtx,
  String path,
  bool Function() stillThere,
) async {
  final (bytes, error) = await readOpenedFileBytes(path);
  if (!context.mounted) return true;
  // The user can switch wallets or open a page while the file is read.
  if (!stillThere()) return false;
  if (bytes == null) {
    showErrorSnackbar(context, error!);
    return true;
  }
  switch (readOpenedFile(bytes: bytes)) {
    case OpenedFile_Psbt():
      await showLoadPsbt(context, walletCtx, psbtBytes: bytes);
    case OpenedFile_Transaction(:final txid):
      await _showTransaction(context, walletCtx, txid);
    case OpenedFile_Unknown():
      showErrorSnackbar(
        context,
        'This file isn\'t a PSBT or a transaction Frostsnap can read.',
      );
  }
  return true;
}

/// Shows a transaction of the wallet's own, found by its txid: one still being signed or
/// broadcast, or one in its history.
Future<void> _showTransaction(
  BuildContext context,
  WalletContext walletCtx,
  String txid,
) async {
  final unbroadcast = coord
      .unbroadcastedTxs(
        sWallet: walletCtx.superWallet,
        masterAppkey: walletCtx.masterAppkey,
      )
      .where((unbroadcast) => unbroadcast.tx.txid == txid)
      .firstOrNull;
  if (unbroadcast != null) {
    await showUnbroadcastedTxDetails(context, walletCtx, unbroadcast);
    return;
  }
  final tx = walletCtx.superWallet
      .txState(masterAppkey: walletCtx.masterAppkey)
      .txs
      .where((tx) => tx.txid == txid)
      .firstOrNull;
  if (tx == null) {
    showErrorSnackbar(context, 'This transaction isn\'t in this wallet.');
    return;
  }
  await showTxDetails(
    context,
    walletCtx,
    TxDetailsModel(tx: tx, now: DateTime.now()),
  );
}

/// Covers the window while a file is dragged over it, saying what a drop does.
class _DropHint extends StatelessWidget {
  const _DropHint();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return IgnorePointer(
      child: ColoredBox(
        color: scheme.surface.withValues(alpha: 0.88),
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: scheme.primary, width: 2),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                Icon(Icons.file_open_rounded, size: 40, color: scheme.primary),
                Text(
                  'Drop a PSBT or a transaction',
                  style: theme.textTheme.titleMedium,
                ),
                Text(
                  'It opens in the wallet on screen.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
