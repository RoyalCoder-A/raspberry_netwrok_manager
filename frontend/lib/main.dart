import 'package:material_ui/material_ui.dart';

import 'ble/pi_discovery.dart';
import 'ble/presence_scanner.dart';
import 'data/pi_repository.dart';
import 'design_system/design_system.dart';
import 'features/pi_list/pi_list_page.dart';

void main() {
  final repository = SharedPrefsPiRepository();
  runApp(
    App(
      repository: repository,
      scanner: FlutterBluePlusPresenceScanner(),
      discovery: FlutterBluePlusPiDiscovery(),
    ),
  );
}

class App extends StatelessWidget {
  const App({
    super.key,
    required this.repository,
    required this.scanner,
    required this.discovery,
  });

  final PiRepository repository;
  final PresenceScanner scanner;
  final PiDiscovery discovery;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pi Network Manager',
      debugShowCheckedModeBanner: false,
      theme: KeelTheme.light,
      darkTheme: KeelTheme.dark,
      themeMode: ThemeMode.system,
      home: PiListPage(
        repository: repository,
        scanner: scanner,
        discovery: discovery,
      ),
    );
  }
}
