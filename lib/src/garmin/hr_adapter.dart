// Garmin HR stream & workout adapter.
//
// Bridges Garmin's native heart-rate sampling cadences (typically 2-minute
// all-day monitoring + 1 Hz FIT workouts) into OpenStrap's published HR
// algorithms without fabricating across off-wrist gaps:
//   - Per-minute waking HR series (for `banisterTrimp`, `dailyQuietWakingHrr`,
//     `strainScoreFromSeries`, `strainCurveFromSeries`)
//   - Cadence-aware `nocturnalRhr` (120 s cadence is natively within
//     `maxSupportedCadenceSec = 300`)
//   - Day vs. night `hrDip`
//   - Per-workout TRIMP, `HeartRateZones.timeInZone`, `hrRecovery`,
//     `Calories.estimateBoutCalories`, and optional chest-strap `hrvTime`.

import '../onehz/clinical/hrv_time.dart' show HrvTime, hrvTime;
import '../onehz/clinical/load_trimp.dart' show StrainScorer;
import '../onehz/clinical/nocturnal.dart'
    show HrDip, NocturnalRhr, hrDip, nocturnalRhr;
import '../onehz/foundations/rr_correction.dart' show correctRr;
import '../onehz/types.dart' show HrSample, Metric, Sex, Tier;
import '../onehz/util.dart' show round6;
import '../onehz/workout/calories.dart' show Calories;
import '../onehz/workout/hr_recovery.dart' show HrRecovery, hrRecovery;
import '../onehz/workout/hr_zones.dart'
    show HeartRateZones, TimeInHeartRateZone;
import 'models.dart';

/// Waking per-minute HR series derived from Garmin all-day + workout streams.
class GarminWakingHrSeries {
  /// Mean bpm per covered waking minute (ordered chronologically). Only valid
  /// worn minutes are included — gaps are never interpolated.
  final List<double> hrPerMin;

  /// Minute epoch index (`tsMs ~/ 60000`) for each entry in [hrPerMin].
  final List<int> minuteBuckets;

  /// Fraction of expected 16-hour waking day (960 min) covered, clamped 0..1.
  final double coverage;

  /// Measured median sampling cadence (seconds) of the underlying day HR
  /// stream, if measurable.
  final double? cadenceSec;

  const GarminWakingHrSeries({
    required this.hrPerMin,
    required this.minuteBuckets,
    required this.coverage,
    this.cadenceSec,
  });

  int get coveredMinutes => hrPerMin.length;
}

/// Analytics output for one Garmin workout.
class GarminWorkoutSummary {
  final String? id;
  final String sport;
  final int startMs;
  final int endMs;
  final double durationMin;
  final double? avgHr;
  final double? maxHr;
  final Metric<double> trimp;
  final TimeInHeartRateZone? timeInZone;
  final Metric<HrRecovery> hrRecovery;
  final double? estimatedKcal;
  final bool usedDefaultCalorieAnchors;
  final Metric<HrvTime>? chestStrapHrv;

  /// Garmin activity extras carried through from [GarminWorkoutInput].
  /// [activityName] is not written by [toJson]: Garmin's auto names
  /// ("<City> <Sport>") reveal the home city, so it stays Dart-only.
  final String? activityName;
  final double? elevationGainM;
  final double? averageSpeedMps;
  final double? aerobicTrainingEffect;
  final double? anaerobicTrainingEffect;
  final double? vo2MaxValue;

  const GarminWorkoutSummary({
    this.id,
    required this.sport,
    required this.startMs,
    required this.endMs,
    required this.durationMin,
    this.avgHr,
    this.maxHr,
    required this.trimp,
    this.timeInZone,
    required this.hrRecovery,
    this.estimatedKcal,
    this.usedDefaultCalorieAnchors = false,
    this.chestStrapHrv,
    this.activityName,
    this.elevationGainM,
    this.averageSpeedMps,
    this.aerobicTrainingEffect,
    this.anaerobicTrainingEffect,
    this.vo2MaxValue,
  });

