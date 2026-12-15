// Regression tests from the independent correctness review of the Coach
// history export. All values are synthetic.

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart';
import 'package:test/test.dart';

int _utcMs(int y, int m, int d, [int h = 0, int min = 0]) =>
    DateTime.utc(y, m, d, h, min).millisecondsSinceEpoch;

String _date(int i) => DateTime.utc(
      2026,
      1,
      1,
    ).add(Duration(days: i)).toIso8601String().substring(0, 10);

void main() {
  const profile = GarminProfile(sex: Sex.male, age: 35);

  test('coach history baselines exclude the latest day', () {
    final raw = [
      for (var i = 0; i < 10; i++)
        GarminDayInput(
          date: _date(i),
          restingHr: i == 9 ? 70.0 : 50.0 + (i % 3),
          sleep: const GarminSleepInput(totalSleepSec: 27000),
        ),
    ];
    final report = evaluateGarminHistory(raw, profile: profile);
    final export = exportGarminHistoryForCoach(rawDays: raw, report: report);
    final b = export.baselines.firstWhere((r) => r.key == 'rhr');
    final prior = report.baselinesBeforeLastDay.priorRhrs;
    expect(prior, isNot(contains(70.0)));
    expect(b.n, prior.length);
    expect(
      b.meanValue,
      closeTo(prior.reduce((a, c) => a + c) / prior.length, 1e-9),
    );
    expect(b.value, 70.0);
  });

  test('coach history pairs raw workout data with the merged duplicate day',
      () {
    final start = _utcMs(2026, 3, 1, 9);
    final raw = [
      GarminDayInput(
        date: '2026-03-01',
        restingHr: 50,
        workouts: [
          GarminWorkoutInput(
            id: 'w1',
            sport: 'running',
            startMs: start,
            endMs: start + 1800000,
            garminCaloriesKcal: 321,
          ),
        ],
      ),
      // Later duplicate without workouts: the pipeline keeps the earlier ones.
      const GarminDayInput(date: '2026-03-01', steps: 9000),
    ];
    final report = evaluateGarminHistory(raw, profile: profile);
    expect(report.days.single.workouts, hasLength(1));
    final export = exportGarminHistoryForCoach(rawDays: raw, report: report);
    final session = export.sessions.single;
    expect(session.id, 'w1');
    expect(session.calories, isNotNull);
  });
}
