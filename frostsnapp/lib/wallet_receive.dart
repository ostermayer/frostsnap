import 'dart:async';
import 'dart:collection';
import 'dart:ui';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:frostsnap/contexts.dart';
import 'package:frostsnap/copy_feedback.dart';
import 'package:frostsnap/device_action_fullscreen_dialog.dart';
import 'package:frostsnap/src/rust/api.dart';
import 'package:frostsnap/src/rust/api/super_wallet.dart';
import 'package:frostsnap/theme.dart';
import 'package:frostsnap/wallet.dart';
import 'package:frostsnap/wallet_tx_details.dart';
import 'package:glowy_borders/glowy_borders.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';

import 'global.dart';

class AddressList extends StatefulWidget {
  final ScrollController? scrollController;
  final bool showUsed;
  final Function(BuildContext, AddressInfo) onTap;
  final int? scrollToDerivationIndex;

  const AddressList({
    super.key,
    required this.onTap,
    this.showUsed = false,
    this.scrollToDerivationIndex,
    this.scrollController,
  });

  @override
  State<AddressList> createState() => _AddressListState();
}

class _AddressListState extends State<AddressList> {
  List<AddressInfo> _addresses = [];
  List<AddressInfo> get addresses => _addresses;

  final _firstAddrKey = GlobalKey();
  late final ScrollController? _scrollController;
  ScrollController get scrollController =>
      widget.scrollController ?? _scrollController!;

  void update(BuildContext context, {void Function()? andSetState}) async {
    final walletCtx = WalletContext.of(context);
    if (walletCtx != null) {
      if (mounted) {
        setState(() {
          _addresses = walletCtx.wallet.addressesState();
          if (andSetState != null) andSetState();
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _scrollController = widget.scrollController == null
        ? ScrollController()
        : null;

    update(context);

    // Scroll to the given derivation index (if requested).
    final startIndex = widget.scrollToDerivationIndex;
    if (startIndex != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        late final double addrItemHeight;
        final addrItemCtx = _firstAddrKey.currentContext;
        if (addrItemCtx != null) {
          final render = addrItemCtx.findRenderObject() as RenderBox;
          addrItemHeight = render.size.height;
        } else {
          addrItemHeight = 0;
        }
        final targetIndex =
            addresses.indexed
                .firstWhereOrNull((ia) => ia.$2.index == startIndex)
                ?.$1 ??
            0;
        final targetOffset =
            scrollController.offset + targetIndex * addrItemHeight;
        scrollController.animateTo(
          targetOffset,
          duration: Durations.long4,
          curve: Curves.easeInOutCubicEmphasized,
        );
      });
    }
  }

  @override
  dispose() {
    if (_scrollController != null) _scrollController.dispose();
    super.dispose();
  }

  Widget buildAddressItem(BuildContext context, AddressInfo addr, {Key? key}) {
    final theme = Theme.of(context);
    final usedTag = Card.outlined(
      color: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
        child: Text('Used', style: TextStyle(color: theme.colorScheme.error)),
      ),
    );

    return ListTile(
      key: key,
      onTap: () {
        Navigator.pop(context);
        widget.onTap(context, addr);
      },
      tileColor:
          widget.scrollToDerivationIndex != null &&
              widget.scrollToDerivationIndex == addr.index
          ? theme.colorScheme.surfaceContainerHighest
          : null,
      leading: Text(
        '#${addr.index}',
        style: theme.textTheme.labelLarge?.copyWith(
          decoration: addr.used ? TextDecoration.lineThrough : null,
          color: theme.colorScheme.primary,
          decorationThickness: addr.used ? 3.0 : null,
          fontFamily: monospaceTextStyle.fontFamily,
        ),
      ),
      title: Text(
        spacedHex(addr.address.toString()),
        style: monospaceTextStyle.copyWith(
          color: addr.used ? theme.colorScheme.onSurfaceVariant : null,
        ),
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [if (addr.used) usedTag, Icon(Icons.chevron_right_rounded)],
      ),
      contentPadding: EdgeInsets.symmetric(horizontal: 20),
    );
  }

  @override
  Widget build(BuildContext context) {
    var first = true;
    return CustomScrollView(
      controller: scrollController,
      shrinkWrap: true,
      physics: ClampingScrollPhysics(),
      slivers: [
        SliverSafeArea(
          sliver: SliverPadding(
            padding: const EdgeInsets.symmetric(vertical: 8.0),
            sliver: SliverList.list(
              children: addresses
                  .map(
                    (addr) => buildAddressItem(
                      context,
                      addr,
                      key: () {
                        if (first) {
                          first = false;
                          return _firstAddrKey;
                        } else {
                          return null;
                        }
                      }(),
                    ),
                  )
                  .toList(),
            ),
          ),
        ),
      ],
    );
  }
}

enum ReceivePageFocus { share, verify, awaitTx }

class ReceivePage extends StatefulWidget {
  final ScrollController? scrollController;
  final Wallet wallet;
  final Stream<TxState> txStream;