  Map<String, dynamic> toJson() => {
        if (id != null) 'id': id,
        'sport': sport,
        'start_ms': startMs,
        'end_ms': endMs,
        'duration_min': round6(durationMin),
        if (avgHr != null) 'avg_hr': round6(avgHr!),
        if (maxHr != null) 'max_hr': round6(maxHr!),
        'trimp': trimp.toJson(),
        if (timeInZone != null) 'zone_minutes': timeInZone!.toRoundedMinuteMap(),
        'hr_recovery': hrRecovery.toJson((v) => v.toJson()),
        if (estimatedKcal != null) 'estimated_kcal': round6(estimatedKcal!),
        if (estimatedKcal != null)
          'used_default_calorie_anchors': usedDefaultCalorieAnchors,
        if (chestStrapHrv != null)
          'chest_strap_hrv': chestStrapHrv!.toJson((v) => v.toJson()),
        if (elevationGainM != null) 'elevation_gain_m': round6(elevationGainM!),
        if (averageSpeedMps != null)
          'average_speed_mps': round6(averageSpeedMps!),
        if (aerobicTrainingEffect != null)
          'aerobic_training_effect': round6(aerobicTrainingEffect!),
        if (anaerobicTrainingEffect != null)
          'anaerobic_training_effect': round6(anaerobicTrainingEffect!),
        if (vo2MaxValue != null) 'vo2max_value': round6(vo2MaxValue!),
      };
}

/// Build an honest per-minute waking HR series from a [GarminDayInput].
///
/// Strategy:
/// 1. High-resolution workout HR samples take precedence inside each workout's
///    covered minutes (averaging all valid samples inside each 60 s bucket).
/// 2. Outside workout buckets, daily monitoring HR samples (typically 2-minute
///    cadence on Garmin Connect) populate their minute bucket — and when the
///    consecutive daily sample is at most [maxDailySlotMinutes] later (default
///    2 min, matching Garmin's 2-min monitoring bucket), the adjacent uncovered
///    minute inside that slot carries the slot's reading so 2-min cadence is
///    not artificially halved into 50 % coverage. Gaps larger than
///    [maxDailySlotMinutes] are NEVER filled.
/// 3. Minutes falling inside [day.sleep]'s `[startMs, endMs)` span are excluded
///    so waking-only strain (`dailyQuietWakingHrr`, `strainScoreFromSeries`)
///    matches OpenStrap's exact waking semantics.
GarminWakingHrSeries buildGarminWakingHr(
  GarminDayInput day, {
  int maxDailySlotMinutes = 2,
}) {
  final sleepStart = day.sleep?.startMs;
  final sleepEnd = day.sleep?.endMs;
  bool inSleep(int tsMs) =>
      sleepStart != null &&
      sleepEnd != null &&
      tsMs >= sleepStart &&
      tsMs < sleepEnd;

  // Step 1: accumulate high-res workout HR into 1-minute buckets.
  final workoutSums = <int, double>{};
  final workoutCounts = <int, int>{};
  for (final w in day.workouts) {
    for (final s in w.hrSeries) {
      if (!_isValidHr(s.value)) continue;
      if (inSleep(s.tsMs)) continue;
      final bucket = s.tsMs ~/ 60000;
      workoutSums[bucket] = (workoutSums[bucket] ?? 0.0) + s.value;
      workoutCounts[bucket] = (workoutCounts[bucket] ?? 0) + 1;
    }
  }

  // Step 2: accumulate daily monitoring HR into 1-minute buckets, without
  // overwriting higher-resolution workout buckets. Deduplicate by timestamp so
  // repeated samples never collapse cadence estimation to 0 s.
  final dailySums = <int, double>{};
  final dailyCounts = <int, int>{};
  final dailyByTs = <int, double>{};
  for (final s in day.hrSeries) {
    if (_isValidHr(s.value) && !inSleep(s.tsMs)) {
      dailyByTs[s.tsMs] = s.value;
    }
  }
  final validDaily = <GarminTimedValue>[
    for (final e in dailyByTs.entries) GarminTimedValue(e.key, e.value),
  ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));

  for (var i = 0; i < validDaily.length; i++) {
    final cur = validDaily[i];
    final b = cur.tsMs ~/ 60000;
    if (!workoutCounts.containsKey(b)) {
      dailySums[b] = (dailySums[b] ?? 0.0) + cur.value;
      dailyCounts[b] = (dailyCounts[b] ?? 0) + 1;
    }
    // Expand a regular 2-min Garmin slot (gap == 2 min) across its single
    // intermediate minute, never bridging real gaps.
    if (maxDailySlotMinutes >= 2 && i + 1 < validDaily.length) {
      final next = validDaily[i + 1];
      final nextB = next.tsMs ~/ 60000;
      final deltaMin = nextB - b;
      if (deltaMin > 1 && deltaMin <= maxDailySlotMinutes) {
        for (var m = b + 1; m < nextB; m++) {
          final midTs = m * 60000;
          if (inSleep(midTs)) continue;
          if (workoutCounts.containsKey(m) || dailyCounts.containsKey(m)) {
            continue;
          }
          dailySums[m] = cur.value;
          dailyCounts[m] = 1;
        }
      }
    }
  }

  final allBuckets = <int>{...workoutCounts.keys, ...dailyCounts.keys}.toList()
    ..sort();
  final hrPerMin = <double>[];
  for (final b in allBuckets) {
    if (workoutCounts.containsKey(b)) {
      hrPerMin.add(workoutSums[b]! / workoutCounts[b]!);
    } else {
      hrPerMin.add(dailySums[b]! / dailyCounts[b]!);
    }
  }

  final cadence = validDaily.length >= 2
      ? StrainScorer.medianIntervalSeconds(
          [for (final s in validDaily) s.tsMs / 1000.0],
        )
      : null;

  return GarminWakingHrSeries(
    hrPerMin: hrPerMin,
    minuteBuckets: allBuckets,
    coverage: (hrPerMin.length / 960.0).clamp(0.0, 1.0),
    cadenceSec: cadence,
  );
}

