import 'package:openstrap_analytics/edge.dart';
import 'package:test/test.dart';

StrengthSession _session(
  int start, {
  int duration = 600,
  int? covered = 540,
  double? bpm = 130,
  Map<String, double>? weights = const {'bench_press': 500},
}) =>
    (
      start: start,
      end: start + duration,
      covered: covered,
      bpm: bpm,
      volumeKg: weights,
    );

LabelledStrength _pair(int start, int muscular) =>
    (session: _session(start), muscular: muscular, cardio: 100 - muscular);

void main() {
  final target = _session(6000);
  final history = [_pair(0, 60), _pair(900, 64), _pair(1800, 68)];
  test(
    'median of comparable labels, complementary shares and independent holdouts',
    () {
      final result = estimateStrengthSplit(target, [
        ...history,
        _pair(6000, 100),
        _pair(7000, 100),
        _pair(5999, 100),
        (session: _session(2800), muscular: 90, cardio: 11),
        for (final s in [
          _session(2800, bpm: 141),
          _session(3600, covered: 479),
          _session(4400, weights: {'bench_press': 399}),
          _session(5200, weights: {'squat': 500}),
        ])
          (session: s, muscular: 99, cardio: 1),
      ]);
      expect(result.gap, isNull);
      expect(result.matches, 3);
      expect(result.muscular, 64);
      expect(result.cardio, 36);
      expect(result.error, 4);
    },
  );
  test('no percentages with thin, invalid or inconsistent evidence', () {
    for (final s in [
      _session(6000, covered: null),
      _session(6000, covered: 601),
      _session(6000, bpm: double.nan),
      _session(6000, bpm: null),
      _session(6000, duration: 299, covered: 299),
      _session(6000, weights: null),
      _session(6000, weights: {'squat': 0}),
      _session(6000, weights: {'bench_press': double.infinity}),
    ]) {
      final result = estimateStrengthSplit(s, history);
      expect(result.muscular, isNull);
      expect(result.cardio, isNull);
    }
    expect(
      estimateStrengthSplit(target, history.take(2)).gap,
      SplitGap.comparisons,
    );
    expect(
      estimateStrengthSplit(target, [...history, history.first]).matches,
      2,
    );
    final unreliable = estimateStrengthSplit(target, [
      ...history,
      _pair(2700, 5),
    ]);
    expect(unreliable.gap, SplitGap.inconsistent);
    expect(unreliable.muscular, isNull);
    expect(unreliable.error, greaterThan(10));
  });

  test('work ratio uses only like units and at least two references', () {
    const current = (amount: 120.0, unit: WorkUnit.kgReps);
    const history = [
      (amount: 80.0, unit: WorkUnit.kgReps),
      (amount: 600.0, unit: WorkUnit.holdSeconds),
      (amount: 120.0, unit: WorkUnit.kgReps)
    ];
    expect(relativeLoad(current, history.take(2)), isNull);
    expect(relativeLoad(current, history),
        (reference: 100.0, ratio: 1.2, count: 2));
  });
  test('Epley requires a complete external load and 2–10 reps', () {
    double? estimate(double? kg, int reps, {bool bodyweight = false}) =>
        epleyOneRepMax(loadKg: kg, reps: reps, bodyweight: bodyweight);
    expect(estimate(100, 6), 120);
    expect(estimate(90, 10), 120);
    expect(estimate(75, 2), 80);
    for (final kg in [null, 0.0, -1.0, double.nan, double.maxFinite]) {
      expect(estimate(kg, 6), isNull);
    }
    expect(estimate(20, 6, bodyweight: true), isNull);
    expect(estimate(100, 1), isNull);
    expect(estimate(100, 11), isNull);
  });
}
