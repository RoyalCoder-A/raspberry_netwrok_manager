import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';

void main() {
  test('service UUID matches the backend GATT contract', () {
    expect(rpiNetmgrServiceUuid, 'a31e6862-9a2c-4234-b5bc-523417029d07');
    // Parses as a valid 128-bit Guid.
    expect(Guid(rpiNetmgrServiceUuid).str128, rpiNetmgrServiceUuid);
  });

  group('failureForAdapterState', () {
    const expected = <BluetoothAdapterState, PresenceFailureReason?>{
      BluetoothAdapterState.on: null,
      BluetoothAdapterState.unknown: null,
      BluetoothAdapterState.turningOn: null,
      BluetoothAdapterState.off: PresenceFailureReason.bluetoothOff,
      BluetoothAdapterState.turningOff: PresenceFailureReason.bluetoothOff,
      BluetoothAdapterState.unavailable: PresenceFailureReason.unsupported,
      BluetoothAdapterState.unauthorized:
          PresenceFailureReason.permissionDenied,
    };

    test('covers every adapter state', () {
      expect(expected.keys.toSet(), BluetoothAdapterState.values.toSet());
    });

    expected.forEach((state, reason) {
      test('$state -> $reason', () {
        expect(failureForAdapterState(state), reason);
      });
    });
  });

  group('reasonForScanError', () {
    PlatformException platform(String message) =>
        PlatformException(code: 'startScan', message: message);

    test('Android permission denied', () {
      expect(
        reasonForScanError(
          platform(
            'Permission android.permission.BLUETOOTH_SCAN required to scan devices',
          ),
        ),
        PresenceFailureReason.permissionDenied,
      );
    });

    test('Android adapter off', () {
      expect(
        reasonForScanError(platform('Bluetooth must be turned on')),
        PresenceFailureReason.bluetoothOff,
      );
      expect(
        reasonForScanError(
          platform('getBluetoothLeScanner() is null. Is the Adapter on?'),
        ),
        PresenceFailureReason.bluetoothOff,
      );
    });

    test('Apple unauthorized beats "turned on"', () {
      expect(
        reasonForScanError(
          platform('bluetooth must be turned on. (CBManagerStateUnauthorized)'),
        ),
        PresenceFailureReason.permissionDenied,
      );
    });

    test('Apple unsupported', () {
      expect(
        reasonForScanError(
          platform('bluetooth must be turned on. (CBManagerStateUnsupported)'),
        ),
        PresenceFailureReason.unsupported,
      );
    });

    test('Apple powered off', () {
      expect(
        reasonForScanError(
          platform('bluetooth must be turned on. (CBManagerStatePoweredOff)'),
        ),
        PresenceFailureReason.bluetoothOff,
      );
    });

    test('FlutterBluePlusException adapterIsOff', () {
      expect(
        reasonForScanError(
          FlutterBluePlusException(
            ErrorPlatform.fbp,
            'startScan',
            FbpErrorCode.adapterIsOff.index,
            'adapter is off',
          ),
        ),
        PresenceFailureReason.bluetoothOff,
      );
    });

    test('FlutterBluePlusException native scan failure is unknown', () {
      expect(
        reasonForScanError(
          FlutterBluePlusException(
            ErrorPlatform.android,
            'scan',
            2,
            'SCAN_FAILED_APPLICATION_REGISTRATION_FAILED',
          ),
        ),
        PresenceFailureReason.unknown,
      );
    });

    test('Android location services off', () {
      expect(
        reasonForScanError(
          platform('Location services are required for Bluetooth scan'),
        ),
        PresenceFailureReason.locationOff,
      );
      expect(
        reasonForScanError(platform('LOCATION SERVICES disabled')),
        PresenceFailureReason.locationOff,
      );
      expect(
        reasonForScanError(
          FlutterBluePlusException(
            ErrorPlatform.android,
            'startScan',
            null,
            'Location services are required for Bluetooth scan',
          ),
        ),
        PresenceFailureReason.locationOff,
      );
    });

    test('unrelated errors are unknown', () {
      expect(
        reasonForScanError(StateError('x')),
        PresenceFailureReason.unknown,
      );
      expect(reasonForScanError('boom'), PresenceFailureReason.unknown);
    });
  });
}