/// Compute cadence-aware nocturnal RHR from Garmin's overnight HR samples
/// using OpenStrap's [nocturnalRhr] (supports up to 300 s cadence, so Garmin's
/// 120 s monitoring stream works natively).
Metric<NocturnalRhr> garminNocturnalRhr(GarminDayInput day) {
  final sleepStart = day.sleep?.startMs;
  final sleepEnd = day.sleep?.endMs;
  if (sleepStart == null || sleepEnd == null || day.hrSeries.isEmpty) {
    return const Metric<NocturnalRhr>.absent(
      tier: Tier.high,
      inputs_used: ['garmin_hr_night'],
      note: 'need sleep window and nocturnal HR stream for lowest-30-min RHR',
    );
  }
  final nightByTs = <int, double>{};
  for (final s in day.hrSeries) {
    if (s.tsMs >= sleepStart && s.tsMs <= sleepEnd && _isValidHr(s.value)) {
      nightByTs[s.tsMs] = s.value;
    }
  }
  final night = <GarminTimedValue>[
    for (final e in nightByTs.entries) GarminTimedValue(e.key, e.value),
  ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));
  if (night.isEmpty) {
    return const Metric<NocturnalRhr>.absent(
      tier: Tier.high,
      inputs_used: ['garmin_hr_night'],
      note: 'no valid HR samples inside sleep window',
    );
  }
  return nocturnalRhr(
    [for (final s in night) s.value],
    tsSec: [for (final s in night) s.tsMs / 1000.0],
  );
}

/// Compute nocturnal HR dip % from Garmin's day vs. night HR samples.
///
/// Scales `minSamples` to the observed stream cadence (e.g. ≥ 15 samples at
/// 2-min cadence ≈ 30 min, vs 300 samples at 1 Hz ≈ 5 min) so sparse 2-min
/// Garmin monitoring streams aren't unfairly refused for lacking 300 samples.
Metric<HrDip> garminHrDip(GarminDayInput day) {
  final sleepStart = day.sleep?.startMs;
  final sleepEnd = day.sleep?.endMs;
  if (sleepStart == null || sleepEnd == null || day.hrSeries.isEmpty) {
    return const Metric<HrDip>.absent(
      tier: Tier.high,
      inputs_used: ['garmin_hr_day', 'garmin_hr_night'],
      note: 'need sleep window and all-day HR stream for HR dip',
    );
  }
  final dayHr = <double>[];
  final nightHr = <double>[];
  final byTs = <int, double>{};
  for (final s in day.hrSeries) {
    if (_isValidHr(s.value)) byTs[s.tsMs] = s.value;
  }
  final sorted = <GarminTimedValue>[
    for (final e in byTs.entries) GarminTimedValue(e.key, e.value),
  ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));

  for (final s in sorted) {
    if (s.tsMs >= sleepStart && s.tsMs < sleepEnd) {
      nightHr.add(s.value);
    } else {
      dayHr.add(s.value);
    }
  }
  final cadenceSec = sorted.length >= 2
      ? (StrainScorer.medianIntervalSeconds(
            [for (final s in sorted) s.tsMs / 1000.0],
          ) ??
          120.0)
      : 120.0;
  // Require at least 30 minutes of coverage on each side at the observed
  // cadence (capped below OpenStrap's 300-sample 1 Hz floor).
  final minSamples =
      cadenceSec <= 2.0 ? 300 : (1800.0 / cadenceSec).ceil().clamp(10, 300);
  return hrDip(dayHr, nightHr, minSamples: minSamples);
}

