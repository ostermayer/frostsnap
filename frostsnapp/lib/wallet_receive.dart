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

  /// The address to open on, or the next receive address when null.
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
  int _copyGeneration = 0;
  bool _qrDialogOpen = false;
  bool _pickerOpen = false;
  String? _cachedQrUri;
  QrImage? _cachedQrImage;
  ReceivePageFocus get focus => _focus;

  void _stopVerification() {
    _fullscreenDialogController?.dispose();
    _fullscreenDialogController = null;
    if (_verifyStreamSub != null) coord.cancelProtocol();
    _verifyStreamSub?.cancel();
    _verifyStreamSub = null;
  }

  set focus(ReceivePageFocus v) {
    // The device only ever derives the receive keychain from the index we send.
    if (v == ReceivePageFocus.verify && isChange) v = ReceivePageFocus.awaitTx;
    if (v == _focus || _address == null) return;
    if (v == ReceivePageFocus.verify) {
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
    }
    _copyGeneration++;
    _stopVerification();
    if (v == ReceivePageFocus.verify) {
      final verifiedAddress = _address!;
      final targetDevices = widget.wallet
          .frostKey()!
          .accessStructures()
          .expand((as) => as.devices())
          .toSet();
      _fullscreenDialogController = _buildVerifyDialogController(
        targetDevices,
        verifiedAddress,
      );
      // The protocol runs on the coordinator's background thread the moment
      // `verifyAddress` is called — the subscription isn't needed to keep it
      // alive, and cancellation goes through `coord.cancelProtocol()` above.
      // We still `.listen` so the stream is drained for logging/debug; the
      // emitted state (`targetDevices`, `connectedDevices`) duplicates info
      // we already derive synchronously, so we discard it.
      _verifyStreamSub = coord
          .verifyAddress(
            keyId: widget.wallet.keyId(),
            addressIndex: verifiedAddress.index,
          )
          .listen((_) {});

      setState(() {
        _focus = v;
      });
      return;
    }
    setState(() {
      _focus = v;
    });
  }

  FullscreenActionDialogController _buildVerifyDialogController(
    Iterable<DeviceId> devices,
    AddressInfo verifiedAddress,
  ) {
    late final FullscreenActionDialogController controller;
    controller = FullscreenActionDialogController(
      context: context,
      devices: devices,
      title: 'Verify address on device',
      body: (context) => _dialogBodyBuilder(context, verifiedAddress),
      actionButtons: [
        OutlinedButton(
          child: Text('Cancel'),
          onPressed: () {
            verificationSuccess = false;
            controller.enabled = false;
          },
        ),
        OutlinedButton(
          onPressed: () {
            verificationSuccess = true;
            controller.enabled = false;
          },
          child: Text('Sender has correct address'),
        ),
      ],
      onDismissed: () {
        if (_fullscreenDialogController != controller) return;
        if (verificationSuccess) {
          focus = ReceivePageFocus.awaitTx;
        } else {
          focus = ReceivePageFocus.share;
        }
        verificationSuccess = false;
      },
    );
    return controller;
  }

  bool get isChange => _address?.external == false;
  bool get isRevealed => _address?.revealed ?? false;
  bool get isUsed => _address?.used ?? false;

  AddressInfo? _address;
  bool get isReady => _address != null;
  Wallet get wallet => widget.wallet;

  static const tilePadding = EdgeInsets.symmetric(horizontal: 16);
  static const tileShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.all(Radius.circular(28)),
  );
  static const sectionPadding = EdgeInsets.fromLTRB(16, 0, 16, 16);
  static const sectionHideDuration = Durations.medium4;
  static const sectionHideCurve = Curves.easeInOutCubicEmphasized;
  static const _qrDecoration = PrettyQrDecoration(
    quietZone: PrettyQrQuietZone.modules(4),
    shape: PrettyQrSmoothSymbol(color: Colors.black),
  );

  QrImage _qrImageFor(AddressInfo address) {
    final uri = address.address.bip21Uri();
    if (_cachedQrUri == uri && _cachedQrImage != null) {
      return _cachedQrImage!;
    }
    final qrCode = QrCode.fromData(
      // the BIP recommends uppercasing the string before going into the QR
      // so it can pack it more efficiently but it doesn't seem to make too much
      // difference.
      data: uri,
      errorCorrectLevel: QrErrorCorrectLevel.M,
    );
    final img = QrImage(qrCode);
    _cachedQrUri = uri;
    _cachedQrImage = img;
    return img;
  }

  @override
  void initState() {
    super.initState();

    _address = widget.address ?? wallet.nextAddress();

    txStreamSub = widget.txStream.listen((txState) {
      if (context.mounted) {
        AddressInfo? addr;
        // `getAddressInfo` is receive-only, so it would swap in the wrong address.
        final index = isChange ? null : _address?.index;
        if (index != null) {
          addr = wallet.getAddressInfo(index);
        }
        setState(() {
          allTxs = txState.txs;
          if (addr != null) _address = addr;
        });
      }
    });
  }

  @override
  void dispose() {
    _stopVerification();
    txStreamSub.cancel();
    _copyRevertTimer?.cancel();
    super.dispose();
  }

  void updateToIndex(int index, {ReceivePageFocus? next}) {
    final addr = wallet.getAddressInfo(index);
    if (!mounted) return;
    final addressChanged =
        _address?.index != addr?.index || _address?.external != addr?.external;
    if (addressChanged) {
      _copyGeneration++;
      _copyRevertTimer?.cancel();
      _copyRevertTimer = null;
    }
    // Switching away from the address being verified must cancel the active
    // hardware protocol so the device screen cannot diverge from the app UI.
    if (addressChanged && _verifyStreamSub != null) {
      _stopVerification();
      if (_focus == ReceivePageFocus.verify && next == null) {
        next = ReceivePageFocus.share;
      }
    }
    setState(() {
      _address = addr;
      if (addressChanged) _copyJustHit = false;
    });
    if (next != null) {
      focus = next;
    }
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

    final header = InkWell(
      customBorder: tileShape,
      onTap: switch (focus) {
        ReceivePageFocus.share => null,
        _ => () => focus = ReceivePageFocus.share,
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Text('Share Address', style: theme.textTheme.bodyLarge),
              TextButton.icon(
                onPressed: _address == null || isChange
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
            ],
          ),
        ),
      ),
    );
    final addressText = Text(
      spacedHex(_address?.address.toString() ?? ''),
      style: theme.textTheme.labelLarge?.copyWith(
        fontFamily: monospaceTextStyle.fontFamily,
        color: theme.colorScheme.onSurfaceVariant,
      ),
      textAlign: TextAlign.start,
    );

    final qrBlock = _address == null
        ? null
        : Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
            child: Center(
              child: Semantics(
                button: true,
                label: 'Address QR code',
                hint: 'Tap to enlarge',
                child: InkWell(
                  key: const Key('receive-inline-qr'),
                  borderRadius: BorderRadius.circular(16),
                  onTap: () {
                    final address = _address;
                    if (address != null) {
                      showAddressQr(context, address);
                    }
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: AspectRatio(
                            aspectRatio: 1,
                            child: Ink(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: PrettyQrView(
                                qrImage: _qrImageFor(_address!),
                                decoration: _qrDecoration,
                              ),
                            ),
                          ),
                        ),
                        ExcludeSemantics(
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            spacing: 4,
                            children: [
                              Icon(
                                Icons.zoom_in_rounded,
                                size: 16,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                              Flexible(
                                child: Text(
                                  'Tap to enlarge',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );

    final cardBody = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (qrBlock != null) qrBlock,
        Padding(
          padding: tilePadding.copyWith(top: 12, bottom: 12),
          child: addressText,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.tonalIcon(
              onPressed: _address == null
                  ? null
                  : () async {
                      final address = _address;
                      if (address == null || _qrDialogOpen || _pickerOpen) {
                        return;
                      }
                      final gen = ++_copyGeneration;
                      final copiedIndex = address.index;
                      final copiedExternal = address.external;
                      const beforeVerify = Duration(milliseconds: 300);
                      // Outlasts beforeVerify + cross-fade to avoid mid-transition flip.
                      const copyRevert = Duration(milliseconds: 800);
                      final copied = await copyToClipboardQuietly(
                        address.address.toString(),
                      );
                      if (!copied) return;
                      // Once the address is on the clipboard, always record it
                      // as shared even if the user switched focus or opened
                      // another sheet during the clipboard call.
                      final markFuture = markAddressShared(address);
                      if (!mounted ||
                          gen != _copyGeneration ||
                          _qrDialogOpen ||
                          _pickerOpen ||
                          _address?.index != copiedIndex ||
                          _address?.external != copiedExternal ||
                          focus != ReceivePageFocus.share) {
                        await markFuture;
                        return;
                      }
                      setState(() => _copyJustHit = true);
                      _copyRevertTimer?.cancel();
                      _copyRevertTimer = Timer(copyRevert, () {
                        if (mounted) {
                          setState(() => _copyJustHit = false);
                        }
                      });
                      await markFuture;
                      await Future.delayed(beforeVerify);
                      if (!mounted ||
                          gen != _copyGeneration ||
                          _qrDialogOpen ||
                          _pickerOpen ||
                          _address?.index != copiedIndex ||
                          _address?.external != copiedExternal ||
                          focus != ReceivePageFocus.share) {
                        return;
                      }
                      final route = ModalRoute.of(context);
                      if (route != null && !route.isCurrent) return;
                      focus = ReceivePageFocus.verify;
                    },
              label: Text(_copyJustHit ? 'Copied' : 'Copy'),
              icon: Icon(
                _copyJustHit ? Icons.check_rounded : Icons.copy_rounded,
                color: _copyJustHit
                    ? Theme.of(context).colorScheme.primary
                    : null,
              ),
            ),
          ),
        ),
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

  Future<void> markAddressShared(AddressInfo address) async {
    // Only receive addresses are handed out.
    if (!address.external) return;
    try {
      await wallet.markAddressShared(address.index);
    } catch (e) {
      // Reveal bookkeeping must never suppress on-device verification.
      debugPrint('Failed to mark address #${address.index} shared: $e');
      return;
    }
    if (!mounted) return;
    if (_address?.index == address.index && _address?.external == true) {
      updateToIndex(address.index);
    }
  }

  Future<void> showAddressQr(BuildContext context, AddressInfo address) async {
    if (!mounted ||
        _qrDialogOpen ||
        _pickerOpen ||
        focus != ReceivePageFocus.share) {
      return;
    }
    _qrDialogOpen = true;
    final gen = ++_copyGeneration;
    final targetIndex = address.index;
    final targetExternal = address.external;
    final theme = Theme.of(context).copyWith(
      colorScheme: ColorScheme.fromSeed(
        brightness: Brightness.light,
        seedColor: seedColor,
      ),
    );
    final img = _qrImageFor(address);
    late final bool shouldVerify;
    try {
      shouldVerify =
          await showDialog<bool>(
            context: context,
            barrierDismissible: true,
            builder: (dialogContext) {
              return Theme(
                data: theme,
                child: Dialog(
                  insetPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 24,
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final sideBySide =
                          constraints.maxHeight < 480 &&
                          constraints.maxWidth >= 420;
                      final qrView = Material(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        clipBehavior: Clip.antiAlias,
                        child: AspectRatio(
                          aspectRatio: 1,
                          child: PrettyQrView(
                            key: const Key('receive-enlarged-qr'),
                            qrImage: img,
                            decoration: _qrDecoration,
                          ),
                        ),
                      );
                      final actions = address.external
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 8,
                              children: [
                                FilledButton(
                                  onPressed: () =>
                                      Navigator.pop(dialogContext, true),
                                  child: const Text('Verify on device'),
                                ),
                                OutlinedButton(
                                  onPressed: () =>
                                      Navigator.pop(dialogContext, false),
                                  child: const Text('Close'),
                                ),
                              ],
                            )
                          : FilledButton(
                              onPressed: () =>
                                  Navigator.pop(dialogContext, false),
                              child: const Text('Close'),
                            );

                      if (sideBySide) {
                        return ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 560),
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.center,
                              spacing: 16,
                              children: [
                                Flexible(
                                  child: Center(
                                    heightFactor: 1.0,
                                    widthFactor: 1.0,
                                    child: qrView,
                                  ),
                                ),
                                SizedBox(width: 180, child: actions),
                              ],
                            ),
                          ),
                        );
                      }

                      return ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 440),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 16,
                            children: [
                              Flexible(
                                child: Center(heightFactor: 1.0, child: qrView),
                              ),
                              actions,
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              );
            },
          ) ??
          false;
    } finally {
      _qrDialogOpen = false;
    }
    if (shouldVerify && address.external && mounted) {
      await markAddressShared(address);
      if (!mounted ||
          gen != _copyGeneration ||
          _qrDialogOpen ||
          _pickerOpen ||
          focus != ReceivePageFocus.share ||
          _address?.index != targetIndex ||
          _address?.external != targetExternal) {
        return;
      }
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;
      focus = ReceivePageFocus.verify;
    }
  }

  Future<void> openAddressPicker(
    BuildContext context,
    AddressInfo address,
  ) async {
    if (!mounted || _qrDialogOpen || _pickerOpen) return;
    _pickerOpen = true;
    _copyGeneration++;
    final walletCtx = WalletContext.of(context)!;
    try {
      await showBottomSheetOrDialog(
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
    } finally {
      _pickerOpen = false;
    }
  }

  Widget _dialogBodyBuilder(BuildContext context, AddressInfo verifiedAddress) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        const Text(
          "Check the address you have copied to give to the sender against the address shown on your device.\n\nFor full verification, check directly with the sender.",
          softWrap: true,
        ),
        SizedBox(height: 8),
        Text(
          'Receive Address #${verifiedAddress.index}',
          style: Theme.of(context).textTheme.titleSmall,
        ),
        _BlurredAddress(address: spacedHex(verifiedAddress.address.toString())),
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
