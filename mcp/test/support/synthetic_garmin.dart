// Deterministic synthetic Garmin Connect payloads for tests. No real person's
// data: values come from a seeded generator around textbook averages.

import 'dart:math' as math;

import 'package:health_mcp/health_mcp.dart';
import 'package:openstrap_analytics/garmin.dart';

/// Raw Connect-style payloads for one day, shaped like the real endpoints.
class SyntheticDay {
  final String date;
  final Map<String, dynamic> summary;
  final Map<String, dynamic> heartRates;
  final Map<String, dynamic> hrv;
  final Map<String, dynamic> sleep;
  final Map<String, dynamic> respiration;
  final Map<String, dynamic> trainingReadiness;
  final List<Map<String, dynamic>> activities;
  const SyntheticDay({
    required this.date,
    required this.summary,
    required this.heartRates,
    required this.hrv,
    required this.sleep,
    required this.respiration,
    required this.trainingReadiness,
    required this.activities,
  });
}

/// [days] consecutive days ending on [endDate]. When [sickFrom] is set, the
/// nights from that date on drift in the illness direction (RHR, resp and
/// temp up, HRV down), so the Körper-Check / illness flags have something to
/// find.
List<SyntheticDay> syntheticDays({
  required String endDate,
  int days = 45,
  int seed = 7,
  String? sickFrom,
}) {
  final rnd = math.Random(seed);
  double noise(double sd) => (rnd.nextDouble() * 2 - 1) * sd;
  final end = DateTime.parse('${endDate}T00:00:00Z');
  final out = <SyntheticDay>[];
  for (var i = days - 1; i >= 0; i--) {
    final day = end.subtract(Duration(days: i));
    final date = formatDate(day);
    final sick = sickFrom != null && date.compareTo(sickFrom) >= 0;
    final sickDays = sick
        ? day.difference(DateTime.parse('${sickFrom}T00:00:00Z')).inDays + 1
        : 0;
    final rhr = 52 + noise(1.5) + (sick ? 4.0 + 2.0 * sickDays : 0);
    final hrvMs = 62 + noise(5) - (sick ? 12.0 + 4.0 * sickDays : 0);
    final resp = 14.0 + noise(0.3) + (sick ? 1.5 + 0.5 * sickDays : 0);
    final temp = 0.0 + noise(0.15) + (sick ? 0.6 + 0.2 * sickDays : 0);

    // Sleep 23:00 -> 06:45 UTC (start on the previous calendar day).
    final sleepStart = day.subtract(const Duration(hours: 1)).millisecondsSinceEpoch;
    final sleepEnd = day.add(const Duration(hours: 6, minutes: 45)).millisecondsSinceEpoch;
    String iso(int ms) {
      final s = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();
      return s.substring(0, s.length - 1); // Garmin GMT strings have no 'Z'.
    }

    final levels = <Map<String, dynamic>>[];
    var t = sleepStart;
    var k = 0;
    const cycle = [1, 0, 1, 2]; // light, deep, light, rem
    while (t < sleepEnd) {
      final len = (20 + (k % 3) * 10) * 60000;
      final e = math.min(t + len, sleepEnd);
      levels.add({'startGMT': iso(t), 'endGMT': iso(e), 'activityLevel': cycle[k % 4]});
      t = e;
      k++;
    }
    levels.insert(2, {
      'startGMT': iso(sleepStart + 50 * 60000),
      'endGMT': iso(sleepStart + 55 * 60000),
      'activityLevel': 3,
    });

    final sleepHr = <Map<String, dynamic>>[
      for (var m = sleepStart; m < sleepEnd; m += 120000)
        {'startGMT': iso(m), 'value': (rhr + 3 + noise(2)).round()},
    ];
    final dayHr = <List<dynamic>>[
      for (var m = sleepEnd; m < day.add(const Duration(hours: 22)).millisecondsSinceEpoch; m += 120000)
        [m, (rhr + 22 + noise(8)).round()],
    ];
    final hrvReadings = <Map<String, dynamic>>[
      for (var m = sleepStart; m < sleepEnd; m += 300000)
        {'readingTimeGMT': iso(m), 'hrvValue': (hrvMs + noise(8)).round()},
    ];

    final activities = <Map<String, dynamic>>[];
    if (day.weekday == DateTime.tuesday || day.weekday == DateTime.saturday) {
      final begin = day.add(const Duration(hours: 17)).millisecondsSinceEpoch;
      activities.add({
        'activityId': 1000 + i,
        'startTimeLocal': '$date 18:00:00',
        'beginTimestamp': begin,
        'duration': 2700.0,
        'activityType': {'typeKey': 'running'},
        // Garmin auto-names activities after the place: must never leave the
        // client (see the privacy tests).
        'activityName': 'Sampletown Running',
        'calories': 520.0,
        'distance': 8100.0,
        'averageHR': 148.0,
        'maxHR': 172.0,
        // Detail stream, as /activity-service/activity/{id}/details returns.
        '_details': {
          'metricDescriptors': [
            {'key': 'directTimestamp', 'metricsIndex': 0},
            {'key': 'directHeartRate', 'metricsIndex': 1},
          ],
          'activityDetailMetrics': [
            for (var s = 0; s < 2700; s += 5)
              {
                'metrics': [begin + s * 1000, 120 + 40 * math.sin(s / 900) + 10],
              },
          ],
        },
      });
    }

    out.add(SyntheticDay(
      date: date,
      summary: {
        'restingHeartRate': rhr.round(),
        'averageStressLevel': 28 + noise(6).round(),
        'maxStressLevel': 85,
        'stressQualifier': 'BALANCED',
        'bodyBatteryLowestValue': 22 + noise(5).round(),
        'bodyBatteryHighestValue': 88 + noise(5).round(),
        'bodyBatteryMostRecentValue': 47,
        'bodyBatteryAtWakeTime': 86,
        'bodyBatteryChargedValue': 61,
        'bodyBatteryDrainedValue': 64,
        'totalSteps': 9000 + noise(2500).round(),
        'totalKilocalories': 2550,
        'activeKilocalories': 640,
        'averageSpo2': 96 + noise(1),
        'minHeartRate': rhr.round() - 3,
        'maxHeartRate': 168,
      },
      heartRates: {'restingHeartRate': rhr.round(), 'heartRateValues': dayHr},
      hrv: {
        'hrvSummary': {
          'lastNightAvg': hrvMs.round(),
          'weeklyAvg': 61,
          'status': sick ? 'UNBALANCED' : 'BALANCED',
          'baseline': {'balancedLow': 55, 'balancedUpper': 70},
        },
        'hrvReadings': hrvReadings,
      },
      sleep: {
        'dailySleepDTO': {
          'sleepStartTimestampGMT': sleepStart,
          'sleepEndTimestampGMT': sleepEnd,
          'sleepStartTimestampLocal': sleepStart + 3600000,
          'sleepTimeSeconds': 7 * 3600 + 30 * 60,
          'averageRespirationValue': double.parse(resp.toStringAsFixed(1)),
          'avgSkinTempDeviationC': double.parse(temp.toStringAsFixed(2)),
          'averageSpO2Value': 95,
          'avgSleepStress': 14,
          'sleepScores': {
            'overall': {'value': 80 + noise(6).round(), 'qualifierKey': 'GOOD'},
          },
          'sleepNeed': {'actual': 470},
        },
        'sleepLevels': levels,
        'sleepHeartRate': sleepHr,
        'bodyBatteryChange': 58,
      },
      respiration: {'avgSleepRespirationValue': double.parse(resp.toStringAsFixed(1))},
      trainingReadiness: {
        'score': 70 + noise(10).round(),
        'level': 'MODERATE',
        'feedbackShort': 'RECOVERED',
        'inputContext': 'AFTER_WAKEUP_RESET',
      },
      activities: activities,
    ));
  }
  return out;
}