/// Evaluate one [GarminWorkoutInput] with OpenStrap's published workout math:
/// Banister TRIMP (exact timestamp-derived durations), 5-zone HR distribution,
/// post-exercise HR recovery (if tail present), Keytel calorie estimate, and
/// optional chest-strap HRV when raw RR intervals were recorded.
GarminWorkoutSummary evaluateGarminWorkout(
  GarminWorkoutInput workout, {
  required GarminProfile profile,
  required double? restingHr,
}) {
  final hrByTs = <int, double>{};
  for (final s in workout.hrSeries) {
    if (_isValidHr(s.value)) hrByTs[s.tsMs] = s.value;
  }
  final validHr = <GarminTimedValue>[
    for (final e in hrByTs.entries) GarminTimedValue(e.key, e.value),
  ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));

  final rawDurationMin =
      workout.endMs > workout.startMs ? (workout.endMs - workout.startMs) / 60000.0 : 0.0;
  final durationMin =
      (rawDurationMin.isFinite && rawDurationMin > 0) ? rawDurationMin : 0.0;
  final fallbackAvg =
      (workout.avgHr != null && _isValidHr(workout.avgHr!)) ? workout.avgHr : null;
  final fallbackMax =
      (workout.maxHr != null && _isValidHr(workout.maxHr!)) ? workout.maxHr : null;
  final avgHr = validHr.isNotEmpty
      ? validHr.fold<double>(0.0, (a, b) => a + b.value) / validHr.length
      : fallbackAvg;
  final streamPeak = validHr.isNotEmpty
      ? validHr.fold<double>(0.0, (a, b) => b.value > a ? b.value : a)
      : null;
  // Prefer max(streamPeak, workout.maxHr) so a sparser stream (e.g. 5 s) does
  // not underreport a real sprint peak recorded on the watch.
  final peakHr = (streamPeak != null && fallbackMax != null)
      ? (streamPeak > fallbackMax ? streamPeak : fallbackMax)
      : (streamPeak ?? fallbackMax);

  final maxHr = profile.effectiveMaxHr;

  // 1. Banister TRIMP from actual timestamps (supports 1 Hz FIT or sparser).
  Metric<double> trimpMetric;
  if (validHr.length >= 2 &&
      restingHr != null &&
      maxHr != null &&
      restingHr.isFinite &&
      maxHr.isFinite &&
      maxHr > restingHr) {
    final tsSec = [for (final s in validHr) s.tsMs / 1000.0];
    final durs = StrainScorer.sampleDurationsMinutes(tsSec);
    if (durs.isEmpty) {
      trimpMetric = const Metric<double>.absent(
        tier: Tier.estimate,
        inputs_used: ['workout_hr', 'resting_hr', 'max_hr'],
        note: 'workout HR stream cadence could not be measured',
      );
    } else {
      final t = StrainScorer.banisterTRIMP(
        [for (final s in validHr) s.value],
        restingHr,
        maxHr - restingHr,
        durs,
        female: profile.sex == Sex.female,
      );
      if (t.isFinite && t >= 0) {
        trimpMetric = Metric<double>(
          value: t,
          confidence: 0.7,
          tier: Tier.estimate,
          inputs_used: const ['workout_hr', 'resting_hr', 'max_hr'],
          note: 'Banister TRIMP from timestamped Garmin workout HR',
        );
      } else {
        trimpMetric = const Metric<double>.absent(
          tier: Tier.estimate,
          inputs_used: ['workout_hr', 'resting_hr', 'max_hr'],
          note: 'workout TRIMP was non-finite',
        );
      }
    }
  } else {
    trimpMetric = const Metric<double>.absent(
      tier: Tier.estimate,
      inputs_used: ['workout_hr', 'resting_hr', 'max_hr'],
      note: 'need workout HR stream and finite RHR < HRmax for Banister TRIMP',
    );
  }

  // 2. Time in 5 %HRmax zones.
  TimeInHeartRateZone? tiz;
  if (validHr.length >= 2 && maxHr != null && maxHr > 0) {
    final zoneSet = HeartRateZones.zonesFromMaxHr(
      maxHr,
      source: profile.maxHr != null ? 'manual' : 'tanaka',
    );
    tiz = HeartRateZones.timeInZone(
      [for (final s in validHr) HrSample(s.tsMs.toDouble(), s.value)],
      zoneSet,
    );
  }

  // 3. Post-workout HR recovery (requires a post-effort tail).
  Metric<HrRecovery> hrrMetric = const Metric<HrRecovery>.absent(
    tier: Tier.estimate,
    inputs_used: ['workout_recovery_hr_tail'],
    note: 'no post-workout HR tail supplied',
  );
  if (workout.recoveryHrTail.length >= 5) {
    final tailByTs = <int, double>{};
    for (final s in workout.recoveryHrTail) {
      if (_isValidHr(s.value)) tailByTs[s.tsMs] = s.value;
    }
    final tail = <GarminTimedValue>[
      for (final e in tailByTs.entries) GarminTimedValue(e.key, e.value),
    ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));
    if (tail.length >= 5) {
      hrrMetric = hrRecovery(
        [for (final s in tail) s.value.round()],
        endIndex: 0,
        tsSec: [for (final s in tail) (s.tsMs / 1000.0).round()],
      );
    }
  }

  // 4. Keytel bout calories (only when user anthropometrics exist).
  double? estKcal;
  var usedDefaults = false;
  final wp = profile.toWorkoutUserProfile();
  if (wp != null && validHr.length >= 2) {
    final res = Calories.estimateBoutCalories(
      [for (final s in validHr) (s.tsMs / 1000.0).round()],
      [for (final s in validHr) s.value],
      profile: wp,
      hrmax: maxHr,
      restingHr: restingHr,
    );
    if (res.kcal.isFinite && res.kcal >= 0) {
      estKcal = res.kcal;
      usedDefaults = res.usedDefaultAnchors;
    }
  }

  // 5. Optional chest-strap beat-to-beat HRV (e.g. HRM-Pro / Polar H10 in FIT).
  Metric<HrvTime>? strapHrv;
  final rr = workout.rrSeries;
  if (rr != null && rr.length >= 10) {
    final corrected = correctRr(rr.rrMs, rrTsMs: rr.tsMs);
    strapHrv = hrvTime(
      corrected.nn,
      nnTimesMs: corrected.nnTimesMs,
      artifactFraction: 1.0 - corrected.cleanFraction,
    );
  }

  return GarminWorkoutSummary(
    id: workout.id,
    sport: workout.sport,
    startMs: workout.startMs,
    endMs: workout.endMs,
    durationMin: durationMin,
    avgHr: avgHr,
    maxHr: peakHr,
    trimp: trimpMetric,
    timeInZone: tiz,
    hrRecovery: hrrMetric,
    estimatedKcal: estKcal,
    usedDefaultCalorieAnchors: usedDefaults,
    chestStrapHrv: strapHrv,
    activityName: workout.activityName,
    elevationGainM: workout.elevationGainM,
    averageSpeedMps: workout.averageSpeedMps,
    aerobicTrainingEffect: workout.aerobicTrainingEffect,
    anaerobicTrainingEffect: workout.anaerobicTrainingEffect,
    vo2MaxValue: workout.vo2MaxValue,
  );
}

bool _isValidHr(double bpm) => bpm.isFinite && bpm >= 25.0 && bpm <= 240.0;
