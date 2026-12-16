import 'package:material_ui/material_ui.dart';

import '../common/coming_soon.dart';

/// Placeholder for adding a Pi.
class AddPiPage extends StatelessWidget {
  const AddPiPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Add Pi')),
      body: const ComingSoon(body: "Adding a Pi isn't available yet."),
    );
  }
}