DayRecord syntheticRecord(SyntheticDay d, {int fetchedAtMs = 0}) {
  final workouts = [
    for (final a in d.activities)
      GarminWorkoutInput(
        id: a['activityId'].toString(),
        sport: (a['activityType'] as Map)['typeKey'] as String,
        startMs: a['beginTimestamp'] as int,
        endMs: (a['beginTimestamp'] as int) + ((a['duration'] as double) * 1000).round(),
        hrSeries: GarminConnectClient.extractActivityHr(a['_details'] as Map<String, dynamic>),
        garminCaloriesKcal: a['calories'] as double,
        distanceMeters: a['distance'] as double,
        avgHr: a['averageHR'] as double,
        maxHr: a['maxHR'] as double,
      ),
  ];
  return DayRecord(
    input: GarminDayInput.fromGarminConnectJson(
      date: d.date,
      summary: d.summary,
      heartRates: d.heartRates,
      hrv: d.hrv,
      sleep: d.sleep,
      respiration: d.respiration,
      trainingReadiness: d.trainingReadiness,
      workouts: workouts,
    ),
    extras: extractGarminExtras(
      summary: d.summary,
      hrv: d.hrv,
      sleep: d.sleep,
      trainingReadiness: d.trainingReadiness,
    ),
    source: 'garmin_connect',
    fetchedAtMs: fetchedAtMs,
  );
}

/// A [GarminSource] that serves [days] without any network.
class FakeGarminSource implements GarminSource {
  final Map<String, SyntheticDay> byDate;
  final List<(String, String)> calls = [];
  Object? failWith;
  @override
  bool signedIn = true;

  FakeGarminSource(List<SyntheticDay> days) : byDate = {for (final d in days) d.date: d};

  @override
  Future<GarminFetchResult> fetchRange(String start, String end,
      {Set<String> skipActivityIds = const {}, bool strictNocturnalOnly = true}) async {
    calls.add((start, end));
    if (failWith != null) throw failWith!;
    final s = DateTime.parse('${start}T00:00:00Z');
    final e = DateTime.parse('${end}T00:00:00Z');
    final out = <DayRecord>[];
    for (var d = s; !d.isAfter(e); d = d.add(const Duration(days: 1))) {
      final sd = byDate[formatDate(d)];
      if (sd != null) out.add(syntheticRecord(sd, fetchedAtMs: 1));
    }
    return GarminFetchResult(
      out,
      const GarminUserMeta(displayName: 'synthetic', gender: 'male', ageYears: 35),
      GarminSyncDiagnostics(
        syncedAtMs: 1,
        daysRequested: e.difference(s).inDays + 1,
        daysReceived: out.length,
        fromDate: start,
        toDate: end,
        sleepDays: out.length,
        hrvDays: out.length,
        hrDays: out.length,
        workoutsFetched: 0,
      ),
    );
  }
}
