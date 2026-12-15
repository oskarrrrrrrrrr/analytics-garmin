// Regression tests from the independent correctness review of the GDPR and
// Intervals.icu parsers. All values are synthetic.

import 'package:openstrap_analytics/garmin.dart';
import 'package:test/test.dart';

int _utcMs(int y, int m, int d, [int h = 0, int min = 0]) =>
    DateTime.utc(y, m, d, h, min).millisecondsSinceEpoch;

Map<String, dynamic> _gdprActivity({required Object distance, int id = 1}) => {
      'activityId': id,
      'activityType': 'walking',
      'startTimeGmt': _utcMs(2026, 3, 1, 9),
      'duration': 600000,
      'distance': distance,
    };

void main() {
  group('GDPR activity distance units', () {
    test('GDPR distances are always centimeters, even below 1 km', () {
      final days = parseGarminGdprExport(
        activityRecords: [
          _gdprActivity(distance: 80000.0), // 800 m
        ],
      );
      expect(days.single.workouts.single.distanceMeters, closeTo(800.0, 1e-9));
    });

    test('GDPR long distances still convert from centimeters', () {
      final days = parseGarminGdprExport(
        activityRecords: [
          _gdprActivity(distance: 900000.0), // 9 km
        ],
      );
      expect(days.single.workouts.single.distanceMeters, closeTo(9000.0, 1e-9));
    });

    test(
      'meter payloads without startTimeGmt keep their value above 100 km',
      () {
        final days = parseGarminGdprExport(
          activityRecords: [
            {
              'activityId': 2,
              'activityType': 'cycling',
              'beginTimestamp': _utcMs(2026, 3, 1, 9),
              'duration': 3600.0,
              'distance': 150000.0, // 150 km in meters
            },
          ],
        );
        expect(
          days.single.workouts.single.distanceMeters,
          closeTo(150000.0, 1e-9),
        );
      },
    );

    test('implausible distances beyond 500 km are dropped', () {
      final days = parseGarminGdprExport(
        activityRecords: [
          _gdprActivity(distance: 60000000.0), // 600 km in cm
        ],
      );
      expect(days.single.workouts.single.distanceMeters, isNull);
    });
  });

  test('numeric GDPR startTimeLocal assigns the local calendar day', () {
    final days = parseGarminGdprExport(
      activityRecords: [
        {
          'activityId': 3,
          'activityType': 'running',
          'startTimeGmt': _utcMs(2026, 7, 1, 22, 30),
          // Local wall clock 00:30 on July 2, as epoch millis.
          'startTimeLocal': _utcMs(2026, 7, 2, 0, 30).toDouble(),
          'duration': 1800000,
        },
      ],
    );
    expect(days.single.date, '2026-07-02');
    expect(days.single.workouts, hasLength(1));
  });

  test('GDPR vitals and score come from the longest sleep entry', () {
    Map<String, dynamic> sleepRow({
      required int startH,
      required int seconds,
      required double resp,
      required double skin,
      required double score,
      required double spo2,
    }) {
      final start = DateTime.utc(2026, 3, 1, startH);
      final end = start.add(Duration(seconds: seconds));
      return {
        'calendarDate': '2026-03-02',
        'sleepStartTimestampGMT': start.toIso8601String(),
        'sleepEndTimestampGMT': end.toIso8601String(),
        'sleepTimeSeconds': seconds,
        'averageRespiration': resp,
        'avgSkinTempDeviationC': skin,
        'sleepScores': {
          'overall': {'value': score},
        },
        'spo2SleepSummary': {'averageSPO2': spo2},
      };
    }

    final days = parseGarminGdprExport(
      sleepRecords: [
        sleepRow(
          startH: 22,
          seconds: 27000,
          resp: 14,
          skin: 0.1,
          score: 82,
          spo2: 96,
        ),
        // Short fragment listed after the main sleep.
        sleepRow(
          startH: 12,
          seconds: 1200,
          resp: 19,
          skin: 1.4,
          score: 20,
          spo2: 90,
        ),
      ],
    );
    final d = days.single;
    expect(d.sleep?.effectiveSleepSec, 27000);
    expect(d.respRate, 14.0);
    expect(d.skinTempDeltaC, 0.1);
    expect(d.garminSleepScore, 82.0);
    expect(d.spo2Avg, 96.0);
  });

  group('Intervals.icu workouts without start time', () {
    test('tryFromIntervalsIcuJson skips them instead of dating them 1970', () {
      expect(
        GarminWorkoutInput.tryFromIntervalsIcuJson({
          'id': 'x',
          'elapsed_time': 600,
        }),
        isNull,
      );
    });

    test('fromIntervalsIcuJson throws a FormatException', () {
      expect(
        () => GarminWorkoutInput.fromIntervalsIcuJson({
          'id': 'x',
          'elapsed_time': 600,
        }),
        throwsFormatException,
      );
    });

    test('start_date_local still works as a fallback', () {
      final w = GarminWorkoutInput.tryFromIntervalsIcuJson({
        'id': 'y',
        'start_date_local': '2026-03-01T09:00:00Z',
        'elapsed_time': 600,
      });
      expect(w, isNotNull);
      expect(w!.startMs, _utcMs(2026, 3, 1, 9));
    });
  });
}
