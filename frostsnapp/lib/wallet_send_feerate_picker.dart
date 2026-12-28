import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:frostsnap/fee_rates.dart';
import 'package:frostsnap/src/rust/api/transaction.dart';

enum Eta {
  low,
  medium,
  high;

  int get targetBlocks => switch (this) {
    Eta.low => 3,
    Eta.medium => 2,
    Eta.high => 1,
  };
}

class FeeRatePickerDialog extends StatefulWidget {
  final FeeRates rates;

  const FeeRatePickerDialog({super.key, required this.rates});

  @override
  State<FeeRatePickerDialog> createState() => _FeeRatePickerDialogState();
}

class _FeeRatePickerDialogState extends State<FeeRatePickerDialog> {
  BuildTxState get state => widget.rates.state;
  late final StreamSubscription<void> _changesSub;
  // Current selection.
  Eta? currentSelection;
  // Custom feerate input controller.
  late final TextEditingController customFeerateController;
  late final FocusNode customFeerateFocusNode;
  String? customFeerateError;

  @override
  initState() {
    super.initState();

    _changesSub = state.changes().watch().listen(
      (_) => mounted ? setState(() {}) : null,
    );

    final currentTarget = state.confirmationTarget();

    currentSelection = switch (currentTarget) {
      ConfirmationTarget_Low() => Eta.low,
      ConfirmationTarget_Medium() => Eta.medium,
      ConfirmationTarget_High() => Eta.high,
      ConfirmationTarget_Custom() => null,
    };
    customFeerateController = TextEditingController(
      text: switch (currentTarget) {
        ConfirmationTarget_Custom(:final field0) => field0.toStringAsFixed(1),
        _ => (1.0).toStringAsFixed(1),
      },
    );
    customFeerateFocusNode = FocusNode();
  }

  @override
  void dispose() {
    customFeerateController.dispose();
    customFeerateFocusNode.dispose();
    _changesSub.cancel();
    super.dispose();
  }

