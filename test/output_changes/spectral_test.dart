import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import '../../tool/reproduce_outputs.dart';

void main() {
  test('Reduce spectral error on epoch timestamps: unrounded synthetic batch regression', () {
    // Old/new values were captured independently on 3a7ca34 and f8e7d3c.
    // The fixture gives the input formulas and provenance, never personal data.
    final fixture = jsonDecode(File('test/fixtures/output_changes.json').readAsStringSync()) as Map<String, dynamic>;
    final actual = reproduce(fixture);
    for (final key in ['spectral']) {
      final expected = fixture['new'][key] as num;
      // Same Darwin libm rounding bound as the batch parity corpus.
      expect(actual[key], Platform.isMacOS
          ? closeTo(expected, expected.abs() * 1e-15)
          : expected, reason: key);
    }
  });
}
