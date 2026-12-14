// Garmin detail fields (HRV status, sleep vitals & sub-scores, daily extras,
// activity extras): parse from both import routes, survive de-duplication,
// and reach evaluateGarminHistory and the coach export. Old payloads without
// these fields must keep every new field null.

import 'dart:convert' show jsonEncode;

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart' show Sex;
import 'package:test/test.dart';

const _profile = GarminProfile(sex: Sex.male, age: 35);

// Real-shaped Garmin Connect payloads (field names as returned by
// python-garminconnect / garth).
Map<String, dynamic> _connectHrv() => {
      'userProfilePk': 1,
      'hrvSummary': {
        'calendarDate': '2026-12-10',
        'weeklyAvg': 52,
        'lastNightAvg': 48,
        'lastNight5MinHigh': 71,
        'baseline': {
          'lowUpper': 41,
          'balancedLow': 45,
          'balancedUpper': 60,
          'markerValue': 0.4,
        },
        'status': 'UNBALANCED',
        'feedbackPhrase': 'HRV_UNBALANCED_2',
      },
      'hrvReadings': const [],
    };

Map<String, dynamic> _connectSleep() => {
      'dailySleepDTO': {
        'calendarDate': '2026-12-10',
        'sleepTimeSeconds': 26400,
        'deepSleepSeconds': 5400,
        'lightSleepSeconds': 15000,
        'remSleepSeconds': 6000,
        'awakeSleepSeconds': 900,
        'averageSpO2Value': 95.0,
        'lowestSpO2Value': 88,
        'highestSpO2Value': 99,
        'averageRespirationValue': 14.5,
        'lowestRespirationValue': 11.0,
        'highestRespirationValue': 19.0,
        'avgSleepStress': 17.5,
        'avgSkinTempDeviationC': 0.4,
        'sleepScores': {
          'totalDuration': {'qualifierKey': 'GOOD'},
          'stress': {'qualifierKey': 'FAIR'},
          'remPercentage': {'value': 23, 'qualifierKey': 'EXCELLENT'},
          'overall': {'value': 81, 'qualifierKey': 'GOOD'},
        },
      },
      'restlessMomentsCount': 37,
    };

Map<String, dynamic> _connectSummary() => {
      'calendarDate': '2026-12-10',
      'totalSteps': 9000,
      'restingHeartRate': 52,
      'averageStressLevel': 31,
      'bodyBatteryHighestValue': 92,
      'bodyBatteryLowestValue': 18,
      'bodyBatteryChargedValue': 64,
      'bodyBatteryDrainedValue': 70,
      'bodyBatteryAtWakeTime': 88,
      'restStressDuration': 30000,
      'lowStressDuration': 12000,
      'mediumStressDuration': 4200,
      'highStressDuration': 900,
      'moderateIntensityMinutes': 25,
      'vigorousIntensityMinutes': 12,
      'floorsAscended': 11.2,
    };

Map<String, dynamic> _connectActivity() => {
      'activityId': 17000000001,
      'activityName': 'Morning Run',
      'startTimeGMT': '2026-12-10 07:00:00',
      'startTimeLocal': '2026-12-10 08:00:00',
      'activityType': {'typeId': 1, 'typeKey': 'running'},
      'distance': 10012.5,
      'duration': 3000.0,
      'elapsedDuration': 3100.0,
      'elevationGain': 85.0,
      'averageSpeed': 3.337,
      'averageHR': 151.0,
      'maxHR': 176.0,
      'calories': 640.0,
      'aerobicTrainingEffect': 3.4,
      'anaerobicTrainingEffect': 1.2,
      'vO2MaxValue': 54.0,
    };

GarminDayInput _connectDay() => GarminDayInput.fromGarminConnectJson(
      date: '2026-12-10',
      summary: _connectSummary(),
      hrv: _connectHrv(),
      sleep: _connectSleep(),
      workouts: [GarminWorkoutInput.fromGarminConnectJson(_connectActivity())],
    );

GarminDayInput _oldConnectDay() => GarminDayInput.fromGarminConnectJson(
      date: '2026-12-10',
      summary: {'totalSteps': 9000, 'restingHeartRate': 52},
      hrv: {
        'hrvSummary': {'lastNightAvg': 48},
      },
      sleep: {
        'dailySleepDTO': {'sleepTimeSeconds': 26400},
      },
      workouts: [
        GarminWorkoutInput.fromGarminConnectJson({
          'activityId': 1,
          'startTimeGMT': '2026-12-10 07:00:00',
          'duration': 1800.0,
          'activityType': {'typeKey': 'cycling'},
        }),
      ],
    );

