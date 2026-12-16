import 'package:flutter/foundation.dart';

/// A Raspberry Pi saved on this device.
///
/// [bleId] is the BLE remote ID (`remoteId.str` in flutter_blue_plus) used to
/// match the Pi against presence scan results. Every Pi advertises the same
/// default name, so the name is never used for matching.
@immutable
class Pi {
  const Pi({required this.id, required this.name, required this.bleId});

  /// Parses a Pi from its JSON map.
  ///
  /// Throws a [FormatException] if [json] is not a map with non-empty string
  /// `id`, string `name` and string `bleId`.
  factory Pi.fromJson(Object? json) {
    if (json is! Map) {
      throw FormatException('Pi JSON must be an object', json);
    }
    final id = json['id'];
    final name = json['name'];
    final bleId = json['bleId'];
    if (id is! String || id.isEmpty) {
      throw FormatException('Pi JSON "id" must be a non-empty string', json);
    }
    if (name is! String) {
      throw FormatException('Pi JSON "name" must be a string', json);
    }
    if (bleId is! String) {
      throw FormatException('Pi JSON "bleId" must be a string', json);
    }
    return Pi(id: id, name: name, bleId: bleId);
  }

  final String id;
  final String name;
  final String bleId;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'bleId': bleId};

  Pi copyWith({String? id, String? name, String? bleId}) => Pi(
    id: id ?? this.id,
    name: name ?? this.name,
    bleId: bleId ?? this.bleId,
  );

  @override
  bool operator ==(Object other) =>
      other is Pi &&
      other.id == id &&
      other.name == name &&
      other.bleId == bleId;

  @override
  int get hashCode => Object.hash(id, name, bleId);

  @override
  String toString() => 'Pi(id: $id, name: $name, bleId: $bleId)';
}