  /// An address to show read-only, or null to offer a new receive address.
  final AddressInfo? address;

  const ReceivePage({
    super.key,
    this.scrollController,
    required this.wallet,
    required this.txStream,
    this.address,
  });

  @override
  State<ReceivePage> createState() => _ReceiverPageState();
}

class _ReceiverPageState extends State<ReceivePage> {
  late final StreamSubscription txStreamSub;
  List<Transaction> allTxs = [];

  StreamSubscription<VerifyAddressProtocolState>? _verifyStreamSub;
  FullscreenActionDialogController? _fullscreenDialogController;
  bool verificationSuccess = false;

  ReceivePageFocus _focus = ReceivePageFocus.share;
  bool _copyJustHit = false;
  Timer? _copyRevertTimer;
  ReceivePageFocus get focus => _focus;
  set focus(ReceivePageFocus v) {
    // The device only ever derives the receive keychain from the index we send.
    if (v == ReceivePageFocus.verify && isChange) v = ReceivePageFocus.awaitTx;
    if (v == _focus || _address == null) return;
    if (v == ReceivePageFocus.verify) {
      // The device shows the address, so this page's own is handed out first, and not at all
      // once something has taken it. An old one from the list or lookup is never handed out
      // here, so it is verified as it is.
      if (_isOwn && _ensureShared() == null) return;
      _verifyStreamSub?.cancel();
      final targetDevices = widget.wallet
          .frostKey()!
          .accessStructures()
          .expand((as) => as.devices())
          .toSet();
      _fullscreenDialogController = _buildVerifyDialogController(targetDevices);
      // The protocol runs on the coordinator's background thread the moment
      // `verifyAddress` is called — the subscription isn't needed to keep it
      // alive, and cancellation goes through `coord.cancelProtocol()` below.
      // We still `.listen` so the stream is drained for logging/debug; the
      // emitted state (`targetDevices`, `connectedDevices`) duplicates info
      // we already derive synchronously, so we discard it.
      _verifyStreamSub = coord
          .verifyAddress(
            keyId: widget.wallet.keyId(),
            addressIndex: _address!.index,
          )
          .listen((_) {});

      setState(() {
        _focus = v;
      });
      return;
    }
    _fullscreenDialogController?.dispose();
    _fullscreenDialogController = null;
    if (_verifyStreamSub != null) coord.cancelProtocol();
    _verifyStreamSub?.cancel();
    _verifyStreamSub = null;
    setState(() {
      _focus = v;
    });
  }

  FullscreenActionDialogController _buildVerifyDialogController(
    Iterable<DeviceId> devices,
  ) {
    return FullscreenActionDialogController(
      context: context,
      devices: devices,
      title: 'Verify address on device',
      body: _dialogBodyBuilder,
      actionButtons: [
        OutlinedButton(
          child: Text('Cancel'),
          onPressed: () {
            verificationSuccess = false;
            _fullscreenDialogController?.enabled = false;
          },
        ),
        OutlinedButton(
          onPressed: () {
            verificationSuccess = true;
            _fullscreenDialogController?.enabled = false;
          },
          child: Text('Sender has correct address'),
        ),
      ],
      onDismissed: () {
        if (verificationSuccess) {
          focus = ReceivePageFocus.awaitTx;
        } else {
          focus = ReceivePageFocus.share;
        }
        verificationSuccess = false;
      },
    );
  }

