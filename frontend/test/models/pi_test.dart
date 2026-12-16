import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:raspberry_network_manager/models/pi.dart';

void main() {
  const pi = Pi(id: 'a', name: 'pi-lab', bleId: 'DC:A6:32:00:00:03');

  test('JSON round-trips through encode/decode', () {
    final decoded = Pi.fromJson(jsonDecode(jsonEncode(pi.toJson())));
    expect(decoded, pi);
    expect(decoded.hashCode, pi.hashCode);
  });

  test('toJson has the expected shape', () {
    expect(pi.toJson(), {
      'id': 'a',
      'name': 'pi-lab',
      'bleId': 'DC:A6:32:00:00:03',
    });
  });

  group('fromJson rejects bad shapes with FormatException', () {
    final bad = <String, Object?>{
      'null': null,
      'list': ['a'],
      'string': 'pi',
      'missing id': {'name': 'n', 'bleId': 'b'},
      'empty id': {'id': '', 'name': 'n', 'bleId': 'b'},
      'numeric id': {'id': 1, 'name': 'n', 'bleId': 'b'},
      'missing name': {'id': 'a', 'bleId': 'b'},
      'null bleId': {'id': 'a', 'name': 'n', 'bleId': null},
    };
    bad.forEach((label, json) {
      test(label, () {
        expect(() => Pi.fromJson(json), throwsFormatException);
      });
    });
  });

  test('equality and copyWith', () {
    expect(pi, const Pi(id: 'a', name: 'pi-lab', bleId: 'DC:A6:32:00:00:03'));
    final renamed = pi.copyWith(name: 'pi-x');
    expect(renamed.name, 'pi-x');
    expect(renamed.id, pi.id);
    expect(renamed.bleId, pi.bleId);
    expect(renamed, isNot(pi));
    expect(pi.copyWith(), pi);
  });
}