// GDPR export rows with the same values in GDPR shape / units.
Map<String, dynamic> _gdprUds() => {
      'calendarDate': '2026-12-10',
      'totalSteps': 9000,
      'restingHeartRate': 52,
      'moderateIntensityMinutes': 25,
      'vigorousIntensityMinutes': 12,
      'floorsAscendedInMeters': 34.1376, // 11.2 floors × 3.048 m
      'bodyBattery': {
        'chargedValue': 64,
        'drainedValue': 70,
        'bodyBatteryStatList': [
          {'bodyBatteryStatType': 'HIGHEST', 'statsValue': 92},
          {'bodyBatteryStatType': 'LOWEST', 'statsValue': 18},
          {'bodyBatteryStatType': 'WAKEUP', 'statsValue': 88},
        ],
      },
      'allDayStress': {
        'aggregatorList': [
          {
            'type': 'TOTAL',
            'averageStressLevel': 31,
            'restDuration': 30000,
            'lowDuration': 12000,
            'mediumDuration': 4200,
            'highDuration': 900,
          },
          {'type': 'AWAKE', 'averageStressLevel': 40, 'restDuration': 1},
        ],
      },
    };

Map<String, dynamic> _gdprSleep() => {
      'calendarDate': '2026-12-10',
      'sleepStartTimestampGMT': '2026-12-09T22:30:00.0',
      'sleepEndTimestampGMT': '2026-12-10T05:55:00.0',
      'deepSleepSeconds': 5400,
      'lightSleepSeconds': 15000,
      'remSleepSeconds': 6000,
      'awakeSleepSeconds': 900,
      'averageRespiration': 14.5,
      'lowestRespiration': 11.0,
      'highestRespiration': 19.0,
      'avgSleepStress': 17.5,
      'avgSkinTempDeviationC': 0.4,
      'restlessMomentsCount': 37,
      'spo2SleepSummary': {'averageSPO2': 95.0, 'lowestSPO2': 88},
      'sleepScores': {
        'overallScore': 81,
        'qualityScore': 77,
        'durationScore': 85,
        'recoveryScore': 70,
        'deepScore': 90,
        'remScore': 88,
        'lightScore': 60,
        'awakeningsCountScore': 55,
        'awakeTimeScore': 66,
        'restfulnessScore': 72,
        'interruptionsScore': 50,
        'feedback': 'POSITIVE_DEEP',
      },
    };

Map<String, dynamic> _gdprHrv() => {
      'hrvSummary': {
        'calendarDate': '2026-12-10',
        'weeklyAvg': 52,
        'lastNightAvg': 48,
        'lastNight5MinHigh': 71,
        'baseline': {'lowUpper': 41, 'balancedLow': 45, 'balancedUpper': 60},
        'status': 'UNBALANCED',
      },
    };

Map<String, dynamic> _gdprActivity() => {
      'activityId': 17000000001,
      'name': 'Morning Run',
      'activityType': 'running',
      'startTimeGmt': 1796886000000.0,
      'startTimeLocal': 1796889600000.0,
      'duration': 3000000.0,
      'distance': 1001250.0,
      'elevationGain': 8500.0, // cm
      'avgSpeed': 0.3337, // cm/ms
      'avgHr': 151.0,
      'maxHr': 176.0,
      'calories': 640.0,
      'aerobicTrainingEffect': 3.4,
      'anaerobicTrainingEffect': 1.2,
      'vO2MaxValue': 54.0,
    };

List<GarminDayInput> _gdprDays({bool old = false}) => parseGarminGdprExport(
      udsRecords: [
        old ? {'calendarDate': '2026-12-10', 'totalSteps': 9000} : _gdprUds(),
      ],
      sleepRecords: [
        old
            ? {
                'calendarDate': '2026-12-10',
                'deepSleepSeconds': 5400,
                'lightSleepSeconds': 15000,
                'remSleepSeconds': 6000,
              }
            : _gdprSleep(),
      ],
      hrvRecords: [
        old
            ? {
                'hrvSummary': {
                  'calendarDate': '2026-12-10',
                  'lastNightAvg': 48
                },
              }
            : _gdprHrv(),
      ],
      activityRecords: [
        {
          'summarizedActivitiesExport': [
            old
                ? {
                    'activityId': 2,
                    'activityType': 'running',
                    'startTimeGmt': 1796886000000.0,
                    'duration': 3000000.0,
                  }
                : _gdprActivity(),
          ],
        },
      ],
    );