  bool get isChange => _address?.external == false;
  bool get isRevealed => _address?.revealed ?? false;
  bool get isUsed => _address?.used ?? false;
  bool get isTaken => _address?.taken ?? false;

  AddressInfo? _address;
  bool get isReady => _address != null;
  Wallet get wallet => widget.wallet;

  /// The receive index this page revealed to hand out. Frostsnap gives each address to one
  /// payer, so only this one gets Copy and QR, and only until it is paid.
  int? _sharedIndex;

  /// [_address] is the next receive address, held but not handed out: its text stays hidden,
  /// and the first Copy, QR Code, Show address or Verify hands it out. An address nobody saw
  /// is never used up.
  bool _hidden = false;
  Object? _shareError;

  /// Why the address in an open QR dialog must not be scanned, or null while it may be.
  ValueNotifier<String?>? _qrRefusal;

  /// Why [_address] must not be handed out, or null while it may be.
  String? get _takenNote => isUsed ? paidNote : (isTaken ? takenNote : null);

  /// Whether any receive address has been handed out, so the address list has something to
  /// show.
  bool _anyRevealed = false;

  void _readAnyRevealed() {
    _anyRevealed = wallet.getAddressInfo(0)?.revealed ?? false;
  }

  /// Whether [_address] is the one this page holds to hand out, rather than an old one.
  bool get _isOwn => _hidden || _address?.index == _sharedIndex;

  bool get isShareable =>
      !isChange && !isUsed && !isTaken && _address != null && _isOwn;

  /// Hold the next receive address, hidden, without handing it out.
  void _peekNewAddress() {
    try {
      _address = wallet.peekNextAddress();
      _hidden = true;
      _shareError = null;
    } catch (e) {
      _shareError = e;
    }
  }

  /// The address to share: the one this page holds, handed out now if it is still hidden.
  /// Another screen may have handed out the held one meanwhile, so the wallet's answer is the
  /// one shown and shared. Null when that failed, or when the address is no longer shareable;
  /// the page says why.
  AddressInfo? _ensureShared() {
    if (!_hidden) {
      // A payment or a signing session may have taken it without this page hearing, so the
      // wallet is asked again at the moment of sharing.
      final index = _address?.index;
      final latest = index == null || isChange
          ? null
          : wallet.getAddressInfo(index);
      if (latest != null) setState(() => _address = latest);
      return isShareable ? _address : null;
    }
    try {
      final shared = wallet.shareNextAddress();
      setState(() {
        _address = shared;
        _sharedIndex = shared.index;
        _hidden = false;
        _shareError = null;
        _anyRevealed = true;
      });
      return shared;
    } catch (e) {
      setState(() => _shareError = e);
      return null;
    }
  }

  void _newAddress() {
    setState(_peekNewAddress);
    if (_shareError != null) return;
    // Through the setter, so a verification still running for the old address stops.
    focus = ReceivePageFocus.share;
  }

  String get _shareErrorText =>
      "Couldn't get a new address. ${displayExceptionMessage(_shareError ?? '')}";

  static const paidNote =
      'This address received a payment. Frostsnap uses each address once.';
  static const takenNote =
      'Another transaction pays this address. Frostsnap uses each address once.';

