import 'dart:convert';
import 'dart:math' as math;

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart';
import 'package:test/test.dart';

void main() {
  const profile = GarminProfile(
    sex: Sex.male,
    maxHr: 192,
    age: 26,
    weightKg: 80,
    heightCm: 184,
  );

  group('Parser robustness & physiological outlier rejection', () {
    test('handles stringified numbers, extreme sentinels, duplicates, and unknown sports', () {
      final day = GarminDayInput.fromGarminConnectJson(
        date: '2026-03-10',
        summary: {
          'restingHeartRate': '54.0',
          'averageStressLevel': '28',
          'bodyBatteryLowestValue': '-5', // invalid -> null
          'bodyBatteryHighestValue': '95.0',
          'totalSteps': '11234.0',
          'averageSpo2': '104.0', // invalid > 100 -> null
          'avgSkinTempDeviationC': '12.5', // invalid > 5 -> null
        },
        heartRates: {
          'heartRateValues': [
            [1773126000000, 255], // BLE sentinel -> dropped
            [1773126120000, 10], // < 25 bpm -> dropped
            [1773126240000, double.nan],
            [1773126360000, '72.5'],
            [1773126360000, 74], // duplicate ts -> latest wins
          ],
        },
        hrv: {
          'hrvSummary': {'lastNightAvg': '68.5'},
          'hrvReadings': [
            {'readingTimeGMT': '2026-03-10T01:00:00.0', 'hrvValue': 999}, // dropped
            {'readingTimeGMT': '2026-03-10T01:05:00.0', 'hrvValue': '65'},
            {'readingTimeGMT': '2026-03-10T01:05:00.0', 'hrvValue': 67}, // deduped
          ],
        },
        sleep: {
          'dailySleepDTO': {
            'sleepStartTimestampGMT': '2026-03-09T23:00:00.0',
            'sleepEndTimestampGMT': '2026-03-10T07:00:00.0',
            'sleepStartTimestampLocal': '2026-03-10T00:00:00.0',
            'sleepTimeSeconds': '27000.0',
            'deepSleepSeconds': '-100', // negative -> dropped
            'lightSleepSeconds': '15000',
            'remSleepSeconds': '6000',
            'awakeSleepSeconds': '1800',
            'napTimeSeconds': '1800.0',
            'averageRespirationValue': '14.4',
            'sleepScores': {
              'overall': {'value': '82'},
            },
          },
          'sleepLevels': [
            {
              'startGMT': '2026-03-09T23:00:00.0',
              'endGMT': '2026-03-10T00:30:00.0',
              'activityLevel': 'deep',
            },
            {
              'startGMT': '2026-03-09T23:00:00.0',
              'endGMT': '2026-03-10T00:30:00.0',
              'activityLevel': 0, // duplicate startGMT
            },
            {
              'startGMT': '2026-03-10T00:30:00.0',
              'endGMT': '2026-03-10T02:00:00.0',
              'activityLevel': -1, // unmeasurable -> ignored
            },
          ],
        },
        trainingReadiness: {'score': '74'},
        workouts: [
          GarminWorkoutInput.fromIntervalsIcuJson({
            'id': 'w-weird',
            'type': '   ',
            'start_date': '2026-03-10T10:00:00Z',
            'elapsed_time': -50, // negative -> clamped to 0
            'average_heartrate': 299, // sentinel -> dropped
            'max_heartrate': 175,
          }),
        ],
      );

      expect(day.restingHr, 54.0);
      expect(day.stressAvg, 28.0);
      expect(day.bodyBatteryMin, isNull);
      expect(day.bodyBatteryMax, 95.0);
      expect(day.steps, 11234);
      expect(day.spo2Avg, isNull);
      expect(day.skinTempDeltaC, isNull);
      expect(day.hrSeries.length, 1);
      expect(day.hrSeries.first.value, 74.0);
      expect(day.hrvNightlyMs, 68.5);
      expect(day.hrv5MinSeries.length, 1);
      expect(day.hrv5MinSeries.first.value, 67.0);
      expect(day.respRate, 14.4);
      expect(day.garminSleepScore, 82.0);
      expect(day.garminTrainingReadiness, 74.0);
      expect(day.naps.length, 1);
      expect(day.naps.first.effectiveSleepSec, 1800);
      expect(day.sleep!.utcOffsetMinutes, 60);
      expect(day.sleep!.stages.length, 1);
      expect(day.workouts.first.sport, 'other');
      expect(day.workouts.first.endMs, day.workouts.first.startMs);
      expect(day.workouts.first.avgHr, isNull);
      expect(day.workouts.first.maxHr, 175.0);
    });

    test('GDPR parser rejects malformed dates, deduplicates workouts, parses sleep score & naps', () {
      final days = parseGarminGdprExport(
        udsRecords: [
          {'calendarDate': '2026-02-31', 'restingHeartRate': 50}, // invalid calendar date
          {'calendarDate': '0000-00-00', 'restingHeartRate': 50},
          {'calendarDate': '2026-05-01', 'restingHeartRate': '49.0', 'totalSteps': '9800.0'},
        ],
        sleepRecords: [
          {
            'calendarDate': '2026-05-01',
            'sleepStartTimestampGMT': '2026-04-30T21:30:00.0',
            'sleepEndTimestampGMT': '2026-05-01T05:30:00.0',
            'sleepStartTimestampLocal': '2026-04-30T23:30:00.0',
            'sleepEndTimestampLocal': '2026-05-01T07:30:00.0',
            'deepSleepSeconds': '5400',
            'lightSleepSeconds': '16200',
            'remSleepSeconds': '7200',
            'awakeSleepSeconds': '600',
            'napTimeSeconds': 1200,
            'sleepScores': {
              'overall': {'value': 88},
            },
          },
        ],
        activityRecords: [
          {
            'summarizedActivitiesExport': [
              {
                'activityId': 555,
                'activityType': 'trail_running',
                'startTimeGmt': '2026-05-01T08:00:00.0',
                'startTimeLocal': '2026-05-01T10:00:00.0',
                'duration': 45000, // 45s in ms (camelCase GDPR schema)
                'calories': 12,
              },
              {
                // Duplicate across overlapping export chunk -> must be ignored
                'activityId': 555,
                'activityType': 'trail_running',
                'startTimeGmt': '2026-05-01T08:00:00.0',
                'startTimeLocal': '2026-05-01T10:00:00.0',
                'duration': 45000,
              },
            ],
          },
        ],
      );

      expect(days.length, 1);
      final d = days.first;
      expect(d.date, '2026-05-01');
      expect(d.restingHr, 49.0);
      expect(d.steps, 9800);
      expect(d.garminSleepScore, 88.0);
      expect(d.naps.length, 1);
      expect(d.workouts.length, 1);
      expect(d.workouts.first.endMs - d.workouts.first.startMs, 45000);
    });
  });

  group('Numerical stability, DST transitions, duplicate days & gap parity', () {
    test('baselinesBeforeLastDay matches priorReport.baselinesForNextDay across a 12-day gap', () {
      final base = DateTime.utc(2026, 1, 1);
      final days = <GarminDayInput>[];
      for (var i = 0; i < 30; i++) {
        final dt = base.add(Duration(days: i));
        final ds =
            '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
        final sStart = DateTime.utc(dt.year, dt.month, dt.day)
            .subtract(const Duration(hours: 1))
            .millisecondsSinceEpoch;
        final sEnd = sStart + 7 * 3600 * 1000;
        days.add(GarminDayInput(
          date: ds,
          restingHr: 52.0 + (i % 3),
          hrvNightlyMs: 62.0 + (i % 5) * 2.0,
          respRate: 14.0 + (i % 3) * 0.2,
          hrSeries: [
            for (var m = 0; m < 420; m += 2)
              GarminTimedValue(sStart + m * 60000, 53.0),
            for (var m = 0; m < 720; m += 2)
              GarminTimedValue(sEnd + m * 60000, 82.0 + (m % 10)),
          ],
          sleep: GarminSleepInput(
            startMs: sStart,
            endMs: sEnd,
            deepSec: 5400,
            lightSec: 14400,
            remSec: 5400,
          ),
        ));
      }

      // Add a final day 12 days after day 29 (vacation gap).
      final gapDt = base.add(const Duration(days: 41));
      final gapDs =
          '${gapDt.year.toString().padLeft(4, '0')}-${gapDt.month.toString().padLeft(2, '0')}-${gapDt.day.toString().padLeft(2, '0')}';
      final gStart = DateTime.utc(gapDt.year, gapDt.month, gapDt.day)
          .subtract(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      final gEnd = gStart + 7 * 3600 * 1000;
      final afterGap = GarminDayInput(
        date: gapDs,
        restingHr: 53.0,
        hrvNightlyMs: 64.0,
        respRate: 14.1,
        hrSeries: [
          for (var m = 0; m < 420; m += 2)
            GarminTimedValue(gStart + m * 60000, 53.0),
          for (var m = 0; m < 720; m += 2)
            GarminTimedValue(gEnd + m * 60000, 85.0),
        ],
        sleep: GarminSleepInput(
          startMs: gStart,
          endMs: gEnd,
          deepSec: 5400,
          lightSec: 14400,
          remSec: 5400,
        ),
      );

      final fullReport = evaluateGarminHistory([...days, afterGap], profile: profile);
      final singlePassToday = evaluateGarminToday(
        afterGap,
        baselines: fullReport.baselinesBeforeLastDay,
        profile: profile,
      );

      // CTL/ATL/TSB must match EXACTLY (no double gap decay!).
      expect(
        singlePassToday.trainingLoad.value!.ctl,
        closeTo(fullReport.latestDay!.trainingLoad.value!.ctl, 1e-6),
      );
      expect(
        singlePassToday.trainingLoad.value!.atl,
        closeTo(fullReport.latestDay!.trainingLoad.value!.atl, 1e-6),
      );
      expect(
        singlePassToday.trainingLoad.value!.tsb,
        closeTo(fullReport.latestDay!.trainingLoad.value!.tsb, 1e-6),
      );
    });

    test('missing HR advances load over DST and long gaps without a fake observation', () {
      for (final date in ['2026-03-30', '2027-04-02']) {
        final history = List<double>.filled(30, 60);
        final today = evaluateGarminToday(
          GarminDayInput(date: date, steps: 100),
          baselines: GarminPersonalBaselines(
            priorDailyTrimps: history, lastTrimpDate: '2026-03-28',
          ),
          profile: profile,
        );
        final days = DateTime.parse('${date}T00:00Z')
            .difference(DateTime.utc(2026, 3, 28)).inDays;
        final expected = ctlAtlTsb([...history, ...List<double>.filled(days, 0)]);
        expect(today.trainingLoad.value!.ctl, closeTo(expected.value!.ctl, 1e-10));
        expect(today.trainingLoad.value!.atl, closeTo(expected.value!.atl, 1e-10));
      }
      expect(const GarminDayInput(date: '2026-03-28').hasObservations, isFalse);
      expect(const GarminDayInput(date: '2026-03-28', stressAvg: 15).hasObservations, isTrue);
    });

    test('deduplicates repeated dates, handles DST switch, and emits zero NaN/Infinity in JSON', () {
      final days = <GarminDayInput>[];
      // Span March 15 -> April 15 (crosses EU spring-forward DST on 2026-03-29).
      final start = DateTime.utc(2026, 3, 15);
      for (var i = 0; i < 32; i++) {
        final dt = start.add(Duration(days: i));
        final ds =
            '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
        final isDst = !dt.isBefore(DateTime.utc(2026, 3, 29));
        final offsetMin = isDst ? 120 : 60;
        // Same local bedtime 23:00 -> 07:00 across DST change!
        final localMidnightUtcMs = DateTime.utc(dt.year, dt.month, dt.day)
            .millisecondsSinceEpoch;
        final sleepStartMs = localMidnightUtcMs - 3600000 - offsetMin * 60000;
        final sleepEndMs = sleepStartMs + 8 * 3600 * 1000;

        // Deliberately inject extreme/NaN values on day 5 and missing sleep on day 12.
        if (i == 5) {
          days.add(GarminDayInput(
            date: ds,
            restingHr: double.nan,
            hrvNightlyMs: double.infinity,
            respRate: -4.0,
            hrSeries: [
              GarminTimedValue(sleepEndMs + 60000, double.nan),
              GarminTimedValue(sleepEndMs + 120000, 999.0),
              GarminTimedValue(sleepEndMs + 180000, 75.0),
            ],
            sleep: GarminSleepInput(
              startMs: sleepStartMs,
              endMs: sleepEndMs,
              deepSec: -50,
              lightSec: 18000,
              remSec: 5000,
              utcOffsetMinutes: offsetMin,
            ),
          ));
          continue;
        }
        if (i == 12) {
          days.add(GarminDayInput(date: ds)); // Completely empty wear-gap day
          continue;
        }
        final entry = GarminDayInput(
          date: ds,
          restingHr: 51.0 + (i % 4),
          hrvNightlyMs: 64.0 + math.sin(i * 0.4) * 6.0,
          respRate: 14.0 + (i % 3) * 0.3,
          hrSeries: [
            for (var m = 0; m < 480; m += 2)
              GarminTimedValue(sleepStartMs + m * 60000, 52.0),
            for (var m = 0; m < 720; m += 2)
              GarminTimedValue(sleepEndMs + m * 60000, 78.0 + (m % 5)),
          ],
          sleep: GarminSleepInput(
            startMs: sleepStartMs,
            endMs: sleepEndMs,
            deepSec: 5400,
            lightSec: 16200,
            remSec: 7200,
            utcOffsetMinutes: offsetMin,
          ),
        );
        days.add(entry);
        // Inject a duplicate date row on day 10 to verify deduplication.
        if (i == 10) days.add(entry);
      }

      final report = evaluateGarminHistory(days, profile: profile);
      expect(report.days.length, 32); // duplicate removed
      // SRI remains high across EU DST change because local offset is respected.
      expect(report.sleepLongTerm.sri.present, isTrue);
      expect(report.sleepLongTerm.sri.value!.sri, greaterThan(80.0));

      // `jsonEncode` throws JsonUnsupportedObjectError if ANY NaN or Infinity exists!
      final encoded = jsonEncode(report.toJson());
      expect(encoded, isNotEmpty);
      expect(encoded.contains('NaN'), isFalse);
      expect(encoded.contains('Infinity'), isFalse);

      for (final d in report.days) {
        if (d.readiness.present) {
          expect(d.readiness.value!.score, inInclusiveRange(0.0, 100.0));
        }
        if (d.strainScore.present) {
          expect(d.strainScore.value!, inInclusiveRange(0.0, 21.0));
        }
        if (d.dailyTrimp.present) {
          expect(d.dailyTrimp.value!, greaterThanOrEqualTo(0.0));
        }
      }
      for (final m in report.monthlySummaries) {
        expect(m.totalTrimp, greaterThanOrEqualTo(0.0));
        expect(m.totalWorkoutMin, greaterThanOrEqualTo(0.0));
      }
    });

    test('3-year (1,095-day) history with wear gaps evaluates fast and cleanly', () {
      final start = DateTime.utc(2023, 1, 1);
      final days = <GarminDayInput>[];
      for (var i = 0; i < 1095; i++) {
        // 5-day wear gap every 60 days.
        if (i % 60 >= 55) continue;
        final dt = start.add(Duration(days: i));
        final ds =
            '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
        final phase = math.sin(i * 0.2);
        final sStart = DateTime.utc(dt.year, dt.month, dt.day)
            .subtract(const Duration(hours: 1))
            .millisecondsSinceEpoch;
        final sEnd = sStart + 27000 * 1000;
        days.add(GarminDayInput(
          date: ds,
          restingHr: 52.0 + phase * 2.0,
          hrvNightlyMs: 65.0 - phase * 6.0,
          respRate: 14.1 + phase * 0.3,
          steps: 9000 + (i % 5) * 1000,
          hrSeries: [
            for (var m = 0; m < 450; m += 2)
              GarminTimedValue(sStart + m * 60000, 52.0),
            for (var m = 0; m < 720; m += 2)
              GarminTimedValue(sEnd + m * 60000, 76.0 + (m % 6)),
          ],
          sleep: GarminSleepInput(
            startMs: sStart,
            endMs: sEnd,
            deepSec: 5400,
            lightSec: 15600,
            remSec: 6000,
            utcOffsetMinutes: dt.month >= 4 && dt.month <= 10 ? 120 : 60,
          ),
        ));
      }

      final sw = Stopwatch()..start();
      final report = evaluateGarminHistory(days, profile: profile);
      final today = evaluateGarminToday(
        days.last,
        baselines: report.baselinesBeforeLastDay,
        profile: profile,
      );
      sw.stop();

      expect(report.yearlySummaries.length, 3);
      expect(report.monthlySummaries.length, 36);
      expect(today.readiness.present, isTrue);
      expect(today.strainScore.present, isTrue);
      expect(today.trainingLoad.present, isTrue);
      // Must stay well under 5 seconds even on 3 full years of 2-min HR data.
      expect(sw.elapsedMilliseconds, lessThan(5000));
      // Full JSON serialization sanity check (no NaN/Infinity).
      expect(jsonEncode(report.toJson()), isNotEmpty);
    });
  });
}
