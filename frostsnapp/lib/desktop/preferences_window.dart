import 'package:flutter/material.dart';
import 'package:frostsnap/desktop/preferences_sections.dart';

/// The parts of the preferences window, in the order the sidebar lists them.
enum PreferencesSection {
  general('General', Icons.tune_rounded),
  server('Server', Icons.dns_rounded),
  privacy('Privacy', Icons.visibility_off_rounded),
  devices('Devices', Icons.usb_rounded);

  final String label;
  final IconData icon;

  const PreferencesSection(this.label, this.icon);
}

/// Opens Settings the way a desktop app opens its preferences: one window
/// over the app, its sections in a sidebar. Esc, the close button or a click
/// outside shuts it, and every change takes effect as it's made.
Future<void> showPreferencesWindow(
  BuildContext context, {
  PreferencesSection section = PreferencesSection.general,
}) => showDialog<void>(
  context: context,
  builder: (context) => PreferencesWindow(initialSection: section),
);

class PreferencesWindow extends StatefulWidget {
  final PreferencesSection initialSection;

  const PreferencesWindow({
    super.key,
    this.initialSection = PreferencesSection.general,
  });

  /// Big enough for a server address and its controls on one line, small
  /// enough to sit inside the smallest desktop window.
  static const size = Size(860, 600);

  static const sidebarWidth = 200.0;

  @override
  State<PreferencesWindow> createState() => _PreferencesWindowState();
}

class _PreferencesWindowState extends State<PreferencesWindow> {
  late var _section = widget.initialSection;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints.loose(PreferencesWindow.size),
        child: PreferencesSurface(
          label: 'Settings',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _TitleBar(),
              const Divider(height: 1),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: PreferencesWindow.sidebarWidth,
                      // Tab finishes the sidebar before the section.
                      child: FocusTraversalGroup(
                        child: _Sidebar(
                          selected: _section,
                          onSelected: (section) =>
                              setState(() => _section = section),
                        ),
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: FocusTraversalGroup(
                        // Keyed so each section opens at its top.
                        child: KeyedSubtree(
                          key: ValueKey(_section),
                          child: preferencesSectionBody(_section),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What a window over the app needs inside its dialog: a name for screen
/// readers, and a scaffold of its own, so a message shows in the window
/// rather than on the page underneath.
class PreferencesSurface extends StatelessWidget {
  final String label;
  final Widget child;

  const PreferencesSurface({
    super.key,
    required this.label,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: label,
      child: ScaffoldMessenger(
        child: Scaffold(backgroundColor: Colors.transparent, body: child),
      ),
    );
  }
}

class _TitleBar extends StatelessWidget {
  const _TitleBar();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 8, 8),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text('Settings', style: theme.textTheme.titleMedium),
            ),
          ),
          IconButton(
            tooltip: 'Close',
            icon: const Icon(Icons.close_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  final PreferencesSection selected;
  final ValueChanged<PreferencesSection> onSelected;

  const _Sidebar({required this.selected, required this.onSelected});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // A Material, not a plain colour, since a tile paints its highlight on
    // the Material under it.
    return Material(
      color: scheme.surfaceContainerLow,
      child: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          for (final section in PreferencesSection.values)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: ListTile(
                dense: true,
                selected: section == selected,
                selectedTileColor: scheme.secondaryContainer,
                selectedColor: scheme.onSecondaryContainer,
                shape: const StadiumBorder(),
                leading: Icon(section.icon),
                title: Text(section.label),
                onTap: () => onSelected(section),
              ),
            ),
        ],
      ),
    );
  }
}
