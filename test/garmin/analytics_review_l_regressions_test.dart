// Regression tests for the minor findings L1, L4 and L5 of the analytics
// correctness review (night review 2026-12-15). All values are synthetic.
//
// L1 tests are host-zone independent by design: they must pass both on a
// developer machine (e.g. Europe/Berlin) and with TZ=UTC. Each uses a non-zero
// offset so a host-zone parse fails under either zone.

import 'package:openstrap_analytics/garmin.dart';
import 'package:test/test.dart';

int _utcMs(int y, int m, int d, [int h = 0, int min = 0]) =>
    DateTime.utc(y, m, d, h, min).millisecondsSinceEpoch;

void main() {
  group('L1 – zone-less *Local timestamps are wall clock, not host zone', () {
    test('Connect sleep without GMT fields uses the given offset', () {
      final sleep = GarminSleepInput.fromGarminConnectJson(
        {
          'dailySleepDTO': {
            'sleepStartTimestampLocal': '2026-07-01T23:00:00.0',
            'sleepEndTimestampLocal': '2026-07-02T07:00:00.0',
          },
        },
        utcOffsetMinutes: 120,
      );
      expect(sleep.startMs, _utcMs(2026, 7, 1, 21));
      expect(sleep.endMs, _utcMs(2026, 7, 2, 5));
    });

    test('Connect activity without GMT start converts startTimeLocal', () {
      final w = GarminWorkoutInput.tryFromGarminConnectJson(
        {
          'activityId': 1,
          'activityType': {'typeKey': 'running'},
          'startTimeLocal': '2026-07-02 00:30:00',
          'duration': 1800.0,
        },
        utcOffsetMinutes: 120,
      )!;
      expect(w.startMs, _utcMs(2026, 7, 1, 22, 30));

      // Unknown offset: wall clock read as UTC, the same on every host.
      final w0 = GarminWorkoutInput.tryFromGarminConnectJson({
        'activityId': 2,
        'activityType': {'typeKey': 'running'},
        'startTimeLocal': '2026-07-02 00:30:00',
        'duration': 1800.0,
      })!;
      expect(w0.startMs, _utcMs(2026, 7, 2, 0, 30));
    });

    test('Intervals.icu start_date is UTC, start_date_local uses offset', () {
      final a = GarminWorkoutInput.tryFromIntervalsIcuJson(
        {'start_date': '2026-07-01T22:30:00', 'elapsed_time': 600},
      )!;
      expect(a.startMs, _utcMs(2026, 7, 1, 22, 30));

      final b = GarminWorkoutInput.tryFromIntervalsIcuJson(
        {'start_date_local': '2026-07-02T00:30:00', 'elapsed_time': 600},
        utcOffsetMinutes: 120,
      )!;
      expect(b.startMs, _utcMs(2026, 7, 1, 22, 30));
    });

    test('Connect HRV reading without GMT uses the night offset', () {
      final day = GarminDayInput.fromGarminConnectJson(
        date: '2026-07-02',
        sleep: {
          'dailySleepDTO': {
            'sleepStartTimestampGMT': '2026-07-01T21:00:00.0',
            'sleepEndTimestampGMT': '2026-07-02T05:00:00.0',
            'sleepStartTimestampLocal': '2026-07-01T23:00:00.0',
            'sleepEndTimestampLocal': '2026-07-02T07:00:00.0',
            'sleepTimeSeconds': 28800,
          },
        },
        hrv: {
          'hrvReadings': [
            {'readingTimeLocal': '2026-07-02T03:00:00.0', 'hrvValue': 50},
          ],
        },
      );
      expect(day.sleep!.utcOffsetMinutes, 120);
      expect(day.hrv5MinSeries.single.tsMs, _utcMs(2026, 7, 2, 1));
    });

    test('GDPR HRV reading and activity without GMT use the night offset', () {
      final days = parseGarminGdprExport(
        sleepRecords: [
          {
            'calendarDate': '2026-07-02',
            'sleepStartTimestampGMT': '2026-07-01T21:00:00.0',
            'sleepEndTimestampGMT': '2026-07-02T05:00:00.0',
            'sleepStartTimestampLocal': '2026-07-01T23:00:00.0',
            'sleepEndTimestampLocal': '2026-07-02T07:00:00.0',
            'deepSleepSeconds': 7200,
            'lightSleepSeconds': 14400,
            'remSleepSeconds': 7200,
          },
        ],
        hrvRecords: [
          {
            'calendarDate': '2026-07-02',
            'hrvSummary': {'lastNightAvg': 50},
            'hrvReadings': [
              {'readingTimeLocal': '2026-07-02T03:00:00.0', 'hrvValue': 50},
            ],
          },
        ],
        activityRecords: [
          {
            'activityId': 9,
            'activityType': 'running',
            'startTimeLocal': '2026-07-02T18:00:00.0',
            'duration': 1800000,
          },
        ],
      );
      final day = days.singleWhere((d) => d.date == '2026-07-02');
      expect(day.sleep!.utcOffsetMinutes, 120);
      expect(day.hrv5MinSeries.single.tsMs, _utcMs(2026, 7, 2, 1));
      expect(day.workouts.single.startMs, _utcMs(2026, 7, 2, 16));
    });
  });

  group('L4 – SRI does not count an unrecorded evening as wake', () {
    // Perfectly regular nights 23:00–07:00 (UTC, offset 0), so SRI must be 100.
    GarminDayInput night(DateTime date) => GarminDayInput(
          date: '${date.year.toString().padLeft(4, '0')}-'
              '${date.month.toString().padLeft(2, '0')}-'
              '${date.day.toString().padLeft(2, '0')}',
          sleep: GarminSleepInput(
            startMs: date
                .subtract(const Duration(hours: 1))
                .millisecondsSinceEpoch,
            endMs: date.add(const Duration(hours: 7)).millisecondsSinceEpoch,
          ),
        );

    test('last day: the evening of the newest record is not observed wake', () {
      final days = [
        for (var i = 1; i <= 6; i++) night(DateTime.utc(2026, 3, i)),
      ];
      final sri = evaluateGarminSleepLongTerm(days).sri;
      expect(sri.value, isNotNull, reason: sri.note);
      expect(sri.value!.sri, closeTo(100.0, 1e-9));
    });

    test('a day before a gap: its evening is not observed wake', () {
      final days = [
        for (final d in [1, 2, 3, 5, 6, 7]) night(DateTime.utc(2026, 3, d)),
      ];
      final sri = evaluateGarminSleepLongTerm(days).sri;
      expect(sri.value, isNotNull, reason: sri.note);
      expect(sri.value!.sri, closeTo(100.0, 1e-9));
    });
  });

  group('L5 – strictNocturnalOnly keeps daytime SpO2 out', () {
    final sleepNoSpo2 = {
      'dailySleepDTO': {
        'sleepStartTimestampGMT': '2026-07-01T21:00:00.0',
        'sleepEndTimestampGMT': '2026-07-02T05:00:00.0',
        'sleepTimeSeconds': 28800,
      },
    };

    test('Connect: daily averageSpo2 is not used as nocturnal SpO2', () {
      final strict = GarminDayInput.fromGarminConnectJson(
        date: '2026-07-02',
        summary: {'averageSpo2': 95.0},
        sleep: sleepNoSpo2,
      );
      expect(strict.spo2Avg, isNull);

      final lenient = GarminDayInput.fromGarminConnectJson(
        date: '2026-07-02',
        summary: {'averageSpo2': 95.0},
        sleep: sleepNoSpo2,
        strictNocturnalOnly: false,
      );
      expect(lenient.spo2Avg, 95.0);

      final withSleep = GarminDayInput.fromGarminConnectJson(
        date: '2026-07-02',
        summary: {'averageSpo2': 95.0},
        sleep: {
          'dailySleepDTO': {
            ...sleepNoSpo2['dailySleepDTO']!,
            'averageSpO2Value': 93.0,
          },
        },
      );
      expect(withSleep.spo2Avg, 93.0);
    });

    test('GDPR: UDS averageSpo2 is not used as nocturnal SpO2', () {
      List<GarminDayInput> parse({required bool strict, Object? sleepSpo2}) =>
          parseGarminGdprExport(
            strictNocturnalOnly: strict,
            udsRecords: [
              {'calendarDate': '2026-07-02', 'averageSpo2': 95.0},
            ],
            sleepRecords: [
              {
                'calendarDate': '2026-07-02',
                'sleepStartTimestampGMT': '2026-07-01T21:00:00.0',
                'sleepEndTimestampGMT': '2026-07-02T05:00:00.0',
                'deepSleepSeconds': 7200,
                'lightSleepSeconds': 14400,
                'remSleepSeconds': 7200,
                if (sleepSpo2 != null) 'averageSpO2Value': sleepSpo2,
              },
            ],
          );
      expect(parse(strict: true).single.spo2Avg, isNull);
      expect(parse(strict: false).single.spo2Avg, 95.0);
      expect(parse(strict: true, sleepSpo2: 93.0).single.spo2Avg, 93.0);
      expect(parse(strict: false, sleepSpo2: 93.0).single.spo2Avg, 93.0);
    });
  });
}