  static const tilePadding = EdgeInsets.symmetric(horizontal: 16);
  static const tileShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(28)),
  );
  static const sectionPadding = EdgeInsets.fromLTRB(16, 0, 16, 16);
  static const sectionHideDuration = Durations.medium4;
  static const sectionHideCurve = Curves.easeInOutCubicEmphasized;

  QrImage addressQrImage(AddressInfo address) {
    final qrCode = QrCode.fromData(
      // the BIP recommends uppercasing the the string before going into the QR
      // so it can pack it more efficiently but it doesn't seem to make too much
      // difference.
      data: address.address.bip21Uri(),
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
    return QrImage(qrCode);
  }

  @override
  void initState() {
    super.initState();

    if (widget.address case final address?) {
      _address = address;
    } else {
      _peekNewAddress();
    }
    _readAnyRevealed();

    txStreamSub = widget.txStream.listen((txState) {
      if (context.mounted) {
        AddressInfo? addr;
        if (_hidden) {
          // Nobody has seen it, so follow the wallet quietly if a payment or another screen
          // used it up.
          try {
            addr = wallet.peekNextAddress();
          } catch (_) {}
        } else {
          // `getAddressInfo` is receive-only, so it would swap in the wrong address.
          final index = isChange ? null : _address?.index;
          if (index != null) {
            addr = wallet.getAddressInfo(index);
          }
        }
        final wasTaken = isTaken;
        setState(() {
          allTxs = txState.txs;
          if (addr != null) _address = addr;
          _readAnyRevealed();
        });
        _qrRefusal?.value = _takenNote;
        // The device would show the sender an address that has just been paid, or that a
        // transaction being signed pays.
        if (!wasTaken && isTaken && _focus == ReceivePageFocus.verify) {
          focus = ReceivePageFocus.share;
        }
      }
    });
  }

  @override
  void dispose() {
    if (_focus == ReceivePageFocus.verify) {
      coord.cancelProtocol();
    }
    _verifyStreamSub?.cancel();
    txStreamSub.cancel();
    _fullscreenDialogController?.dispose();
    _copyRevertTimer?.cancel();
    super.dispose();
  }

  void updateToIndex(int index, {ReceivePageFocus? next}) {
    final addr = wallet.getAddressInfo(index);
    if (!mounted) return;
    setState(() {
      _address = addr;
      _hidden = false;
    });
    // Through the setter, so a verification still running for the old address stops.
    if (next != null) focus = next;
  }

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      controller: widget.scrollController,
      shrinkWrap: true,
      physics: ClampingScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(child: buildShareCard(context)),
        SliverToBoxAdapter(child: buildVerifyCard(context)),
        SliverToBoxAdapter(child: activityCard(context)),
        SliverSafeArea(
          sliver: SliverPadding(padding: EdgeInsets.only(bottom: 4)),
        ),
      ],
    );
  }

  Widget buildShareCard(BuildContext context) {
    final isFocused = focus == ReceivePageFocus.share;
    final theme = Theme.of(context);

    final header = ListTile(
      shape: tileShape,
      contentPadding: tilePadding.copyWith(right: 8),
      title: Text(isShareable ? 'Share Address' : 'Address'),
      trailing: TextButton.icon(
        onPressed: _address == null || isChange || !_anyRevealed
            ? null
            : () => openAddressPicker(context, _address!),
        label: Text(
          '${isChange ? 'Change' : 'Address'} #${_address?.index}',
          style: monospaceTextStyle.copyWith(
            decoration: isUsed ? TextDecoration.lineThrough : null,
            decorationThickness: isUsed ? 3.0 : null,
          ),
        ),
        icon: Icon(Icons.arrow_drop_down_rounded),
      ),
      onTap: switch (focus) {
        ReceivePageFocus.share => null,
        _ => () => focus = ReceivePageFocus.share,
      },
    );
    final addressString = _address?.address.toString() ?? '';
    final addressText = Text(
      // Same shape as the address, none of its characters.
      spacedHex(_hidden ? '\u2022' * addressString.length : addressString),
      semanticsLabel: _hidden ? 'Address hidden' : null,
      style: theme.textTheme.labelLarge?.copyWith(
        fontFamily: monospaceTextStyle.fontFamily,
        color: theme.colorScheme.onSurfaceVariant,
      ),
      textAlign: TextAlign.start,
    );

    final cardBody = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_address != null)
          Padding(
            padding: tilePadding.copyWith(top: 20, bottom: _hidden ? 8 : 20),
            child: addressText,
          ),
        if (_hidden)
          Padding(
            padding: tilePadding,
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: _ensureShared,
                label: Text('Show address'),
                icon: Icon(Icons.visibility_rounded),
              ),
            ),
          ),
        // Said here as well as in the notice: a failure can leave an address on screen.
        if (_shareError != null && _address != null)
          Padding(
            padding: tilePadding.copyWith(top: 8),
            child: Text(
              _shareErrorText,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ),
        if (isShareable)
          buildShareButtons(context)
        else
          buildReadOnlyNotice(context),
      ],
    );
    final activeCard = Card.outlined(
      shape: cardShape(context),
      margin: sectionPadding,
      color: theme.colorScheme.surfaceContainerHigh,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [header, cardBody],
      ),
    );
    final inactiveCard = Card.outlined(
      shape: cardShape(context),
      // We cannot control the size of the `AnimatedGradientBorder` of the verify card.
      margin: focus == ReceivePageFocus.verify ? tilePadding : sectionPadding,
      color: theme.colorScheme.surfaceContainerLow,
      child: Column(mainAxisSize: MainAxisSize.min, children: [header]),
    );
    return AnimatedCrossFade(
      firstChild: activeCard,
      secondChild: inactiveCard,
      crossFadeState: isFocused
          ? CrossFadeState.showFirst
          : CrossFadeState.showSecond,
      duration: sectionHideDuration,
      sizeCurve: sectionHideCurve,
    );
  }

  /// Only for the address this page holds to hand out, while nothing has paid it.
  Widget buildShareButtons(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 12, horizontal: 20),
      child: Row(
        spacing: 12,
        children: [
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: _copyAddress,
              label: Text(_copyJustHit ? 'Copied' : 'Copy'),
              icon: Icon(
                _copyJustHit ? Icons.check_rounded : Icons.copy_rounded,
                color: _copyJustHit
                    ? Theme.of(context).colorScheme.primary
                    : null,
              ),
            ),
          ),
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: () {
                final address = _ensureShared();
                if (address != null) showAddressQr(context, address);
              },
              label: Text('QR Code'),
              icon: Icon(Icons.qr_code_2_rounded),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copyAddress() async {
    final address = _ensureShared();
    if (address == null) return;
    const beforeVerify = Duration(milliseconds: 300);
    // Outlasts beforeVerify + cross-fade to avoid mid-transition flip.
    const copyRevert = Duration(milliseconds: 800);
    setState(() => _copyJustHit = true);
    _copyRevertTimer?.cancel();
    _copyRevertTimer = Timer(copyRevert, () {
      if (mounted) {
        setState(() => _copyJustHit = false);
      }
    });
    await copyToClipboardQuietly(address.address.toString());
    await Future.delayed(beforeVerify);
    // The page may have moved to another address meanwhile; this verification was for the one
    // copied.
    if (!mounted || _hidden || _address?.index != address.index) return;
    focus = ReceivePageFocus.verify;
  }

  /// Takes the place of Copy and QR on an address this page may not hand out: why not, and the
  /// way to one it may.
  Widget buildReadOnlyNotice(BuildContext context) {
    final theme = Theme.of(context);
    final address = _address;
    final (String? status, String note) = switch (address) {
      null => (null, _shareErrorText),
      _ when isChange => (
        'Change address',
        'Frostsnap never shares change addresses.',
      ),
      _ when address.used && address.index == _sharedIndex => (
        'Used',
        paidNote,
      ),
      _ when address.taken && address.index == _sharedIndex => (
        'In use',
        takenNote,
      ),
      _ => (
        address.used ? 'Used' : 'Unused',
        'Frostsnap uses each address once. To receive, get a new address.',
      ),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          if (status != null)
            Text(
              status,
              style: theme.textTheme.titleSmall?.copyWith(
                color: isUsed ? theme.colorScheme.error : null,
              ),
            ),
          Text(
            note,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (!isChange)
            FilledButton.tonalIcon(
              onPressed: _newAddress,
              label: Text('New address'),
              icon: Icon(Icons.add_rounded),
            ),
        ],
      ),
    );
  }

  Widget buildVerifyCard(BuildContext context) {
    if (isChange) return const SizedBox.shrink();
    final isFocused = focus == ReceivePageFocus.verify;

    final theme = Theme.of(context);
    final activeCard = AnimatedGradientBorder(
      borderSize: 1,
      glowSize: 6,
      animationTime: 6,
      borderRadius: BorderRadius.circular(28),
      gradientColors: [
        theme.colorScheme.outlineVariant,
        theme.colorScheme.primary,
        theme.colorScheme.secondary,
        theme.colorScheme.tertiary,
      ],
      child: Card.filled(
        margin: EdgeInsets.zero,
        color: theme.colorScheme.surfaceContainerHigh,
        shape: cardShape(context),
        child: _verifyStreamSub == null
            ? null
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                    shape: tileShape,
                    title: Text('Verify Address'),
                    contentPadding: tilePadding,
                    minVerticalPadding: 16,
                  ),
                  Padding(
                    padding: sectionPadding.copyWith(top: 20, bottom: 36),
                    child: Text(
                      'Plug in a device to verify the address on a device screen.',
                      softWrap: true,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Padding(
                    padding: sectionPadding,
                    child: OutlinedButton(
                      onPressed: () => focus = ReceivePageFocus.awaitTx,
                      child: Text('Skip'),
                    ),
                  ),
                ],
              ),
      ),
    );
    final inactiveCard = Card.outlined(
      shape: cardShape(context),
      margin: sectionPadding,
      color: theme.colorScheme.surfaceContainerLow,
      child: ListTile(
        shape: tileShape,
        title: Text('Verify Address'),
        contentPadding: tilePadding,
        onTap: () => focus = ReceivePageFocus.verify,
      ),
    );
    return AnimatedSize(
      clipBehavior: Clip.none,
      alignment: AlignmentDirectional.topCenter,
      duration: sectionHideDuration,
      curve: sectionHideCurve,
      child: isFocused ? activeCard : inactiveCard,
    );
  }

  Widget activityCard(BuildContext context) {
    final fsCtx = FrostsnapContext.of(context)!;
    final thisAddr = _address?.address;
    final thisSpk = _address?.address.spk();
    final walletCtx = WalletContext.of(context)!;
    final isFocused = focus == ReceivePageFocus.awaitTx;
    final theme = Theme.of(context);
    final now = DateTime.now();

    final relevantTxs = allTxs.where((tx) {
      if (thisAddr == null || thisSpk == null) return false;
      final netSpent = (tx.sumInputsSpendingSpk(spk: thisSpk) ?? 0);
      final netReceived = tx.sumOutputsToSpk(spk: thisSpk);
      return (netSpent > 0 || netReceived > 0);
    }).toList();
    final txTiles = relevantTxs.map((tx) {
      final txDetails = TxDetailsModel(tx: tx, now: now);
      return TxSentOrReceivedTile(
        txDetails: txDetails,
        onTap: () => showBottomSheetOrDialog(
          context,
          title: Text('Transaction Details'),
          builder: (context, scrollController) => walletCtx.wrap(
            TxDetailsPage(
              scrollController: scrollController,
              txStates: walletCtx.txStream,
              txDetails: txDetails,
              psbtMan: fsCtx.psbtManager,
            ),
          ),
        ),
      );
    });
    final subtitle = Text(switch (relevantTxs.length) {
      1 => '1 transaction',
      _ => '${relevantTxs.length} transactions',
    });
    final header = ListTile(
      shape: tileShape,
      contentPadding: tilePadding,
      title: Text('Activity'),
      trailing: subtitle,
      onTap: isFocused ? null : () => focus = ReceivePageFocus.awaitTx,
    );
    final activeCard = Card.outlined(
      margin: sectionPadding,
      color: theme.colorScheme.surfaceContainerHigh,
      shape: cardShape(context),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          header,
          Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.start,
            children: [
              ...txTiles,
              if (relevantTxs.isEmpty)
                Padding(
                  padding: EdgeInsets.fromLTRB(24, 0, 24, 24),
                  child: AspectRatio(
                    aspectRatio: 4,
                    child: Center(
                      child: Text(
                        'Waiting for transactions...',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: theme.colorScheme.outline),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
    final inactiveCard = Card.outlined(
      margin: isFocused ? tilePadding : sectionPadding,
      color: theme.colorScheme.surfaceContainerLow,
      shape: cardShape(context),
      child: Column(mainAxisSize: MainAxisSize.min, children: [header]),
    );
    return AnimatedCrossFade(
      firstChild: activeCard,
      secondChild: inactiveCard,
      crossFadeState: isFocused
          ? CrossFadeState.showFirst
          : CrossFadeState.showSecond,
      duration: sectionHideDuration,
      sizeCurve: sectionHideCurve,
    );
  }

  void showAddressQr(BuildContext context, AddressInfo address) async {
    if (mounted) focus = ReceivePageFocus.share;
    final theme = Theme.of(context).copyWith(
      colorScheme: ColorScheme.fromSeed(
        brightness: Brightness.light,
        seedColor: seedColor,
      ),
    );
    final img = addressQrImage(address);
    final refusal = ValueNotifier(_takenNote);
    _qrRefusal = refusal;
    final isDone =
        await showDialog<bool>(
          context: context,
          barrierDismissible: true,
          builder: (context) {
            return Theme(
              data: theme,
              child: PopScope(
                canPop: false,
                child: Dialog(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: 580),
                    child: SingleChildScrollView(
                      padding: EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 28,
                        children: [
                          // A second payer must not scan an address that has been paid, or
                          // that a transaction being signed pays.
                          ValueListenableBuilder(
                            valueListenable: refusal,
                            builder: (context, note, _) => note != null
                                ? Text(
                                    note,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodyLarge,
                                  )
                                : AspectRatio(
                                    aspectRatio: 1,
                                    child: PrettyQrView(qrImage: img),
                                  ),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: Text('Done'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ) ??
        false;
    if (identical(_qrRefusal, refusal)) _qrRefusal = null;
    refusal.dispose();
    if (!isDone || !mounted || _hidden || _address?.index != address.index)
      return;
    if (!isTaken) focus = ReceivePageFocus.verify;
  }

  void openAddressPicker(BuildContext context, AddressInfo address) {
    final walletCtx = WalletContext.of(context)!;
    showBottomSheetOrDialog(
      context,
      title: Text('Receive Addresses'),
      builder: (context, scrollController) {
        return walletCtx.wrap(
          AddressList(
            onTap: (context, addr) =>
                updateToIndex(addr.index, next: ReceivePageFocus.share),
            showUsed: address.used,
            scrollToDerivationIndex: address.index,
            scrollController: scrollController,
          ),
        );
      },
    );
  }

  Widget _dialogBodyBuilder(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        const Text(
          "Check the address you have copied to give to the sender against the address shown on your device.\n\nFor full verification, check directly with the sender.",
          softWrap: true,
        ),
        if (_address != null) ...[
          SizedBox(height: 8),
          Text(
            'Receive Address #${_address!.index}',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          _BlurredAddress(address: spacedHex(_address!.address.toString())),
        ],
      ],
    );
  }
}

class _BlurredAddress extends StatefulWidget {
  final String address;

  const _BlurredAddress({required this.address});

  @override
  State<_BlurredAddress> createState() => _BlurredAddressState();
}

class _BlurredAddressState extends State<_BlurredAddress>
    with SingleTickerProviderStateMixin {
  bool _revealed = false;
  late final AnimationController _controller;
  late final Animation<double> _blurSigma;
  late final Animation<double> _overlayOpacity;
  late final Animation<double> _cautionOpacity;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: Durations.medium4);
    final curved = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _blurSigma = Tween(begin: 5.0, end: 0.0).animate(curved);
    _overlayOpacity = Tween(begin: 1.0, end: 0.0).animate(curved);
    _cautionOpacity = curved;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _toggleReveal() {
    setState(() => _revealed = !_revealed);
    if (_revealed) {
      _controller.forward();
    } else {
      _controller.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        GestureDetector(
          onTap: _toggleReveal,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: AnimatedBuilder(
              animation: _blurSigma,
              builder: (context, child) {
                return Stack(
                  children: [
                    child!,
                    Positioned.fill(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(
                          sigmaX: _blurSigma.value,
                          sigmaY: _blurSigma.value,
                        ),
                        child: FadeTransition(
                          opacity: _overlayOpacity,
                          child: Container(
                            color: Colors.black.withValues(alpha: 0.1),
                            alignment: Alignment.center,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 8,
                              children: [
                                Icon(
                                  Icons.visibility_off,
                                  color: theme.colorScheme.onSurface,
                                ),
                                Text(
                                  'Tap to reveal address',
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.onSurface,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  widget.address,
                  style: monospaceTextStyle.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
        FadeTransition(
          opacity: _cautionOpacity,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Icon(Icons.warning_amber_rounded, color: cautionColor, size: 20),
              Expanded(
                child: Text(
                  "Don't trust this screen — check where you have scanned or pasted the address against the address shown on your device.",
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cautionColor,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
