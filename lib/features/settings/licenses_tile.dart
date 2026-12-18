import 'package:flutter/material.dart';

/// The copyright line shown above the open-source notices.
const kAppLegalese =
    '© 2026 Jafar Badour. Licensed under the Apache License 2.0.';

/// Settings → About: the notices of every package the app ships.
///
/// The BSD, MIT and Apache licenses most of those packages use ask for their
/// notices to travel with every copy of the app, the APK and the desktop
/// builds included. Flutter collects them from each package at build time;
/// this is only the way in.
class OpenSourceLicensesTile extends StatelessWidget {
  const OpenSourceLicensesTile({super.key});

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: EdgeInsets.zero,
      child: ListTile(
        leading: const Icon(Icons.gavel_outlined),
        title: const Text('Open-source licenses'),
        subtitle: const Text('Notices for the packages AgentPlantation uses'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => showLicensePage(
          context: context,
          applicationName: 'AgentPlantation',
          applicationLegalese: kAppLegalese,
        ),
      ),
    );
  }
}
