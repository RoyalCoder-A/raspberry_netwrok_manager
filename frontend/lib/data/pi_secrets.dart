import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Per-Pi secrets: the BLE PIN and the HTTP API token.
///
/// Values are never logged.
abstract class PiSecrets {
  Future<String?> readPin(String piId);
  Future<void> writePin(String piId, String pin);
  Future<void> deletePin(String piId);

  Future<String?> readToken(String piId);
  Future<void> writeToken(String piId, String token);
  Future<void> deleteToken(String piId);

  /// Deletes both the PIN and the token of [piId].
  Future<void> deleteAll(String piId);
}

/// [PiSecrets] on the platform keychain / keystore via flutter_secure_storage.
///
/// Platform errors propagate to the caller (they carry no secret values).
class SecureStoragePiSecrets implements PiSecrets {
  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  static String pinKey(String piId) => 'pi.$piId.pin';
  static String tokenKey(String piId) => 'pi.$piId.token';

  @override
  Future<String?> readPin(String piId) => _storage.read(key: pinKey(piId));

  @override
  Future<void> writePin(String piId, String pin) =>
      _storage.write(key: pinKey(piId), value: pin);

  @override
  Future<void> deletePin(String piId) => _storage.delete(key: pinKey(piId));

  @override
  Future<String?> readToken(String piId) => _storage.read(key: tokenKey(piId));

  @override
  Future<void> writeToken(String piId, String token) =>
      _storage.write(key: tokenKey(piId), value: token);

  @override
  Future<void> deleteToken(String piId) => _storage.delete(key: tokenKey(piId));

  @override
  Future<void> deleteAll(String piId) async {
    await deletePin(piId);
    await deleteToken(piId);
  }
}
