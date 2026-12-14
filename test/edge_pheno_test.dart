import 'package:openstrap_analytics/edge.dart';
import 'package:test/test.dart';

const _draw = <PhenoInput, PhenoReading>{
  PhenoInput.age: (value: 50.0, unit: 'years'),
  PhenoInput.albumin: (value: 45.0, unit: 'g/L'),
  PhenoInput.creatinine: (value: 88.4, unit: 'µmol/L'),
  PhenoInput.fastingGlucose: (value: 5.0, unit: 'mmol/L'),
  PhenoInput.crp: (value: 0.2, unit: 'mg/dL'),
  PhenoInput.lymphocytes: (value: 30.0, unit: '%'),
  PhenoInput.mcv: (value: 90.0, unit: 'fL'),
  PhenoInput.rdwCv: (value: 13.0, unit: '%'),
  PhenoInput.alkalinePhosphatase: (value: 70.0, unit: 'U/L'),
  PhenoInput.whiteCells: (value: 6.0, unit: '10⁹/L'),
};

void main() {
  // Synthetic fixture, reference computed via the full 120-month CDF and
  // inverse in Levine 2018 Supplement 1, independently of the reduced form.
  test('Levine S1, natural log of mg/dL CRP, equivalent units', () {
    expect(phenotypicAge(_draw), closeTo(43.526357980005415, 1e-10));
    expect(
      phenotypicAge({
        ..._draw,
        PhenoInput.albumin: (value: 4.5, unit: 'g/dL'),
        PhenoInput.creatinine: (value: 1.0, unit: 'mg/dL'),
        PhenoInput.fastingGlucose: (value: 90.091, unit: 'mg/dL'),
        PhenoInput.crp: (value: 2.0, unit: 'mg/L'),
        PhenoInput.whiteCells: (value: 6.0, unit: '10³/µL'),
      }),
      closeTo(43.526357980005415, 1e-10),
    );
    expect(
      phenotypicAge({..._draw, PhenoInput.crp: (value: 2.0, unit: 'mg/dL')}),
      closeTo(45.96263167680168, 1e-10),
    );
  });

  test('all ten inputs are required, finite, positive and unit checked', () {
    for (final f in PhenoInput.values) {
      expect(phenotypicAge(Map.of(_draw)..remove(f)), isNull);
      for (final invalid in [double.nan, double.infinity, -1.0, 0.0, 1e9]) {
        expect(
          phenotypicAge({..._draw, f: (value: invalid, unit: _draw[f]!.unit)}),
          isNull,
        );
      }
      for (final unit in ['', 'unknown']) {
        expect(
          phenotypicAge({..._draw, f: (value: _draw[f]!.value, unit: unit)}),
          isNull,
        );
      }
    }
    expect(
      phenotypicAge({
        ..._draw,
        PhenoInput.lymphocytes: (value: 100.1, unit: '%'),
      }),
      isNull,
    );
    expect(
      phenotypicAge({..._draw, PhenoInput.rdwCv: (value: 13.0, unit: 'fL')}),
      isNull,
    );
    expect(
      phenotypicAge({
        ..._draw,
        PhenoInput.creatinine: (value: 88.4, unit: 'mg/dL'),
      }),
      isNull,
    );
    expect(
      phenotypicAge({
        ..._draw,
        PhenoInput.creatinine: (value: 2000.0, unit: 'µmol/L'),
      }),
      isNull,
    );
  });

  test('individual ages 20–84 only, plausible dated comparisons', () {
    double? age(double n) =>
        phenotypicAge({..._draw, PhenoInput.age: (value: n, unit: 'years')});
    expect(age(20), closeTo(16.775401400401364, 1e-10));
    expect(age(84), closeTo(73.84410877022337, 1e-10));
    for (final n in [19.0, 50.5, 85.0]) {
      expect(age(n), isNull);
    }
    final first = DateTime(2024, 3, 31);
    expect(compatibleDrawAges(first, 49, DateTime(2024, 4), 50), isTrue);
    expect(compatibleDrawAges(first, 49, DateTime(2024, 4), 51), isFalse);
    expect(compatibleDrawAges(first, 49, DateTime(2025, 3, 31), 49), isFalse);
    expect(compatibleDrawAges(first, 49, first, 49), isFalse);
  });
}
