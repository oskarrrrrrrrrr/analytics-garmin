import 'package:openstrap_analytics/edge.dart';
import 'package:test/test.dart';

void main() {
  const full = [
    (x: 100, y: 200),
    (x: 500, y: 200),
    (x: 500, y: 800),
    (x: 100, y: 800),
  ];
  const half = [
    (x: 600, y: 200),
    (x: 800, y: 200),
    (x: 800, y: 800),
    (x: 600, y: 800),
  ];
  double? estimate(
    double? weight, {
    bool comparable = true,
    List<PlatePoint> reference = full,
    List<PlatePoint> eaten = half,
  }) =>
      estimatePlateGrams(
        knownGrams: weight,
        comparable: comparable,
        reference: reference,
        eaten: eaten,
      );

  test(
    'area ratio works for different positions, directions and concave outlines',
    () {
      expect(estimate(120), 60);
      expect(estimate(120, reference: half, eaten: full), 240);
      expect(estimate(120, eaten: half.reversed.toList()), 60);
      expect(estimate(120, eaten: full), 120);
      expect(
        estimate(
          120,
          eaten: [full[0], full[1], full[2], (x: 300, y: 500), full[3]],
        ),
        90,
      );
      expect(estimate(125), 63);
    },
  );

  test('a valid reference weight and explicit confirmation are mandatory', () {
    expect(estimate(120, comparable: false), isNull);
    for (final g in <double?>[null, -1, 0, double.nan, double.infinity, .1]) {
      expect(estimate(g), isNull);
    }
    expect(estimate(double.maxFinite, reference: half, eaten: full), isNull);
  });

  test(
    'do not estimate with invalid, tiny or self-intersecting selections',
    () {
      for (final outline in <List<PlatePoint>>[
        [],
        full.take(2).toList(),
        [...full, full.first],
        [(x: 0, y: 0), (x: 100, y: 100), (x: 200, y: 200)],
        [(x: 0, y: 0), (x: 20, y: 0), (x: 20, y: 20)],
        [full.first, full[2], full[1], (x: 200, y: 800)],
        [(x: -1, y: 100), ...full.skip(1)],
        [full[0], full[1], (x: 1001, y: 500)],
        List.generate(maxPlatePoints + 1, (i) => (x: i, y: i)),
      ]) {
        expect(estimate(120, reference: outline), isNull, reason: '$outline');
        expect(estimate(120, eaten: outline), isNull, reason: '$outline');
      }
    },
  );
  test(
      'label and recipe scaling preserves zero, missing and fractional amounts',
      () {
    expect(scaleNutrient(150, amount: 25, reference: 100), 37.5);
    expect(scaleNutrient(90, amount: 1.5, reference: 3), 45);
    expect(scaleNutrient(0, amount: 1, reference: 2), 0);
    expect(scaleNutrient(null, amount: 1, reference: 2), isNull);
    expect(scaleNutrient(-1, amount: 1, reference: 2), isNull);
    for (final n in [0.0, -1.0, double.infinity, double.nan]) {
      expect(scaleNutrient(1, amount: n, reference: 1), isNull);
      expect(scaleNutrient(1, amount: 1, reference: n), isNull);
    }
    expect(scaleNutrient(double.maxFinite, amount: 2, reference: 1), isNull);
  });
}
