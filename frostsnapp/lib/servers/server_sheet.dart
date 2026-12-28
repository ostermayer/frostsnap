import 'package:flutter/material.dart';
import 'package:frostsnap/snackbar.dart';
import 'package:frostsnap/theme.dart';

/// Makes a change of the server settings from a control that has no place of
/// its own for an error, and shows the error if the change fails.
Future<void> changeServers(
  BuildContext context,
  Future<void> Function() change,
) async {
  try {
    await change();
  } catch (e) {
    showErrorSnackbar(context, displayExceptionMessage(e));
  }
}

/// What goes under the title of a sheet or dialog about servers: [children],
/// which scroll, and [actions], which are always in sight.
class ServerSheetBody extends StatelessWidget {
  final ScrollController scrollController;
  final List<Widget> children;
  final List<Widget> actions;

  const ServerSheetBody({
    super.key,
    required this.scrollController,
    required this.children,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      // A bottom sheet doesn't move out of the way of the keyboard itself.
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 16,
                children: children,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: OverflowBar(
              alignment: MainAxisAlignment.end,
              overflowAlignment: OverflowBarAlignment.end,
              spacing: 8,
              overflowSpacing: 8,
              children: actions,
            ),
          ),
        ],
      ),
    );
  }
}

/// One answer to a [ServerQuestion].
class ServerAnswer {
  final String label;

  /// Makes the change, or `null` for an answer that changes nothing.
  final Future<void> Function()? change;
  final bool recommended;

  const ServerAnswer(this.label, {this.change, this.recommended = false});
}

/// A question about the servers of a network. It closes with whether a change
/// was made. Closing it any other way changes nothing.
Future<bool> askServerQuestion(
  BuildContext context, {
  required String title,
  required List<Widget> content,
  required List<ServerAnswer> answers,
}) async {
  final changed = await showBottomSheetOrDialog<bool>(
    context,
    title: Text(title),
    builder: (context, scrollController) => ServerQuestion(
      scrollController: scrollController,
      content: content,
      answers: answers,
    ),
  );
  return changed ?? false;
}

class ServerQuestion extends StatefulWidget {
  final ScrollController scrollController;
  final List<Widget> content;
  final List<ServerAnswer> answers;

  const ServerQuestion({
    super.key,
    required this.scrollController,
    required this.content,
    required this.answers,
  });

  @override
  State<ServerQuestion> createState() => _ServerQuestionState();
}

class _ServerQuestionState extends State<ServerQuestion> {
  bool _saving = false;
  String? _error;

  /// Sending the change is the commit point: it can't be withdrawn. If the
  /// question is closed after it, a failure is still shown.
  Future<void> _answer(ServerAnswer answer) async {
    final question = context;
    final route = ModalRoute.of(question)!;
    if (_saving || !route.isCurrent) return;
    final change = answer.change;
    if (change == null) return Navigator.pop(question, false);
    setState(() {
      _saving = true;
      _error = null;
    });
    String? error;
    try {
      await change();
      // Only this question may close, not what is over or under it.
      if (mounted && route.isCurrent) return Navigator.pop(question, true);
    } catch (e) {
      error = displayExceptionMessage(e);
      if (!mounted || !route.isCurrent) showErrorSnackbar(question, error);
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_saving,
      child: ServerSheetBody(
        scrollController: widget.scrollController,
        actions: [for (final answer in widget.answers) _button(answer)],
        children: [
          ...widget.content,
          if (_error case final error?)
            Semantics(
              liveRegion: true,
              child: Text(
                error,
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
        ],
      ),
    );
  }

  Widget _button(ServerAnswer answer) {
    final onPressed = _saving ? null : () => _answer(answer);
    final label = Text(answer.label);
    return answer.recommended
        ? FilledButton(onPressed: onPressed, child: label)
        : OutlinedButton(onPressed: onPressed, child: label);
  }
}