  void _onTapTile(BuildContext context, Eta? eta) {
    setState(() => currentSelection = eta);

    if (eta == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        customFeerateFocusNode.requestFocus();
      });
      return;
    }

    final target = switch (eta) {
      Eta.low => ConfirmationTarget.low(),
      Eta.medium => ConfirmationTarget.medium(),
      Eta.high => ConfirmationTarget.high(),
    };

    state.setConfirmationTarget(target: target);
    Navigator.pop(context, target);
  }

  void _onSubmitCustomFeerate(BuildContext, String text) {
    final feerate = double.tryParse(text);
    if (feerate == null) {
      setState(() => customFeerateError = 'Invalid feerate');
      return;
    }

    final target = ConfirmationTarget.custom(feerate);
    state.setConfirmationTarget(target: target);
    Navigator.pop(context, target);
  }

  Widget _buildEtaTile(BuildContext context, {Eta? eta}) {
    final theme = Theme.of(context);
    final estimates = state.confirmationEstimates();

    final isSelected = currentSelection == eta;

    final Widget leadingIcon = Icon(
      isSelected ? Icons.radio_button_on : Icons.radio_button_off,
    );

    final Widget timeText = Text.rich(
      TextSpan(
        children: [
          TextSpan(text: eta != null ? '${eta.targetBlocks * 10} ' : 'Custom'),
          if (eta != null)
            TextSpan(
              text: 'min ETA',
              style: TextStyle(fontSize: theme.textTheme.labelMedium!.fontSize),
            ),
        ],
      ),
    );

    final textScale = MediaQuery.textScalerOf(context).scale(1);

    if (eta != null) {
      final estimateFeerate =
          switch (eta) {
            Eta.low => estimates?.low,
            Eta.medium => estimates?.medium,
            Eta.high => estimates?.high,
          } ??
          '~';
      final feerateText = Text.rich(
        TextSpan(
          children: [
            TextSpan(text: '$estimateFeerate '),
            TextSpan(
              text: ' sat/vB',
              style: TextStyle(fontSize: theme.textTheme.labelMedium!.fontSize),
            ),
          ],
        ),
      );

      return LayoutBuilder(
        builder: (context, constraints) {
          final innerWidth = constraints.maxWidth - 32.0;
          final fitsSideBySide = innerWidth >= 210.0 * textScale;
          return ListTile(
            enabled: estimates != null,
            onTap: () => _onTapTile(context, eta),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(16)),
            ),
            selected: isSelected,
            leading: leadingIcon,
            title: timeText,
            subtitle: fitsSideBySide ? null : feerateText,
            trailing: fitsSideBySide
                ? Padding(
                    padding: EdgeInsets.only(right: 16.0),
                    child: feerateText,
                  )
                : null,
            leadingAndTrailingTextStyle: theme.textTheme.titleMedium,
            subtitleTextStyle: theme.textTheme.titleMedium,
            contentPadding: EdgeInsets.symmetric(vertical: 8, horizontal: 16),
          );
        },
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final innerWidth = constraints.maxWidth - 32.0;
        final availableForField = innerWidth - 40.0 - 68.0 * textScale;
        final fitsSideBySide = availableForField >= 136.0 * textScale;
        final fieldWidth = math.min(150.0 * textScale, availableForField);
        final styledLabel = DefaultTextStyle.merge(
          style: theme.textTheme.bodyLarge,
          child: timeText,
        );
        final customLeadingIcon = isSelected
            ? leadingIcon
            : IconTheme.merge(
                data: IconThemeData(
                  color:
                      ListTileTheme.of(context).iconColor ??
                      theme.colorScheme.onSurfaceVariant,
                ),
                child: leadingIcon,
              );

        return InkWell(
          onTap: () => _onTapTile(context, eta),
          borderRadius: BorderRadius.all(Radius.circular(16)),
          child: Container(
            padding: EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            decoration: isSelected
                ? BoxDecoration(
                    color: theme.colorScheme.secondaryContainer.withValues(
                      alpha: 0.3,
                    ),
                    borderRadius: BorderRadius.all(Radius.circular(16)),
                  )
                : null,
            child: Flex(
              direction: fitsSideBySide ? Axis.horizontal : Axis.vertical,
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: fitsSideBySide
                  ? CrossAxisAlignment.center
                  : CrossAxisAlignment.stretch,
              spacing: fitsSideBySide ? 0.0 : 12.0,
              children: [
                Flexible(
                  flex: fitsSideBySide ? 1 : 0,
                  fit: fitsSideBySide ? FlexFit.tight : FlexFit.loose,
                  child: Row(
                    children: [
                      customLeadingIcon,
                      SizedBox(width: 16),
                      Expanded(child: styledLabel),
                    ],
                  ),
                ),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  spacing: 8.0,
                  children: [
                    SizedBox(
                      width: fitsSideBySide ? fieldWidth : double.infinity,
                      child: TextField(
                        controller: customFeerateController,
                        focusNode: customFeerateFocusNode,
                        textAlign: TextAlign.right,
                        // Highlight on tap.
                        onTap: () =>
                            customFeerateController.selection = TextSelection(
                              baseOffset: 0,
                              extentOffset: customFeerateController.text.length,
                            ),
                        // Reset error when user is actively changing the value.
                        onChanged: (_) {
                          if (customFeerateError != null) {
                            setState(() => customFeerateError = null);
                          }
                        },
                        onSubmitted: (text) =>
                            _onSubmitCustomFeerate(context, text),
                        enabled: isSelected,
                        decoration: InputDecoration(
                          suffixText: ' sat/vB',
                          suffixStyle: theme.textTheme.labelMedium,
                          border: OutlineInputBorder(),
                          errorText: customFeerateError,
                          errorMaxLines: 2,
                        ),
                        keyboardType: TextInputType.numberWithOptions(
                          signed: false,
                          decimal: true,
                        ),
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(
                            RegExp(r'^\d*\.?\d*$'),
                          ),
                        ],
                      ),
                    ),
                    if (isSelected)
                      FilledButton(
                        onPressed: () => _onSubmitCustomFeerate(
                          context,
                          customFeerateController.text,
                        ),
                        child: Text('Confirm'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final feerateTitle = Padding(
      padding: EdgeInsetsGeometry.fromLTRB(16, 16, 16, 0),
      child: Text('Feerate', style: theme.textTheme.titleLarge),
    );

    final pullDownToRefresh = InkWell(
      customBorder: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(4.0),
      ),
      onTap: widget.rates.refresh,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32.0),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16.0),
          child: Center(
            child: AnimatedCrossFade(
              firstChild: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 192.0),
                child: LinearProgressIndicator(
                  borderRadius: BorderRadius.circular(4.0),
                ),
              ),
              secondChild: Text(
                'Pull down or tap to refresh.',
                textAlign: TextAlign.center,
                softWrap: true,
                style: theme.textTheme.labelSmall,
              ),
              crossFadeState: state.isRefreshingConfirmationEstimates()
                  ? CrossFadeState.showFirst
                  : CrossFadeState.showSecond,
              duration: Durations.medium2,
            ),
          ),
        ),
      ),
    );

    final problem = ListenableBuilder(
      listenable: widget.rates,
      builder: (context, _) => switch (widget.rates.problem) {
        null => const SizedBox.shrink(),
        final problem => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Semantics(
            liveRegion: true,
            child: Text(
              problem,
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        ),
      },
    );

    final etaListCard = Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          _buildEtaTile(context, eta: Eta.high),
          _buildEtaTile(context, eta: Eta.medium),
          _buildEtaTile(context, eta: Eta.low),
          _buildEtaTile(context, eta: null),
        ],
      ),
    );

    return Dialog(
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 580),
        child: RefreshIndicator(
          onRefresh: widget.rates.refresh,
          child: SingleChildScrollView(
            physics: AlwaysScrollableScrollPhysics(),
            child: Column(
              spacing: 12.0,
              mainAxisSize: MainAxisSize.min,
              children: [feerateTitle, pullDownToRefresh, problem, etaListCard],
            ),
          ),
        ),
      ),
    );
  }
}