void _expectHrv(GarminHrvDetails? h) {
  expect(h, isNotNull);
  expect(h!.status, 'unbalanced');
  expect(h.statusCode, 2);
  expect(h.weeklyAvgMs, 52.0);
  expect(h.lastNight5MinHighMs, 71.0);
  expect(h.baselineLowUpperMs, 41.0);
  expect(h.baselineBalancedLowMs, 45.0);
  expect(h.baselineBalancedUpperMs, 60.0);
}

void _expectSleepVitals(GarminSleepDetails? s) {
  expect(s, isNotNull);
  expect(s!.respRateLowest, 11.0);
  expect(s.respRateHighest, 19.0);
  expect(s.spo2Lowest, 88.0);
  expect(s.avgSleepStress, 17.5);
  expect(s.restlessMomentsCount, 37);
}

void _expectDaily(GarminDailyDetails? d) {
  expect(d, isNotNull);
  expect(d!.bodyBatteryCharged, 64.0);
  expect(d.bodyBatteryDrained, 70.0);
  expect(d.bodyBatteryAtWake, 88.0);
  expect(d.stressRestSec, 30000);
  expect(d.stressLowSec, 12000);
  expect(d.stressMediumSec, 4200);
  expect(d.stressHighSec, 900);
  expect(d.intensityMinutesModerate, 25);
  expect(d.intensityMinutesVigorous, 12);
  expect(d.floorsClimbed, closeTo(11.2, 1e-9));
}

void _expectActivity(GarminWorkoutInput w) {
  expect(w.activityName, 'Morning Run');
  expect(w.elevationGainM, closeTo(85.0, 1e-9));
  expect(w.averageSpeedMps, closeTo(3.337, 1e-9));
  expect(w.aerobicTrainingEffect, 3.4);
  expect(w.anaerobicTrainingEffect, 1.2);
  expect(w.vo2MaxValue, 54.0);
}

void _expectAllNull(GarminDayInput d) {
  expect(d.hrvDetails, isNull);
  expect(d.sleepDetails, isNull);
  expect(d.dailyDetails, isNull);
  for (final w in d.workouts) {
    expect(w.activityName, isNull);
    expect(w.elevationGainM, isNull);
    expect(w.averageSpeedMps, isNull);
    expect(w.aerobicTrainingEffect, isNull);
    expect(w.anaerobicTrainingEffect, isNull);
    expect(w.vo2MaxValue, isNull);
  }
}

