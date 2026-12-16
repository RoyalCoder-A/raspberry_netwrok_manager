import 'package:material_ui/material_ui.dart';

import 'ble/presence_scanner.dart';
import 'data/pi_repository.dart';
import 'design_system/design_system.dart';
import 'features/pi_list/pi_list_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final repository = SharedPrefsPiRepository();
  await repository.seedIfEmptyForDebug();
  runApp(
    App(repository: repository, scanner: FlutterBluePlusPresenceScanner()),
  );
}

class App extends StatelessWidget {
  const App({super.key, required this.repository, required this.scanner});

  final PiRepository repository;
  final PresenceScanner scanner;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Pi Network Manager',
      theme: KeelTheme.light,
      darkTheme: KeelTheme.dark,
      themeMode: ThemeMode.system,
      home: PiListPage(repository: repository, scanner: scanner),
    );
  }
}
