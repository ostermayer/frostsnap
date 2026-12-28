import 'package:flutter/material.dart';
import 'package:frostsnap/servers/network_server_card.dart';
import 'package:frostsnap/settings.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:rxdart/rxdart.dart';

class ElectrumServerSettingsPage extends StatelessWidget {
  const ElectrumServerSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = SettingsContext.of(context)!;
    final settingsStream = Rx.combineLatest2(
      settings.electrumSettings,
      settings.developerSettings,
      (ElectrumSettings electrum, DeveloperSettings developer) {
        return (
          developerMode: developer.developerMode,
          servers: electrum.electrumServers,
        );
      },
    );

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: StreamBuilder(
        stream: settingsStream,
        builder: (context, snap) {
          final servers = snap.data?.servers ?? [];
          final developerMode = snap.data?.developerMode ?? false;

          return ListView(
            children: servers.map((record) {
              final network = record.network;
              if (!network.isMainnet() && !developerMode) {
                return const SizedBox.shrink();
              }

              return NetworkServerCard(server: record);
            }).toList(),
          );
        },
      ),
    );
  }
}