void main() {
  group('Garmin Connect parser', () {
    test('HRV status, weekly average, baseline band and 5-min high', () {
      _expectHrv(_connectDay().hrvDetails);
    });

    test('sleep respiration, SpO2, skin temp, sleep stress, restless moments',
        () {
      final d = _connectDay();
      _expectSleepVitals(d.sleepDetails);
      // The existing day-level fields keep working alongside.
      expect(d.respRate, 14.5);
      expect(d.skinTempDeltaC, 0.4);
      expect(d.spo2Avg, 95.0);
    });

    test('sleep sub-scores: Connect qualifiers, no fake numeric scores', () {
      final sub = _connectDay().sleepDetails!.subScores!;
      expect(sub.qualifiers, {
        'totalDuration': 'GOOD',
        'stress': 'FAIR',
        'remPercentage': 'EXCELLENT',
      });
      // remPercentage.value is a percentage, not a score: must stay null.
      expect(sub.rem, isNull);
      expect(sub.duration, isNull);
    });

    test('daily Body Battery, stress buckets, intensity minutes, floors', () {
      _expectDaily(_connectDay().dailyDetails);
    });

    test('activity name, elevation, speed, training effects, VO2max', () {
      final w = _connectDay().workouts.single;
      _expectActivity(w);
      expect(w.sport, 'running');
      expect(w.id, '17000000001');
      expect(w.endMs - w.startMs, 3100000);
      expect(w.distanceMeters, 10012.5);
    });

    test('old payload without the new fields: every new field is null', () {
      _expectAllNull(_oldConnectDay());
    });

    test('implausible values are dropped, not clamped', () {
      final d = GarminDayInput.fromGarminConnectJson(
        date: '2026-12-10',
        hrv: {
          'hrvSummary': {'status': 'NONE', 'weeklyAvg': 0, 'baseline': null},
        },
        sleep: {
          'dailySleepDTO': {
            'lowestRespirationValue': 2,
            'lowestSpO2Value': -1,
            'avgSleepStress': -2,
          },
        },
        summary: {'bodyBatteryChargedValue': 140, 'highStressDuration': -5},
      );
      _expectAllNull(d);
    });
  });

  group('GDPR export parser delivers the same fields', () {
    test('HRV', () => _expectHrv(_gdprDays().single.hrvDetails));
    test('sleep vitals',
        () => _expectSleepVitals(_gdprDays().single.sleepDetails));

    test('numeric sleep sub-scores', () {
      final sub = _gdprDays().single.sleepDetails!.subScores!;
      expect(sub.duration, 85.0);
      expect(sub.quality, 77.0);
      expect(sub.recovery, 70.0);
      expect(sub.deep, 90.0);
      expect(sub.rem, 88.0);
      expect(sub.light, 60.0);
      expect(sub.awakeningsCount, 55.0);
      expect(sub.awakeTime, 66.0);
      expect(sub.restfulness, 72.0);
      expect(sub.interruptions, 50.0);
      expect(sub.stress, isNull);
    });

    test('daily extras', () => _expectDaily(_gdprDays().single.dailyDetails));

    test('activity extras (cm and cm/ms converted)', () {
      _expectActivity(_gdprDays().single.workouts.single);
    });

    test('old export rows: every new field is null', () {
      _expectAllNull(_gdprDays(old: true).single);
    });
  });

  group('pipeline and coach export carry the values', () {
    test('evaluateGarminHistory exposes details and workout extras', () {
      final report = evaluateGarminHistory([_connectDay()], profile: _profile);
      final ev = report.days.single;
      _expectHrv(ev.hrvDetails);
      _expectSleepVitals(ev.sleepDetails);
      _expectDaily(ev.dailyDetails);
      final w = ev.workouts.single;
      expect(w.activityName, 'Morning Run');
      expect(w.vo2MaxValue, 54.0);
      expect(w.aerobicTrainingEffect, 3.4);

      final json = ev.toJson();
      expect((json['garmin_hrv'] as Map)['status'], 'unbalanced');
      expect((json['garmin_sleep'] as Map)['restless_moments_count'], 37);
      expect((json['garmin_daily'] as Map)['stress_high_sec'], 900);
      expect((json['workouts'] as List).single.containsKey('activity_name'),
          isFalse);
    });

    test('old data: evaluation carries nulls and adds no JSON keys', () {
      final ev = evaluateGarminHistory([_oldConnectDay()], profile: _profile)
          .days
          .single;
      expect(ev.hrvDetails, isNull);
      expect(ev.sleepDetails, isNull);
      expect(ev.dailyDetails, isNull);
      final json = ev.toJson();
      expect(json.containsKey('garmin_hrv'), isFalse);
      expect(json.containsKey('garmin_sleep'), isFalse);
      expect(json.containsKey('garmin_daily'), isFalse);
      expect((json['workouts'] as List).single.containsKey('activity_name'),
          isFalse);
    });

    test('duplicate day records merge detail fields field by field', () {
      final a = GarminDayInput(
        date: '2026-12-10',
        steps: 100,
        hrvDetails: const GarminHrvDetails(status: 'low'),
        dailyDetails: const GarminDailyDetails(floorsClimbed: 3),
      );
      final b = GarminDayInput(
        date: '2026-12-10',
        steps: 200,
        hrvDetails: const GarminHrvDetails(weeklyAvgMs: 50),
        sleepDetails: const GarminSleepDetails(respRateLowest: 12),
      );
      final ev = evaluateGarminHistory([a, b], profile: _profile).days.single;
      expect(ev.hrvDetails!.status, 'low');
      expect(ev.hrvDetails!.weeklyAvgMs, 50.0);
      expect(ev.sleepDetails!.respRateLowest, 12.0);
      expect(ev.dailyDetails!.floorsClimbed, 3.0);
    });

    test('history coach export emits metric rows and session extras', () {
      final days = [_connectDay()];
      final report = evaluateGarminHistory(days, profile: _profile);
      final export = exportGarminHistoryForCoach(rawDays: days, report: report);
      final m = {for (final r in export.metrics) r.key: r.value};
      expect(m['garmin_hrv_status'], 2.0);
      expect(m['hrv_weekly_avg'], 52.0);
      expect(m['hrv_baseline_balanced_upper'], 60.0);
      expect(m['sleep_resp_min'], 11.0);
      expect(m['sleep_resp_max'], 19.0);
      expect(m['sleep_spo2_min'], 88.0);
      expect(m['sleep_stress_avg'], 17.5);
      expect(m['restless_moments'], 37.0);
      expect(m['body_battery_at_wake'], 88.0);
      expect(m['stress_high_sec'], 900.0);
      expect(m['intensity_min_vigorous'], 12.0);
      expect(m['floors_climbed'], closeTo(11.2, 1e-9));
      final s = export.sessions.single.toMap();
      expect(s.containsKey('activity_name'), isFalse);
      expect(s['elevation_gain_m'], 85.0);
      expect(s['aerobic_te'], 3.4);
      expect(s['anaerobic_te'], 1.2);
      expect(s['vo2max'], 54.0);
    });

    test('GDPR sub-scores reach the coach export', () {
      final days = _gdprDays();
      final report = evaluateGarminHistory(days, profile: _profile);
      final export = exportGarminHistoryForCoach(rawDays: days, report: report);
      final m = {for (final r in export.metrics) r.key: r.value};
      expect(m['garmin_sleep_duration_score'], 85.0);
      expect(m['garmin_sleep_quality_score'], 77.0);
      expect(m['garmin_sleep_recovery_score'], 70.0);
      expect(m['average_speed_mps'], isNull);
      expect(export.sessions.single.toMap()['average_speed_mps'],
          closeTo(3.337, 1e-6));
    });

    test('live day coach export emits the same metric rows', () {
      final day = _connectDay();
      final snap = evaluateGarminToday(
        day,
        baselines: const GarminPersonalBaselines(),
        profile: _profile,
      );
      final export = exportGarminDayForCoach(input: day, snapshot: snap);
      final keys = {for (final r in export.metrics) r.key};
      expect(
          keys,
          containsAll([
            'garmin_hrv_status',
            'sleep_resp_min',
            'body_battery_charged',
            'floors_climbed',
          ]));
      expect(export.sessions.single.toMap()['vo2max'], 54.0);
    });

    test('old data: coach export has none of the new keys', () {
      final days = [_oldConnectDay()];
      final report = evaluateGarminHistory(days, profile: _profile);
      final export = exportGarminHistoryForCoach(rawDays: days, report: report);
      final keys = {for (final r in export.metrics) r.key};
      for (final k in [
        'garmin_hrv_status',
        'sleep_resp_min',
        'restless_moments',
        'body_battery_charged',
        'floors_climbed',
      ]) {
        expect(keys, isNot(contains(k)));
      }
      expect(export.sessions.single.toMap().containsKey('vo2max'), isFalse);
    });
  });

  group('persistence round trip', () {
    test('fromJson applies the parser ranges', () {
      expect(GarminHrvDetails.fromJson({'weekly_avg_ms': 900}), isNull);
      expect(
          GarminSleepDetails.fromJson(
              {'resp_rate_lowest': 1, 'spo2_lowest': 20}),
          isNull);
      expect(GarminSleepSubScores.fromJson({'rem': 140}), isNull);
      expect(
          GarminDailyDetails.fromJson(
              {'body_battery_charged': 300, 'stress_rest_sec': -1}),
          isNull);
      expect(
          GarminDailyDetails.fromJson({'stress_rest_sec': 60})!.stressRestSec,
          60);
    });

    test('toJson/fromJson restore every field', () {
      final d = _gdprDays().single;
      expect(GarminHrvDetails.fromJson(d.hrvDetails!.toJson())!.toJson(),
          d.hrvDetails!.toJson());
      expect(GarminSleepDetails.fromJson(d.sleepDetails!.toJson())!.toJson(),
          d.sleepDetails!.toJson());
      expect(GarminDailyDetails.fromJson(d.dailyDetails!.toJson())!.toJson(),
          d.dailyDetails!.toJson());
      final c = _connectDay().sleepDetails!;
      expect(GarminSleepDetails.fromJson(c.toJson())!.subScores!.qualifiers,
          c.subScores!.qualifiers);
      expect(GarminHrvDetails.fromJson(const {}), isNull);
    });
  });

  group('review fixes', () {
    test('the coach export never contains the activity name', () {
      final days = [_connectDay()];
      final report = evaluateGarminHistory(days, profile: _profile);
      final hist = exportGarminHistoryForCoach(rawDays: days, report: report);
      final live = exportGarminDayForCoach(
        input: days.single,
        snapshot: evaluateGarminToday(days.single,
            baselines: const GarminPersonalBaselines(), profile: _profile),
      );
      for (final e in [hist, live]) {
        final text = jsonEncode(e.toJson());
        expect(text, isNot(contains('Morning Run')));
        expect(text, isNot(contains('activity_name')));
      }
      expect(jsonEncode(report.toJson()), isNot(contains('Morning Run')));
      // Still on the Dart model for the app.
      expect(report.days.single.workouts.single.activityName, 'Morning Run');
    });

    test('old-shaped day (resp, SpO2, skin temp only): output unchanged', () {
      final sleep = {
        'dailySleepDTO': {
          'sleepTimeSeconds': 26400,
          'averageRespirationValue': 14.5,
          'averageSpO2Value': 95.0,
          'avgSkinTempDeviationC': 0.4,
        },
      };
      final parsed = GarminDayInput.fromGarminConnectJson(
        date: '2026-12-10',
        summary: {'totalSteps': 9000, 'restingHeartRate': 52},
        sleep: sleep,
      );
      expect(parsed.sleepDetails, isNull);
      expect(parsed.hrvDetails, isNull);
      expect(parsed.dailyDetails, isNull);
      // The same day as it was built before the detail fields existed.
      final before = GarminDayInput(
        date: '2026-12-10',
        restingHr: 52,
        respRate: 14.5,
        skinTempDeltaC: 0.4,
        spo2Avg: 95.0,
        steps: 9000,
        sleep: GarminSleepInput.fromGarminConnectJson(sleep),
      );
      String evalJson(GarminDayInput d) => jsonEncode(
          evaluateGarminHistory([d], profile: _profile).days.single.toJson());
      String coachJson(GarminDayInput d) {
        final r = evaluateGarminHistory([d], profile: _profile);
        return jsonEncode(
            exportGarminHistoryForCoach(rawDays: [d], report: r).toJson());
      }

      expect(evalJson(parsed), evalJson(before));
      expect(coachJson(parsed), coachJson(before));
      final keys = [
        for (final r in exportGarminHistoryForCoach(
          rawDays: [parsed],
          report: evaluateGarminHistory([parsed], profile: _profile),
        ).metrics)
          r.key,
      ];
      expect(keys.toSet().length, keys.length, reason: 'no duplicate rows');
      for (final k in ['sleep_resp_avg', 'sleep_spo2_avg', 'skin_temp_dev_c']) {
        expect(keys, isNot(contains(k)));
      }
    });

    test('tryFromGarminConnectJson returns null without a start time', () {
      final noStart = {
        'activityId': 9,
        'duration': 1800.0,
        'activityType': {'typeKey': 'running'},
      };
      expect(GarminWorkoutInput.tryFromGarminConnectJson(noStart), isNull);
      expect(() => GarminWorkoutInput.fromGarminConnectJson(noStart),
          throwsFormatException);
      final ok =
          GarminWorkoutInput.tryFromGarminConnectJson(_connectActivity());
      expect(ok!.startMs, greaterThan(0));
    });

    test('awakeCount and restlessness are not read as sub-scores', () {
      final sub = GarminSleepSubScores.fromGarminJson({
        'awakeCount': 3,
        'restlessness': 40,
        'restlessnessScore': 40,
      });
      expect(sub, isNull);
    });

    test('-1 placeholder falls back to the GDPR stress aggregator', () {
      final d = GarminDailyDetails.fromGarminJson({
        'restStressDuration': -1,
        'highStressDuration': -1,
        'allDayStress': {
          'aggregatorList': [
            {'type': 'TOTAL', 'restDuration': 30000, 'highDuration': 900},
          ],
        },
      })!;
      expect(d.stressRestSec, 30000);
      expect(d.stressHighSec, 900);
      expect(
          GarminDailyDetails.fromGarminJson({'lowStressDuration': -1}), isNull);
    });

    test('GDPR sleep details come only from the longest session', () {
      final days = parseGarminGdprExport(sleepRecords: [
        {
          'calendarDate': '2026-12-10',
          'sleepTimeSeconds': 26400,
          'lowestRespiration': 11.0,
        },
        {
          'calendarDate': '2026-12-10',
          'sleepTimeSeconds': 1800,
          'highestRespiration': 25.0,
          'restlessMomentsCount': 5,
          'lowestRespiration': 9.0,
        },
      ]);
      final s = days.single.sleepDetails!;
      expect(s.respRateLowest, 11.0);
      expect(s.respRateHighest, isNull);
      expect(s.restlessMomentsCount, isNull);
    });
  });
}
