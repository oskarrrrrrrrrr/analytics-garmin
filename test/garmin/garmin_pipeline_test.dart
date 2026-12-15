import 'dart:math' as math;

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart';
import 'package:test/test.dart';

void main() {
  const profile = GarminProfile(
    sex: Sex.male,
    maxHr: 190,
    age: 30,
    weightKg: 75,
    heightCm: 180,
  );

  group('Garmin device family calibration', () {
    List<AdcSample> garminTempNight({int coldCount = 0}) => [
          for (var i = 0; i < 60; i++)
            AdcSample(
              i * 300000.0,
              (i >= 20 && i < 20 + coldCount)
                  ? 3200.0 // 3 °C drop (loose watch)
                  : 3500.0 + (i % 3 - 1) * 15.0,
            ),
        ];

    test('clean Garmin night settles at provisional half-confidence', () {
      final m = nightlySkinTemp(
        garminTempNight(),
        deviceFamily: kGarminDeviceFamily,
        minSamples: 12,
      );
      expect(m.present, isTrue, reason: m.note);
      expect(m.value!.unit, 'centi_c');
      expect(m.value!.provisional, isTrue);
      expect(m.value!.settledFraction, greaterThanOrEqualTo(0.95));
      expect(m.confidence, lessThanOrEqualTo(0.5));
    });

    test('loose-watch cold segment > 20% refuses honestly', () {
      final m = nightlySkinTemp(
        garminTempNight(coldCount: 18),
        deviceFamily: kGarminDeviceFamily,
        minSamples: 12,
      );
      expect(m.present, isFalse);
      expect(m.note, startsWith('unsettled_skin_temp:'));
    });
  });

  group('Garmin JSON parsers', () {
    test('parses Garmin Connect combined JSON payload', () {
      final day = GarminDayInput.fromGarminConnectJson(
        date: '2026-01-15',
        summary: {
          'restingHeartRate': 52,
          'averageStressLevel': 24,
          'bodyBatteryLowestValue': 28,
          'bodyBatteryHighestValue': 92,
          'totalSteps': 10450,
          'averageSpo2': 96.5,
        },
        heartRates: {
          'restingHeartRate': 52,
          'heartRateValues': [
            [1768460400000, 68],
            [1768460520000, 72],
            [1768460640000, null],
            [1768460760000, 70],
          ],
        },
        hrv: {
          'hrvSummary': {'lastNightAvg': 64.0},
          'hrvReadings': [
            {'readingTimeGMT': '2026-01-15T01:00:00.0', 'hrvValue': 62},
            {'readingTimeGMT': '2026-01-15T01:05:00.0', 'hrvValue': 66},
          ],
        },
        sleep: {
          'dailySleepDTO': {
            'sleepStartTimestampGMT': 1768431600000,
            'sleepEndTimestampGMT': 1768460400000,
            'sleepStartTimestampLocal': 1768435200000,
            'sleepTimeSeconds': 27000,
            'deepSleepSeconds': 5400,
            'lightSleepSeconds': 15600,
            'remSleepSeconds': 6000,
            'awakeSleepSeconds': 1800,
            'averageRespirationValue': 14.2,
            'avgSkinTempDeviationC': 0.15,
          },
          'sleepLevels': [
            {
              'startGMT': '2026-01-14T23:00:00.0',
              'endGMT': '2026-01-15T00:30:00.0',
              'activityLevel': 0,
            },
            {
              'startGMT': '2026-01-15T00:30:00.0',
              'endGMT': '2026-01-15T04:50:00.0',
              'activityLevel': 1,
            },
            {
              'startGMT': '2026-01-15T04:50:00.0',
              'endGMT': '2026-01-15T06:30:00.0',
              'activityLevel': 2,
            },
            {
              'startGMT': '2026-01-15T06:30:00.0',
              'endGMT': '2026-01-15T07:00:00.0',
              'activityLevel': 3,
            },
          ],
        },
      );

      expect(day.date, '2026-01-15');
      expect(day.restingHr, 52.0);
      expect(day.hrvNightlyMs, 64.0);
      expect(day.hrv5MinSeries.length, 2);
      expect(day.hrSeries.length, 3); // null entry dropped
      expect(day.respRate, 14.2);
      expect(day.skinTempDeltaC, 0.15);
      // The fixture only has the daily summary `averageSpo2` (may include
      // daytime readings); strictNocturnalOnly (default) keeps it out (L5).
      expect(day.spo2Avg, isNull);
      expect(day.steps, 10450);
      expect(day.sleep, isNotNull);
      expect(day.sleep!.utcOffsetMinutes, 60);
      expect(day.sleep!.stages.length, 4);
      expect(day.sleep!.stages.map((s) => s.stage).toList(),
          ['deep', 'light', 'rem', 'wake']);
    });

    test('omits daytime RHR and waking respiration when no overnight sleep exists', () {
      // Simulates 01:18 AM before bedtime (or a day after charging overnight):
      // Garmin returns daytime/awake restingHeartRate & avgWakingRespiration
      // without a sleep session. Must NOT pollute nocturnal baselines.
      final preSleepDay = GarminDayInput.fromGarminConnectJson(
        date: '2026-12-14',
        summary: {
          'restingHeartRate': 74,
          'avgWakingRespirationValue': 19.0,
          'totalSteps': 72,
        },
        heartRates: {
          'restingHeartRate': 74,
          'heartRateValues': [
            [1797206400000, 76],
            [1797206520000, 74],
          ],
        },
        sleep: {
          'dailySleepDTO': {'sleepTimeSeconds': null},
        },
      );

      expect(preSleepDay.restingHr, isNull);
      expect(preSleepDay.respRate, isNull);
      expect(preSleepDay.hrSeries.length, 2);
      expect(preSleepDay.steps, 72);
    });

    test('parses Intervals.icu wellness and workout streams', () {
      final workout = GarminWorkoutInput.fromIntervalsIcuJson(
        {
          'id': 'i12345',
          'type': 'Run',
          'start_date': '2026-01-15T08:00:00Z',
          'elapsed_time': 1800,
          'average_heartrate': 152,
          'max_heartrate': 174,
          'distance': 5200.0,
          'calories': 410.0,
        },
        timeSecStream: [0, 1, 2, 3],
        hrStream: [140, 145, null, 150],
      );
      expect(workout.id, 'i12345');
      expect(workout.sport, 'Run');
      expect(workout.hrSeries.length, 3);

      final day = GarminDayInput.fromIntervalsIcuJson(
        {
          'id': '2026-01-15',
          'restingHR': 51,
          'hrv': 67.5,
          'sleepSecs': 28200,
          'respiration': 13.8,
          'spO2': 97.0,
          'steps': 11200,
        },
        workouts: [workout],
      );
      expect(day.restingHr, 51.0);
      expect(day.hrvNightlyMs, 67.5);
      expect(day.sleep?.effectiveSleepSec, 28200);
      expect(day.workouts.length, 1);
    });
  });

  group('HR adapter & workouts', () {
    test('expands 2-min slots, never bridges gaps, excludes sleep, prioritizes workout 1 Hz', () {
      final baseMs = DateTime.utc(2026, 1, 15, 0, 0).millisecondsSinceEpoch;
      final sleepStart = baseMs;
      final sleepEnd = baseMs + 7 * 3600 * 1000;

      // 2-min daily HR during sleep (00:00..07:00), waking 07:00..07:10,
      // then a 30-min off-wrist gap, then 07:40..07:44.
      final hrSeries = <GarminTimedValue>[
        for (var m = 0; m < 420; m += 2)
          GarminTimedValue(baseMs + m * 60000, 50.0),
        for (var m = 420; m <= 430; m += 2)
          GarminTimedValue(baseMs + m * 60000, 75.0),
        GarminTimedValue(baseMs + 460 * 60000, 80.0),
        GarminTimedValue(baseMs + 462 * 60000, 82.0),
      ];

      // 1-Hz workout inside 07:04..07:06 with 160 bpm (must override 75 bpm).
      final workoutStart = baseMs + 424 * 60000;
      final workout = GarminWorkoutInput(
        sport: 'Run',
        startMs: workoutStart,
        endMs: workoutStart + 120 * 1000,
        hrSeries: [
          for (var s = 0; s < 120; s++)
            GarminTimedValue(workoutStart + s * 1000, 160.0),
        ],
      );

      final day = GarminDayInput(
        date: '2026-01-15',
        restingHr: 50,
        hrSeries: hrSeries,
        sleep: GarminSleepInput(startMs: sleepStart, endMs: sleepEnd),
        workouts: [workout],
      );

      final waking = buildGarminWakingHr(day);
      // 07:00..07:10 inclusive = 11 minutes, plus 07:40, 07:41, 07:42 = 3 minutes => 14 minutes.
      // Gap 07:11..07:39 is NOT bridged!
      expect(waking.coveredMinutes, 14);
      final idx424 = waking.minuteBuckets.indexOf((baseMs ~/ 60000) + 424);
      expect(waking.hrPerMin[idx424], closeTo(160.0, 1e-6));

      // Nocturnal RHR works natively on 2-min cadence (120 s <= 300 s).
      final noct = garminNocturnalRhr(day);
      expect(noct.present, isTrue, reason: noct.note);
      expect(noct.value!.low30Mean, closeTo(50.0, 1e-6));
    });

    test('evaluates workout TRIMP, zones, HR recovery, calories, and chest-strap HRV', () {
      final startMs = DateTime.utc(2026, 1, 15, 8, 0).millisecondsSinceEpoch;
      final hrSeries = <GarminTimedValue>[
        for (var s = 0; s < 1800; s++)
          GarminTimedValue(startMs + s * 1000, 155.0),
      ];
      final tailStart = startMs + 1800 * 1000;
      final recoveryTail = <GarminTimedValue>[
        for (var s = 0; s <= 120; s++)
          GarminTimedValue(
            tailStart + s * 1000,
            155.0 - 35.0 * (1.0 - math.exp(-s / 45.0)),
          ),
      ];
      // Clean physiologically modulated chest-strap RR series (120 beats with
      // realistic ~0.2 Hz respiratory sinus arrhythmia, not alternating jitter).
      final rrMs = <double>[];
      final rrTs = <double>[];
      var t = startMs.toDouble();
      for (var i = 0; i < 120; i++) {
        final rr = 820.0 + 40.0 * math.sin(i * 0.9);
        t += rr;
        rrMs.add(rr);
        rrTs.add(t);
      }

      final summary = evaluateGarminWorkout(
        GarminWorkoutInput(
          id: 'w1',
          sport: 'Run',
          startMs: startMs,
          endMs: tailStart,
          hrSeries: hrSeries,
          recoveryHrTail: recoveryTail,
          rrSeries: RrSeries(rrTs, rrMs),
        ),
        profile: profile,
        restingHr: 52.0,
      );

      expect(summary.trimp.present, isTrue);
      expect(summary.trimp.value!, greaterThan(40.0));
      expect(summary.timeInZone, isNotNull);
      expect(summary.timeInZone!.secondsInZone(4), greaterThan(1700));
      expect(summary.hrRecovery.present, isTrue);
      expect(summary.hrRecovery.value!.dropBpm, greaterThan(20.0));
      expect(summary.estimatedKcal, isNotNull);
      expect(summary.estimatedKcal!, greaterThan(200.0));
      expect(summary.usedDefaultCalorieAnchors, isFalse);
      expect(summary.chestStrapHrv?.present, isTrue);
      expect(summary.chestStrapHrv!.value!.rmssd, greaterThan(20.0));
    });
  });

  group('Multi-month & multi-year Garmin history pipeline', () {
    List<GarminDayInput> syntheticHistory(int numDays) {
      final startDate = DateTime.utc(2025, 11, 15);
      final out = <GarminDayInput>[];
      for (var i = 0; i < numDays; i++) {
        final dt = startDate.add(Duration(days: i));
        final dateStr =
            '${dt.year.toString().padLeft(4, '0')}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
        final isWeekend =
            dt.weekday == DateTime.saturday || dt.weekday == DateTime.sunday;

        // Deterministic physiological oscillation + weekend later bedtime.
        final phase = math.sin(i * 0.45);
        final rhr = 52.0 + (phase * 2.5).roundToDouble();
        final hrv = 66.0 - phase * 8.0 + (i % 5 - 2) * 1.5;
        final resp = 14.2 + phase * 0.4;

        // Sleep starts 23:00 on weekdays, 00:00 on weekends; lasts 7.5 h / 8.5 h.
        final sleepStartDt = DateTime.utc(
          dt.year,
          dt.month,
          dt.day,
          0,
          0,
        ).subtract(Duration(hours: isWeekend ? 0 : 1));
        final sleepHours = isWeekend ? 8.5 : 7.5;
        final sleepStartMs = sleepStartDt.millisecondsSinceEpoch;
        final sleepEndMs = sleepStartMs + (sleepHours * 3600 * 1000).round();

        final stages = <GarminSleepStage>[
          GarminSleepStage(
            startMs: sleepStartMs,
            endMs: sleepStartMs + 90 * 60000,
            stage: 'deep',
          ),
          GarminSleepStage(
            startMs: sleepStartMs + 90 * 60000,
            endMs: sleepEndMs - 110 * 60000,
            stage: 'light',
          ),
          GarminSleepStage(
            startMs: sleepEndMs - 110 * 60000,
            endMs: sleepEndMs - 15 * 60000,
            stage: 'rem',
          ),
          GarminSleepStage(
            startMs: sleepEndMs - 15 * 60000,
            endMs: sleepEndMs,
            stage: 'wake',
          ),
        ];

        // 2-min HR over the sleep window and 12 waking hours.
        final hrSeries = <GarminTimedValue>[
          for (var ms = sleepStartMs; ms < sleepEndMs; ms += 120000)
            GarminTimedValue(ms, rhr + 2.0),
          for (var m = 0; m < 720; m += 2)
            GarminTimedValue(sleepEndMs + m * 60000, 78.0 + (m % 6)),
        ];

        // Workout every 2nd day (45 min run @ 155 bpm).
        final workouts = <GarminWorkoutInput>[];
        if (i.isEven) {
          final wStart = sleepEndMs + 120 * 60000;
          workouts.add(GarminWorkoutInput(
            id: 'run-$i',
            sport: 'Run',
            startMs: wStart,
            endMs: wStart + 45 * 60000,
            hrSeries: [
              for (var s = 0; s < 45 * 60; s += 5)
                GarminTimedValue(wStart + s * 1000, 155.0),
            ],
          ));
        }

        final tags = <String>{
          if (i % 7 == 5) 'sauna',
          if (i % 7 == 2) 'caffeine',
        };

        out.add(GarminDayInput(
          date: dateStr,
          restingHr: rhr,
          hrvNightlyMs: hrv,
          hrSeries: hrSeries,
          respRate: resp,
          skinTempDeltaC: 0.05 * phase,
          steps: 8500 + (i.isEven ? 4000 : 0),
          sleep: GarminSleepInput(
            startMs: sleepStartMs,
            endMs: sleepEndMs,
            stages: stages,
            utcOffsetMinutes: 0,
          ),
          workouts: workouts,
          journalTags: tags,
        ));
      }
      return out;
    }

    test('daily strain banks a walk after a quiet morning instead of '
        'cancelling it (bankDailyLoad)', () {
      final days = syntheticHistory(41); // day 40: no workout (odd index)
      final last = days.last;
      final wakeMs = last.sleep!.endMs!;
      // Waking HR: 6 h quiet at the resting rate, then a 40 min walk at
      // 100 bpm (below the exercise floor), then quiet again.
      final hr = <GarminTimedValue>[
        for (final p in last.hrSeries)
          if (p.tsMs < wakeMs) p,
        for (var m = 0; m < 360; m += 2)
          GarminTimedValue(wakeMs + m * 60000, 52.0),
        for (var m = 360; m < 400; m += 2)
          GarminTimedValue(wakeMs + m * 60000, 100.0),
        for (var m = 400; m < 480; m += 2)
          GarminTimedValue(wakeMs + m * 60000, 52.0),
      ];
      days[days.length - 1] = GarminDayInput(
        date: last.date,
        restingHr: last.restingHr,
        hrvNightlyMs: last.hrvNightlyMs,
        hrSeries: hr,
        respRate: last.respRate,
        skinTempDeltaC: last.skinTempDeltaC,
        steps: last.steps,
        sleep: last.sleep,
      );
      final prior = evaluateGarminHistory(
        days.sublist(0, days.length - 1),
        profile: profile,
      );
      final today = evaluateGarminToday(
        days.last,
        baselines: prior.baselinesForNextDay,
        profile: profile,
      );
      expect(today.strainScore.present, isTrue, reason: today.strainScore.note);
      expect(today.strainScore.value!, greaterThan(0.0),
          reason: 'the quiet morning must not cancel the walk');
      final curve = [for (final p in today.strainCurve) p.value];
      expect(curve, isNotEmpty);
      for (var i = 1; i < curve.length; i++) {
        expect(curve[i], greaterThanOrEqualTo(curve[i - 1]));
      }
      expect(curve.last, closeTo(today.strainScore.value!, 1e-6));
    });

    test('honours cold-start abstention and computes multi-month & cross-year rollups', () {
      // 95 days spanning Nov 2025 -> Feb 2026 (2 years, 4 months).
      final report = evaluateGarminHistory(
        syntheticHistory(95),
        profile: profile,
      );

      expect(report.days.length, 95);

      // Day 0: cold start must abstain honestly on baseline-gated metrics.
      final first = report.days.first;
      expect(first.readiness.present, isFalse);
      expect(first.readiness.note, contains('need_baseline'));
      expect(first.strainScore.present, isFalse);
      expect(first.trainingLoad.present, isFalse);

      // Day 94 (latest): full suite present & sane.
      final last = report.latestDay!;
      expect(last.readiness.present, isTrue, reason: last.readiness.note);
      expect(last.readiness.value!.score, inInclusiveRange(0.0, 100.0));
      expect(last.readinessLnRmssd.present, isTrue);
      expect(last.dailyTrimp.present, isTrue);
      expect(last.strainScore.present, isTrue, reason: last.strainScore.note);
      expect(last.strainScore.value!, inInclusiveRange(0.0, 21.0));
      expect(last.trainingLoad.present, isTrue);
      expect(last.trainingLoad.value!.ctl, greaterThan(0.0));
      expect(last.hrDip.present, isTrue);
      expect(last.hrDip.value!.dipPct, greaterThan(10.0));
      expect(last.sleep.present, isTrue);
      expect(last.sleepPerformance.present, isTrue);
      expect(last.strainTarget.present, isTrue);
      expect(last.percentiles.hrv.present, isTrue);
      expect(last.percentiles.rhr.present, isTrue);
      expect(last.percentiles.sleepHours.present, isTrue);

      // Long-term sleep metrics.
      expect(report.sleepLongTerm.sri.present, isTrue,
          reason: report.sleepLongTerm.sri.note);
      expect(report.sleepLongTerm.socialJetlag.present, isTrue);
      expect(report.sleepLongTerm.socialJetlag.value!.sjlHours,
          closeTo(1.5, 0.25));
      expect(report.sleepLongTerm.chronotype.present, isTrue);
      expect(report.sleepLongTerm.sleepDebt.present, isTrue);

      // Journal correlations ran over the multi-month tags.
      expect(report.journalCorrelations.map((c) => c.tag),
          containsAll(['caffeine', 'sauna']));

      // Monthly rollups: 2025-11, 2025-12, 2026-01, 2026-02.
      expect(
        report.monthlySummaries.map((m) => m.period).toList(),
        ['2025-11', '2025-12', '2026-01', '2026-02'],
      );
      expect(report.monthlySummaries[1].daysObserved, 31);
      expect(report.monthlySummaries[1].hrvMs, isNotNull);
      expect(report.monthlySummaries[1].workoutCount, greaterThan(10));

      // Yearly rollups: 2025 and 2026.
      expect(
        report.yearlySummaries.map((y) => y.period).toList(),
        ['2025', '2026'],
      );
      expect(report.yearlySummaries[0].daysObserved, 47);
      expect(report.yearlySummaries[1].daysObserved, 48);
      expect(report.yearlySummaries[1].readinessScore, isNotNull);
    });

    test('sparse Intervals.icu-style summaries never crash and abstain cleanly', () {
      final days = [
        for (var i = 0; i < 20; i++)
          GarminDayInput.fromIntervalsIcuJson({
            'id': '2026-01-${(i + 1).toString().padLeft(2, '0')}',
            'restingHR': 54 + (i % 3),
            'hrv': 60.0 + (i % 5) * 3.0,
            'sleepSecs': 27000 + (i % 4) * 900,
            'respiration': 14.0 + (i % 3) * 0.3,
          }),
      ];
      final report = evaluateGarminHistory(days, profile: profile);
      expect(report.days.length, 20);
      // Readiness composite computes on HRV + RHR + Resp even without HR stream!
      expect(report.latestDay!.readiness.present, isTrue,
          reason: report.latestDay!.readiness.note);
      // Strain honestly abstains because no waking HR stream was provided.
      expect(report.latestDay!.strainScore.present, isFalse);
      // Monthly summary still aggregates HRV, RHR, Readiness, and Sleep.
      expect(report.monthlySummaries.length, 1);
      expect(report.monthlySummaries.first.hrvMs!.count, 20);
      expect(report.monthlySummaries.first.sleepHours!.count, 20);
    });

    test('live intraday evaluateGarminToday matches batch parity and updates accurately across mid-day syncs', () {
      final all = syntheticHistory(35);
      final prior = all.sublist(0, 34);
      final lastFull = all.last;

      // 1. Parity check: incremental Today evaluation vs full history batch.
      final fullReport = evaluateGarminHistory(all, profile: profile);
      final priorReport = evaluateGarminHistory(prior, profile: profile);
      final todayFull = evaluateGarminToday(
        lastFull,
        baselines: priorReport.baselinesForNextDay,
        profile: profile,
      );

      expect(todayFull.readiness.present, isTrue);
      expect(
        todayFull.readiness.value!.score,
        closeTo(fullReport.latestDay!.readiness.value!.score, 1e-6),
      );
      expect(todayFull.strainScore.present, isTrue);
      expect(
        todayFull.strainScore.value!,
        closeTo(fullReport.latestDay!.strainScore.value!, 1e-6),
      );
      // Cumulative intraday strain curve must end at the exact headline strain.
      expect(todayFull.strainCurve, isNotEmpty);
      expect(
        todayFull.strainCurve.last.value,
        closeTo(todayFull.strainScore.value!, 1e-6),
      );
      // Daily HR zones, HR stats, hourly calories, and bedtime/wake coaching.
      expect(todayFull.dailyHrZones, isNotNull);
      expect(todayFull.hrStats, isNotNull);
      expect(todayFull.hrStats!.currentBpm, greaterThan(0));
      expect(todayFull.energy, isNotNull);
      expect(todayFull.energy!.totalKcal, greaterThan(todayFull.energy!.basalKcal));
      expect(todayFull.energy!.hourly, isNotEmpty);
      expect(todayFull.recommendedBedtime.present, isTrue);
      expect(todayFull.recommendedWake.present, isTrue);

      // 2. Mid-day progression: quiet morning (10:00) vs post-workout afternoon (16:00).
      final sleepEnd = lastFull.sleep!.endMs!;
      final morningOnly = GarminDayInput(
        date: lastFull.date,
        restingHr: lastFull.restingHr,
        hrvNightlyMs: lastFull.hrvNightlyMs,
        respRate: lastFull.respRate,
        sleep: lastFull.sleep,
        hrSeries: [
          for (final s in lastFull.hrSeries)
            if (s.tsMs <= sleepEnd + 3 * 3600 * 1000) s,
        ],
      );
      final morningSnap = evaluateGarminToday(
        morningOnly,
        baselines: priorReport.baselinesForNextDay,
        profile: profile,
        elapsedDayMinutes: 600,
      );

      expect(morningSnap.readiness.value!.score,
          closeTo(todayFull.readiness.value!.score, 1e-6));
      expect(morningSnap.strainScore.value!,
          lessThan(todayFull.strainScore.value!));
      expect(morningSnap.energy!.basalKcal,
          lessThan(todayFull.energy!.basalKcal));
      expect(morningSnap.energy!.dayMinutesProRated, 600);
    });

    test('exports ChatGPT-Coach SQL view rows with canonical keys and omits absent values', () {
      final all = syntheticHistory(35);
      final prior = all.sublist(0, 34);
      final today = all.last;

      final priorReport = evaluateGarminHistory(prior, profile: profile);
      final snap = evaluateGarminToday(
        today,
        baselines: priorReport.baselinesForNextDay,
        profile: profile,
      );

      final exported = exportGarminDayForCoach(
        input: today,
        snapshot: snap,
        baselines: priorReport.baselinesForNextDay,
        updatedAtEpochSec: 1768500000,
      );

      final metricKeys = {for (final m in exported.metrics) m.key};
      expect(
        metricKeys,
        containsAll([
          'rhr',
          'rmssd',
          'readiness',
          'strain',
          'trimp',
          'resp_rate',
          'dip_pct',
          'calories',
          'calories_total',
          'steps',
          'tst_min',
          'deep_min',
          'rem_min',
          'light_min',
          'efficiency',
          'ctl',
          'atl',
          'tsb',
        ]),
      );
      // Absent metrics (no naps, no stress, no settled skin temp series) must
      // be omitted rather than emitted as 0.0.
      expect(metricKeys.contains('nap_min'), isFalse);
      expect(metricKeys.contains('stress'), isFalse);
      expect(metricKeys.contains('skin_temp_z'), isFalse);

      // Series & hypnogram rows carry epoch-second timestamps (< 10^11).
      expect(exported.series.any((s) => s.series == 'hr_curve'), isTrue);
      expect(exported.series.any((s) => s.series == 'strain_curve'), isTrue);
      expect(exported.series.every((s) => s.t > 1700000000 && s.t < 2000000000),
          isTrue);
      expect(exported.hypnogram.length, 4);
      expect(exported.hypnogram.every((h) => h.endTs > h.startTs), isTrue);

      // Workouts stamped with source='garmin' and JSON zones.
      expect(exported.sessions.length, today.workouts.length);
      for (final s in exported.sessions) {
        expect(s.source, kGarminDeviceFamily);
        expect(s.zoneMinJson, isNotNull);
      }

      // Baselines populated for Coach `v_baselines`.
      expect(
        exported.baselines.map((b) => b.key),
        containsAll(['rhr', 'rmssd', 'resp_rate', 'strain', 'tst_min']),
      );

      // Full multi-day history export works across all 35 days.
      final fullReport = evaluateGarminHistory(all, profile: profile);
      final histExport = exportGarminHistoryForCoach(
        rawDays: all,
        report: fullReport,
        updatedAtEpochSec: 1768500000,
      );
      expect(histExport.hypnogram.length, 35 * 4);
      expect(histExport.sessions.length, greaterThanOrEqualTo(17));
      expect(histExport.baselines, isNotEmpty);
    });

    test('parses and merges Garmin GDPR bulk-export JSON payloads cleanly', () {
      final days = parseGarminGdprExport(
        udsRecords: [
          {
            'calendarDate': '2026-02-01',
            'restingHeartRate': 50,
            'totalSteps': 12345,
            'allDayStress': {
              'aggregatorList': [
                {'type': 'TOTAL', 'averageStressLevel': 27},
              ],
            },
            'bodyBattery': {
              'bodyBatteryStatList': [
                {'bodyBatteryStatType': 'LOWEST', 'statsValue': 25},
                {'bodyBatteryStatType': 'HIGHEST', 'statsValue': 95},
              ],
            },
          },
        ],
        sleepRecords: [
          {
            'calendarDate': '2026-02-01',
            'sleepStartTimestampGMT': '2026-01-31T23:00:00.0',
            'sleepEndTimestampGMT': '2026-02-01T07:00:00.0',
            'deepSleepSeconds': 5400,
            'lightSleepSeconds': 15600,
            'remSleepSeconds': 6600,
            'awakeSleepSeconds': 1200,
            'averageRespiration': 13.9,
            'avgSkinTempDeviationC': -0.1,
          },
        ],
        hrvRecords: [
          {
            'calendarDate': '2026-02-01',
            'lastNightAvg': 71.0,
          },
        ],
        activityRecords: [
          {
            'summarizedActivitiesExport': [
              {
                'activityId': 998877,
                'activityType': 'running',
                'startTimeGmt': 1769932800000, // 2026-02-01T08:00:00Z
                'duration': 2700000, // 45 min in ms
                'calories': 520.0,
                'distance': 900000.0, // 9 km in cm
                'avgHr': 156.0,
                'maxHr': 178.0,
              },
            ],
          },
        ],
      );

      expect(days.length, 1);
      final d = days.first;
      expect(d.date, '2026-02-01');
      expect(d.restingHr, 50.0);
      expect(d.hrvNightlyMs, 71.0);
      expect(d.respRate, 13.9);
      expect(d.skinTempDeltaC, -0.1);
      expect(d.stressAvg, 27.0);
      expect(d.bodyBatteryMin, 25.0);
      expect(d.bodyBatteryMax, 95.0);
      expect(d.steps, 12345);
      expect(d.sleep?.effectiveSleepSec, 27600);
      expect(d.workouts.length, 1);
      expect(d.workouts.first.sport, 'running');
      expect(d.workouts.first.distanceMeters, closeTo(9000.0, 1e-6));
    });

    test('CTL decays across a 30-day calendar gap instead of staying frozen', () {
      final first30 = syntheticHistory(30);
      // Shift one single workout day 30 days later (simulate a 30-day vacation gap).
      final last = first30.last;
      final gapDay = GarminDayInput(
        date: '2026-01-13',
        restingHr: last.restingHr,
        hrvNightlyMs: last.hrvNightlyMs,
        hrSeries: last.hrSeries,
        sleep: last.sleep,
        workouts: const [],
      );
      final beforeGap = evaluateGarminHistory(first30, profile: profile);
      final afterGap = evaluateGarminHistory([...first30, gapDay], profile: profile);

      final ctlBefore = beforeGap.latestDay!.trainingLoad.value!.ctl;
      final ctlAfter = afterGap.latestDay!.trainingLoad.value!.ctl;
      expect(ctlBefore, greaterThan(50.0));
      // After 30 rest days (tau = 42d), exp(-30/42) ~= 0.49 => CTL must drop ~40-55%.
      expect(ctlAfter, lessThan(ctlBefore * 0.65));
    });

    test('GDPR parser infers local UTC offset and respects startTimeLocal date', () {
      final days = parseGarminGdprExport(
        sleepRecords: [
          {
            'calendarDate': '2026-07-02',
            'sleepStartTimestampGMT': '2026-07-01T21:00:00.0',
            'sleepStartTimestampLocal': '2026-07-01T23:00:00.0',
            'sleepEndTimestampGMT': '2026-07-02T05:00:00.0',
            'sleepEndTimestampLocal': '2026-07-02T07:00:00.0',
            'sleepTimeSeconds': 28800,
          },
        ],
        activityRecords: [
          {
            'activityId': 42,
            'activityType': 'running',
            'startTimeGmt': '2026-07-01T22:30:00.0', // 00:30 CEST on July 2!
            'startTimeLocal': '2026-07-02T00:30:00.0',
            'duration': 1800000,
          },
        ],
      );
      expect(days.length, 1);
      expect(days.first.date, '2026-07-02');
      expect(days.first.sleep?.utcOffsetMinutes, 120);
      expect(days.first.workouts.length, 1);
    });
  });
}
