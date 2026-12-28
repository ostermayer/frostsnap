import 'package:flutter/material.dart';
import 'package:frostsnap/src/rust/api/settings.dart';

/// The state of one of the two server slots, given that [status] is about
/// whichever slot is in use.
ChainStatusState? slotState(ChainStatus? status, {required bool isBackup}) {
  if (status?.state == ChainStatusState.connected &&
      status?.onBackup != isBackup) {
    return ChainStatusState.idle;
  }
  return status?.state;
}

String stateName(ChainStatusState? state) => switch (state) {
  ChainStatusState.connected => 'Connected',
  ChainStatusState.connecting => 'Connecting',
  ChainStatusState.disconnected => 'Disconnected',
  ChainStatusState.idle || null => 'Not in use',
};

Color stateColor(ColorScheme colors, ChainStatusState? state) =>
    switch (state) {
      ChainStatusState.connected => colors.primary,
      ChainStatusState.connecting => colors.tertiary,
      ChainStatusState.disconnected => colors.error,
      ChainStatusState.idle || null => colors.outline,
    };

/// A dot in the color of [state], which a screen reader reads as its name.
class ServerDot extends StatelessWidget {
  final ChainStatusState? state;

  const ServerDot({super.key, required this.state});

  @override
  Widget build(BuildContext context) => Semantics(
    label: stateName(state),
    child: Container(
      width: 12,
      height: 12,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: stateColor(Theme.of(context).colorScheme, state),
      ),
    ),
  );
}

/// Builds [builder] with the last [status] that said that the user's own node
/// is away, or `null` when it is not.
///
/// The app tries again every few seconds. Without this, whatever explains the
/// lost connection would blink at each try.
class OwnNodeAway extends StatefulWidget {
  final ChainStatus status;
  final Widget Function(BuildContext context, ChainStatus? away) builder;

  const OwnNodeAway({super.key, required this.status, required this.builder});

  @override
  State<OwnNodeAway> createState() => _OwnNodeAwayState();
}

class _OwnNodeAwayState extends State<OwnNodeAway> {
  late ChainStatus? _away = _next(null);

  @override
  void didUpdateWidget(OwnNodeAway oldWidget) {
    super.didUpdateWidget(oldWidget);
    _away = _next(_away);
  }

  ChainStatus? _next(ChainStatus? away) {
    final status = widget.status;
    if (status.mode != ServerMode.ownNode) return null;
    return switch (status.state) {
      ChainStatusState.disconnected => status,
      ChainStatusState.connecting when away?.primaryUrl == status.primaryUrl =>
        away,
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _away);
}
