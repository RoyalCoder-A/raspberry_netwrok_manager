import 'package:material_ui/material_ui.dart';

import '../../models/pi.dart';
import '../common/coming_soon.dart';

/// Placeholder for managing one Pi's network.
class ManagePiPage extends StatelessWidget {
  const ManagePiPage({super.key, required this.pi});

  final Pi pi;

  @override
  Widget build(BuildContext context) {
    final name = pi.name.trim();
    return Scaffold(
      appBar: AppBar(title: Text(name.isEmpty ? 'Manage' : name)),
      body: ComingSoon(
        body: name.isEmpty
            ? "Managing this Pi isn't available yet."
            : "Managing $name isn't available yet.",
      ),
    );
  }
}
