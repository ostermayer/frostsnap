import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The widest a task's form grows, so its fields stay a readable length in a
/// wide window.
const taskPaneMaxWidth = 880.0;

/// The frame of a task that takes over a wallet's content area: its title and
/// Cancel above a scrolling body, and the task's own buttons below it. Esc and
/// Cancel both end the task through [onCancel].
///
/// It holds a focus scope of its own, so Esc reaches it wherever in the task
/// the user clicked last, and Tab stays among the task's fields.
class TaskPane extends StatelessWidget {
  final String title;

  /// The wallet the task acts on.
  final String walletName;
  final VoidCallback onCancel;
  final Widget body;

  /// The task's buttons, at the end of the bottom bar.
  final List<Widget> actions;

  /// A line before the buttons, such as why the main one is off.
  final Widget? status;

  const TaskPane({
    super.key,
    required this.title,
    required this.walletName,
    required this.onCancel,
    required this.body,
    this.actions = const [],
    this.status,
  });

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onCancel},
      child: FocusScope(
        autofocus: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _TaskTitle(
              title: title,
              walletName: walletName,
              onCancel: onCancel,
            ),
            const Divider(height: 1),
            Expanded(child: _TaskBody(child: body)),
            const Divider(height: 1),
            _TaskActions(status: status, actions: actions),
          ],
        ),
      ),
    );
  }
}

class _TaskTitle extends StatelessWidget {
  final String title;
  final String walletName;
  final VoidCallback onCancel;

  const _TaskTitle({
    required this.title,
    required this.walletName,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 16, 12),
      child: Row(
        spacing: 12,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(title, style: theme.textTheme.titleLarge),
                ),
                Text(
                  walletName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          Tooltip(
            message: 'Esc',
            child: TextButton(onPressed: onCancel, child: const Text('Cancel')),
          ),
        ],
      ),
    );
  }
}

class _TaskBody extends StatefulWidget {
  final Widget child;

  const _TaskBody({required this.child});

  @override
  State<_TaskBody> createState() => _TaskBodyState();
}

class _TaskBodyState extends State<_TaskBody> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scrollbar(
      controller: _scroll,
      child: SingleChildScrollView(
        controller: _scroll,
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Align(
          alignment: AlignmentDirectional.topStart,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: taskPaneMaxWidth),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

class _TaskActions extends StatelessWidget {
  final Widget? status;
  final List<Widget> actions;

  const _TaskActions({required this.status, required this.actions});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = this.status;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 12, 16, 12),
      child: Row(
        spacing: 8,
        children: [
          Expanded(
            child: status == null
                ? const SizedBox()
                : DefaultTextStyle.merge(
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    child: status,
                  ),
          ),
          ...actions,
        ],
      ),
    );
  }
}
