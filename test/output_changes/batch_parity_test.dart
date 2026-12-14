import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import '../../tool/reproduce_outputs.dart';

void main() {
  final config =
      jsonDecode(File('test/fixtures/output_changes.json').readAsStringSync())
          as Map<String, dynamic>;
  final golden = jsonDecode(
          File('test/fixtures/output_batch_parity.json').readAsStringSync())
      as Map<String, dynamic>;
  final cases = reproductionCases(config);
  test('the full synthetic corpus is available', () {
    expect(cases.length, 12);
    expect(golden['cases'], hasLength(12));
  });
  for (var i = 0; i < 12; i++) {
    test('split-2 public batch arithmetic survives refactoring, case $i', () {
      // Frozen before aggregator adoption, not computed by the current path.
      // Covers high-frequency jitter, time holes, cap boundaries and epochs.
      final expected = Map<String, dynamic>.from(golden['cases'][i] as Map);
      if (Platform.isMacOS) {
        // Darwin libm rounds sin/cos differently for the generated signals.
        // Keep exact comparisons everywhere else, including zeros. The
        // amplitude p-value (~1e-94) amplifies rounding in the fit.
        Object withinRounding(num v, [double relative = 1e-15]) =>
            v == 0 ? v : closeTo(v, v.abs() * relative);
        expected['spectral'] = withinRounding(expected['spectral'] as num);
        for (final key in ['hrv', 'cosinor']) {
          final values = (expected[key] as List).cast<num>();
          expected[key] = [
            for (var index = 0; index < values.length; index++)
              withinRounding(values[index],
                  key == 'cosinor' && index == 3 ? 2e-12 : 1e-15),
          ];
        }
      }
      expect(reproduce(cases[i]), expected, reason: 'case $i');
    });
  }
}
