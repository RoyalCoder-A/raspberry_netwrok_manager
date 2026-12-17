import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'api/pi_api_client.dart';
import 'ble/pi_discovery.dart';
import 'ble/pi_link.dart';
import 'ble/presence_scanner.dart';
import 'data/pi_repository.dart';
import 'data/pi_secrets.dart';
import 'design_system/design_system.dart';
import 'features/dashboard/dashboard_controller.dart';
import 'features/pi_list/pi_list_page.dart';
import 'net/phone_wifi.dart';

void main() {
  _registerFontLicenses();
  final repository = SharedPrefsPiRepository();
  runApp(
    App(
      repository: repository,
      scanner: FlutterBluePlusPresenceScanner(),
      discovery: FlutterBluePlusPiDiscovery(),
      secrets: SecureStoragePiSecrets(),
      phoneWifi: PlatformPhoneWifi(),
      linkFactory: FlutterBluePlusPiLink.new,
      apiClientFactory: (host, port, token) =>
          HttpPiApiClient(host: host, port: port, token: token),
    ),
  );
}

/// Adds the SIL OFL 1.1 texts of the bundled fonts to Flutter's license data
/// (OFL condition 2). The collectors are lazy: the assets are only read when
/// the licenses are requested.
void _registerFontLicenses() {
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(
      const ['Chakra Petch'],
      await _loadLicenseText('assets/fonts/OFL-ChakraPetch.txt'),
    );
  });
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(
      const ['IBM Plex Sans', 'IBM Plex Mono'],
      await _loadLicenseText('assets/fonts/OFL-IBMPlex.txt'),
    );
  });
}

/// The upstream IBM Plex file uses CRLF; normalize so paragraphs split on
/// blank lines.
Future<String> _loadLicenseText(String asset) async =>
    (await rootBundle.loadString(asset)).replaceAll('\r\n', '\n');

class App extends StatelessWidget {
  const App({
    super.key,
    required this.repository,
    required this.scanner,
    required this.discovery,
    required this.secrets,
    required this.phoneWifi,
    required this.linkFactory,
    required this.apiClientFactory,
  });

  final PiRepository repository;
  final PresenceScanner scanner;
  final PiDiscovery discovery;
  final PiSecrets secrets;
  final PhoneWifi phoneWifi;
  final PiLink Function() linkFactory;
  final PiApiClientFactory apiClientFactory;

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
        secrets: secrets,
        phoneWifi: phoneWifi,
        linkFactory: linkFactory,
        apiClientFactory: apiClientFactory,
      ),
    );
  }
}
