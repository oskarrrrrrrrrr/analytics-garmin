// Fast, high-precision single-day & intraday Garmin evaluation ("Today View").
//
// Designed for live mobile refreshes throughout the day: extract
// [GarminPersonalBaselines] once from prior history (or SQLite), then call
// [evaluateGarminToday] on every Garmin sync (every few minutes; ~5–15 ms) to
// recompute:
//   - Morning Readiness + ranked drivers + Plews lnRMSSD band
//   - Live 0–21 Strain + minute-by-minute cumulative intraday strain curve
//   - Full-day 5-zone HR distribution + waking HR stats (current/min/max/median)
//   - Hourly & daily Keytel/Mifflin energy breakdown (pro-rated for partial days)
//   - Live CTL/ATL/TSB update + recovery-shaped Strain Target
//   - Tonight's live Sleep Need, Sleep Performance, Recommended Bedtime & Wake
//   - Per-workout metrics & transparent data freshness / coverage indicators.

import 'dart:math' as math;

import '../onehz/clinical/load_trimp.dart'
    show
        LoadState,
        QuietLevel,
        banisterTrimp,
        ctlAtlTsb,
        personalQuietWakingHrr,
        steadyRestingHr,
        strainCurveFromSeries,
        strainScoreFromSeries;
import '../onehz/clinical/nocturnal.dart' show HrDip, NocturnalRhr;
import '../onehz/clinical/readiness_lnrmssd.dart'
    show ReadinessLnRmssd, readinessLnRmssd;
import '../onehz/human/coaching.dart'
    show
        BedtimeRec,
        SleepNeed,
        SleepPerformance,
        StrainTarget,
        WakeRec,
        recommendedBedtime,
        recommendedWake,
        sleepNeed,
        sleepPerformance,
        strainTarget;
import '../onehz/human/percentile_of_you.dart'
    show Better, PercentileOfYou, percentileOfYou;
import '../onehz/sleep/hypnogram.dart' show HypnogramMetrics;
import '../onehz/types.dart' show AdcSample, HrSample, Metric, Tier;
import '../onehz/util.dart' show median, round6;
import '../onehz/wellness/readiness_composite.dart'
    show
        Readiness,
        ReadinessInput,
        hrvInput,
        readinessComposite,
        respInput,
        rhrInput,
        tempInput;
import '../onehz/wellness/temp_circadian.dart'
    show SettledSkinTemp, nightlySkinTemp;
import '../onehz/workout/calories.dart' show Calories, HourlyEnergy;
import '../onehz/workout/hr_zones.dart'
    show HeartRateZones, TimeInHeartRateZone;
import 'hr_adapter.dart';
import 'models.dart';
import 'pipeline.dart' show GarminDayPercentiles;
import 'sleep_adapter.dart';

/// Compact personal baseline snapshot built strictly from days PRIOR to today.
///
/// Persist this once per morning (or derive via `report.extractBaselines()`) so
/// intraday live syncs can re-evaluate today accurately without reprocessing
/// years of raw records on every refresh.
class GarminPersonalBaselines {
  final List<double> priorRhrs;
  final List<double> priorRmssds;
  final List<double> priorLnRmssds;
  final List<String> priorLnRmssdDates;
  final List<double> priorResps;
  final List<double> priorSettledTemps;
  final List<double> priorCompositeZs;
  final List<double> priorQuietWakingHrrs;
  final List<double> priorDailyTrimps;
  final List<double> priorSleepHours;
  final List<double> priorStrains;

  /// Personal typical local wake time in minutes since midnight `[0, 1440)`.
  final double? typicalWakeMinOfDay;

  /// Personal typical sleep efficiency in percent `[0, 100]`.
  final double? typicalSleepEfficiencyPct;

  /// Baseline sleep need in seconds (from unconstrained free-night p75 or
  /// habitual median).
  final double? baselineSleepNeedSec;

  /// Current accumulated sleep debt in seconds (>= 0).
  final double currentSleepDebtSec;

  /// Date (`YYYY-MM-DD`) of the last entry in [priorDailyTrimps], used to
  /// apply calendar-gap decay before adding today's TRIMP to CTL/ATL/TSB.
  final String? lastTrimpDate;

  const GarminPersonalBaselines({
    this.priorRhrs = const [],
    this.priorRmssds = const [],
    this.priorLnRmssds = const [],
    this.priorLnRmssdDates = const [],
    this.priorResps = const [],
    this.priorSettledTemps = const [],
    this.priorCompositeZs = const [],
    this.priorQuietWakingHrrs = const [],
    this.priorDailyTrimps = const [],
    this.priorSleepHours = const [],
    this.priorStrains = const [],
    this.typicalWakeMinOfDay,
    this.typicalSleepEfficiencyPct,
    this.baselineSleepNeedSec,
    this.currentSleepDebtSec = 0.0,
    this.lastTrimpDate,
  });
}

/// Summary statistics & freshness of today's heart-rate stream.
class GarminDailyHrStats {
  final double currentBpm;
  final int lastSampleTsMs;
  final double minBpm;
  final double maxBpm;
  final double medianWakingBpm;
  final int coveredWakingMinutes;
  final double wakingCoverage;
  final double? cadenceSec;

  const GarminDailyHrStats({
    required this.currentBpm,
    required this.lastSampleTsMs,
    required this.minBpm,
    required this.maxBpm,
    required this.medianWakingBpm,
    required this.coveredWakingMinutes,
    required this.wakingCoverage,
    this.cadenceSec,
  });

  Map<String, dynamic> toJson() => {
        'current_bpm': round6(currentBpm),
        'last_sample_ts_ms': lastSampleTsMs,
        'min_bpm': round6(minBpm),
        'max_bpm': round6(maxBpm),
        'median_waking_bpm': round6(medianWakingBpm),
        'covered_waking_minutes': coveredWakingMinutes,
        'waking_coverage': round6(wakingCoverage),
        if (cadenceSec != null) 'cadence_sec': round6(cadenceSec!),
      };
}

/// Daily energy totals (HR-flex Keytel + Mifflin-St Jeor BMR).
class GarminDailyEnergySummary {
  final double totalKcal;
  final double activeKcal;
  final double basalKcal;
  final double walkingKcal;
  final int dayMinutesProRated;
  final List<HourlyEnergy> hourly;

  const GarminDailyEnergySummary({
    required this.totalKcal,
    required this.activeKcal,
    required this.basalKcal,
    required this.walkingKcal,
    required this.dayMinutesProRated,
    required this.hourly,
  });

  Map<String, dynamic> toJson() => {
        'total_kcal': round6(totalKcal),
        'active_kcal': round6(activeKcal),
        'basal_kcal': round6(basalKcal),
        'walking_kcal': round6(walkingKcal),
        'day_minutes_pro_rated': dayMinutesProRated,
        'hourly': [
          for (final h in hourly)
            {
              'hour': h.hour,
              'covered_minutes': h.coveredMinutes,
              'coverage': round6(h.coverage),
              if (h.total != null) 'total_kcal': round6(h.total!),
              if (h.active != null) 'active_kcal': round6(h.active!),
              if (h.basal != null) 'basal_kcal': round6(h.basal!),
            },
        ],
      };
}

/// Complete, accurate single-day / live intraday view for one Garmin day.
class GarminIntradaySnapshot {
  final String date;
  final double? rhr;
  final double? rmssd;
  final double? respRate;
  final double? skinTempDeltaC;
  final double? spo2Avg;
  final double? stressAvg;
  final double? bodyBatteryMin;
  final double? bodyBatteryMax;
  final int? steps;

  // Core morning & readiness analytics
  final Metric<NocturnalRhr> nocturnalRhr;
  final Metric<HrDip> hrDip;
  final Metric<SettledSkinTemp> settledSkinTemp;
  final Metric<Readiness> readiness;
  final Metric<ReadinessLnRmssd> readinessLnRmssd;
  final List<GarminTimedValue> hrv5MinCurve;

  // Live intraday load, strain & HR
  final Metric<double> dailyTrimp;
  final Metric<double> strainScore;
  final List<GarminTimedValue> strainCurve;
  final Metric<QuietLevel> quietWakingLevel;
  final Metric<LoadState> trainingLoad;
  final Metric<StrainTarget> strainTarget;
  final TimeInHeartRateZone? dailyHrZones;
  final GarminDailyHrStats? hrStats;

  // Intraday & daily energy
  final GarminDailyEnergySummary? energy;

  // Sleep & tonight's bedtime coaching
  final Metric<HypnogramMetrics> sleep;
  final Metric<SleepNeed> sleepNeed;
  final Metric<SleepPerformance> sleepPerformance;
  final Metric<BedtimeRec> recommendedBedtime;
  final Metric<WakeRec> recommendedWake;

  // Personal rankings & workouts
  final GarminDayPercentiles percentiles;
  final List<GarminWorkoutSummary> workouts;

  const GarminIntradaySnapshot({
    required this.date,
    this.rhr,
    this.rmssd,
    this.respRate,
    this.skinTempDeltaC,
    this.spo2Avg,
    this.stressAvg,
    this.bodyBatteryMin,
    this.bodyBatteryMax,
    this.steps,
    required this.nocturnalRhr,
    required this.hrDip,
    required this.settledSkinTemp,
    required this.readiness,
    required this.readinessLnRmssd,
    required this.hrv5MinCurve,
    required this.dailyTrimp,
    required this.strainScore,
    required this.strainCurve,
    required this.quietWakingLevel,
    required this.trainingLoad,
    required this.strainTarget,
    this.dailyHrZones,
    this.hrStats,
    this.energy,
    required this.sleep,
    required this.sleepNeed,
    required this.sleepPerformance,
    required this.recommendedBedtime,
    required this.recommendedWake,
    required this.percentiles,
    required this.workouts,
  });

  Map<String, dynamic> toJson() => {
        'date': date,
        if (rhr != null) 'rhr': round6(rhr!),
        if (rmssd != null) 'rmssd': round6(rmssd!),
        if (respRate != null) 'resp_rate': round6(respRate!),
        if (skinTempDeltaC != null) 'skin_temp_delta_c': round6(skinTempDeltaC!),
        if (spo2Avg != null) 'spo2_avg': round6(spo2Avg!),
        if (stressAvg != null) 'stress_avg': round6(stressAvg!),
        if (bodyBatteryMin != null) 'body_battery_min': round6(bodyBatteryMin!),
        if (bodyBatteryMax != null) 'body_battery_max': round6(bodyBatteryMax!),
        if (steps != null) 'steps': steps,
        'nocturnal_rhr': nocturnalRhr.toJson((v) => v.toJson()),
        'hr_dip': hrDip.toJson((v) => v.toJson()),
        'settled_skin_temp': settledSkinTemp.toJson((v) => v.toJson()),
        'readiness': readiness.toJson((v) => v.toJson()),
        'readiness_ln_rmssd': readinessLnRmssd.toJson((v) => v.toJson()),
        'hrv_5min_curve': [for (final p in hrv5MinCurve) p.toJson()],
        'daily_trimp': dailyTrimp.toJson(),
        'strain_score': strainScore.toJson(),
        'strain_curve': [for (final p in strainCurve) p.toJson()],
        'quiet_waking_level': quietWakingLevel.toJson((v) => v.toJson()),
        'training_load': trainingLoad.toJson((v) => v.toJson()),
        'strain_target': strainTarget.toJson((v) => v.toJson()),
        if (dailyHrZones != null)
          'daily_hr_zone_minutes': dailyHrZones!.toRoundedMinuteMap(),
        if (hrStats != null) 'hr_stats': hrStats!.toJson(),
        if (energy != null) 'energy': energy!.toJson(),
        'sleep': sleep.toJson((v) => v.toJson()),
        'sleep_need': sleepNeed.toJson((v) => v.toJson()),
        'sleep_performance': sleepPerformance.toJson((v) => v.toJson()),
        'recommended_bedtime': recommendedBedtime.toJson((v) => v.toJson()),
        'recommended_wake': recommendedWake.toJson((v) => v.toJson()),
        'percentiles': percentiles.toJson(),
        'workouts': [for (final w in workouts) w.toJson()],
      };
}

/// Compute a complete, accurate live intraday snapshot for [today] against
/// strictly prior [baselines].
///
/// [elapsedDayMinutes] lets partial-day callers pro-rate basal calories (e.g.
/// `780` at 13:00 local time); omit or pass `1440` for a completed day.
/// [utcOffsetMinutes] aligns hourly energy buckets to local wall-clock hours
/// (defaults to `today.sleep?.utcOffsetMinutes ?? 0`).
GarminIntradaySnapshot evaluateGarminToday(
  GarminDayInput today, {
  required GarminPersonalBaselines baselines,
  required GarminProfile profile,
  int elapsedDayMinutes = 1440,
  int? utcOffsetMinutes,
  int readinessBaselineDays = 28,
}) {
  final maxHr = profile.effectiveMaxHr;
  final offsetMin = utcOffsetMinutes ?? today.sleep?.utcOffsetMinutes ?? 0;

  // 1. Core nocturnal & waking HR streams.
  final wakingHr = buildGarminWakingHr(today);
  final noctRhr = garminNocturnalRhr(today);
  final effRhr = _finiteInRange(
    noctRhr.value?.low30Mean ?? today.restingHr,
    25.0,
    160.0,
  );
  final effResp = _finiteInRange(today.respRate, 4.0, 60.0);
  final dip = garminHrDip(today);

  // 2. Overnight HRV (nightly summary or median of 5-min overnight curve).
  final hrvByTs = <int, double>{};
  for (final s in today.hrv5MinSeries) {
    if (s.value.isFinite && s.value >= 1.0 && s.value <= 350.0) {
      hrvByTs[s.tsMs] = s.value;
    }
  }
  final hrvCurve = <GarminTimedValue>[
    for (final e in hrvByTs.entries) GarminTimedValue(e.key, e.value),
  ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));
  double? rmssd = _finiteInRange(today.hrvNightlyMs, 1.0, 350.0);
  if (rmssd == null && hrvCurve.isNotEmpty) {
    rmssd = median([for (final s in hrvCurve) s.value]);
  }
  final lnRmssd = (rmssd != null && rmssd > 0) ? math.log(rmssd) : null;

  // 3. Settled skin temperature (when overnight sample series is present).
  final Metric<SettledSkinTemp> settledTemp;
  if (today.skinTempSeriesC.isNotEmpty) {
    final samples = [
      for (final s in today.skinTempSeriesC)
        if (s.value.isFinite && s.value >= 20.0 && s.value <= 45.0)
          AdcSample(s.tsMs.toDouble(), s.value * 100.0),
    ];
    settledTemp = samples.isNotEmpty
        ? nightlySkinTemp(
            samples,
            deviceFamily: kGarminDeviceFamily,
            minSamples: 12,
          )
        : const Metric<SettledSkinTemp>.absent(
            tier: Tier.relative,
            inputs_used: ['garmin_skin_temp_series'],
            note: 'no physiologically valid skin-temperature samples supplied',
          );
  } else {
    settledTemp = const Metric<SettledSkinTemp>.absent(
      tier: Tier.relative,
      inputs_used: ['garmin_skin_temp_series'],
      note: 'no overnight skin-temperature sample series supplied',
    );
  }

  // 4. Readiness Composite & Plews lnRMSSD.
  final readinessMetric = readinessComposite(
    <ReadinessInput>[
      hrvInput(lnRmssd, _tail(baselines.priorLnRmssds, readinessBaselineDays)),
      rhrInput(effRhr, _tail(baselines.priorRhrs, readinessBaselineDays)),
      respInput(effResp, _tail(baselines.priorResps, readinessBaselineDays)),
      tempInput(
        settledTemp.value?.mean,
        _tail(baselines.priorSettledTemps, readinessBaselineDays),
        settledFraction: settledTemp.value?.settledFraction,
      ),
    ],
    compositeZHistory: _tail(baselines.priorCompositeZs, 60),
  );

  final lnReadinessMetric = lnRmssd != null
      ? readinessLnRmssd(
          [..._tail(baselines.priorLnRmssds, 14), lnRmssd],
          dates: baselines.priorLnRmssdDates.length ==
                  baselines.priorLnRmssds.length
              ? [..._tailStr(baselines.priorLnRmssdDates, 14), today.date]
              : null,
        )
      : const Metric<ReadinessLnRmssd>.absent(
          tier: Tier.high,
          inputs_used: ['ln_rmssd'],
          note: 'no nocturnal HRV present for today',
        );

  // 5. Workouts, daily TRIMP, live 0–21 Strain, and minute-by-minute Strain curve.
  final refRhr = steadyRestingHr(effRhr, baselines.priorRhrs);
  final quietMetric = personalQuietWakingHrr(baselines.priorQuietWakingHrrs);

  final workoutSummaries = <GarminWorkoutSummary>[
    for (final w in today.workouts)
      evaluateGarminWorkout(w, profile: profile, restingHr: refRhr),
  ];

  final Metric<double> dayTrimpMetric;
  if (wakingHr.hrPerMin.isNotEmpty) {
    dayTrimpMetric = banisterTrimp(
      wakingHr.hrPerMin,
      restingHr: refRhr,
      maxHr: maxHr,
      sex: profile.sex,
    );
  } else if (workoutSummaries.any((w) => w.trimp.present)) {
    final sum = workoutSummaries.fold<double>(
      0.0,
      (a, w) => a + (w.trimp.value ?? 0.0),
    );
    dayTrimpMetric = Metric<double>(
      value: sum,
      confidence: 0.55,
      tier: Tier.estimate,
      inputs_used: const ['workout_trimp_sum'],
      note: 'sum of Garmin workout TRIMP (no all-day waking HR stream)',
    );
  } else {
    dayTrimpMetric = const Metric<double>.absent(
      tier: Tier.estimate,
      inputs_used: ['garmin_waking_hr'],
      note: 'no waking or workout HR stream available for daily TRIMP',
    );
  }

  final Metric<double> strainMetric;
  final strainCurve = <GarminTimedValue>[];
  if (wakingHr.hrPerMin.isNotEmpty && quietMetric.value != null) {
    strainMetric = strainScoreFromSeries(
      wakingHr.hrPerMin,
      restingHr: refRhr,
      maxHr: maxHr,
      quietHrr: quietMetric.value!.hrr,
      sex: profile.sex,
      quietSettled: quietMetric.value!.settled,
    );
    final rawCurve = strainCurveFromSeries(
      wakingHr.hrPerMin,
      restingHr: refRhr,
      maxHr: maxHr,
      quietHrr: quietMetric.value!.hrr,
      sex: profile.sex,
    );
    if (rawCurve != null && rawCurve.length == wakingHr.minuteBuckets.length) {
      for (var i = 0; i < rawCurve.length; i++) {
        strainCurve.add(
          GarminTimedValue(wakingHr.minuteBuckets[i] * 60000, rawCurve[i]),
        );
      }
    }
  } else {
    strainMetric = Metric<double>.absent(
      tier: Tier.estimate,
      inputs_used: const ['garmin_waking_hr', 'quiet_waking_hrr'],
      note: wakingHr.hrPerMin.isEmpty
          ? 'need all-day waking HR stream for 0–21 daily strain'
          : quietMetric.note,
    );
  }

  // 6. Live CTL/ATL/TSB + Strain Target (calendar-gap aware).
  final loadTrimps = <double>[...baselines.priorDailyTrimps];
  final prevTrimpDt = baselines.lastTrimpDate != null
      ? DateTime.tryParse(baselines.lastTrimpDate!)
      : null;
  final todayDt = DateTime.tryParse(today.date);
  if (prevTrimpDt != null && todayDt != null) {
    final gapDays = todayDt.difference(prevTrimpDt).inDays;
    if (gapDays > 1 && gapDays <= 365) {
      for (var g = 1; g < gapDays; g++) {
        loadTrimps.add(0.0);
      }
    }
  }
  if (dayTrimpMetric.value != null && dayTrimpMetric.value!.isFinite) {
    loadTrimps.add(dayTrimpMetric.value!);
  }
  final loadMetric = loadTrimps.isNotEmpty
      ? ctlAtlTsb(loadTrimps)
      : const Metric<LoadState>.absent(
          tier: Tier.estimate,
          inputs_used: ['daily_trimp'],
          note: 'need_baseline:have=0,need=14',
        );

  final targetMetric = strainTarget(
    recovery0to100: readinessMetric.value?.score,
    ctl: loadMetric.value?.ctl,
    atl: loadMetric.value?.atl,
    tsb: loadMetric.value?.tsb,
  );

  // 7. Full-day HR zones & live waking HR stats.
  TimeInHeartRateZone? dailyZones;
  if (wakingHr.hrPerMin.length >= 2 && maxHr != null && maxHr > 0) {
    final zoneSet = HeartRateZones.zonesFromMaxHr(
      maxHr,
      source: profile.maxHr != null ? 'manual' : 'tanaka',
    );
    dailyZones = HeartRateZones.timeInZone(
      [
        for (var i = 0; i < wakingHr.hrPerMin.length; i++)
          HrSample(
            (wakingHr.minuteBuckets[i] * 60000).toDouble(),
            wakingHr.hrPerMin[i],
          ),
      ],
      zoneSet,
    );
  }

  GarminDailyHrStats? hrStats;
  final allRawHr = <GarminTimedValue>[
    for (final s in today.hrSeries)
      if (s.value.isFinite && s.value >= 25.0 && s.value <= 240.0) s,
    for (final w in today.workouts)
      for (final s in w.hrSeries)
        if (s.value.isFinite && s.value >= 25.0 && s.value <= 240.0) s,
  ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));
  if (allRawHr.isNotEmpty && wakingHr.hrPerMin.isNotEmpty) {
    var minBpm = allRawHr.first.value;
    var maxBpm = allRawHr.first.value;
    for (final s in allRawHr) {
      if (s.value < minBpm) minBpm = s.value;
      if (s.value > maxBpm) maxBpm = s.value;
    }
    hrStats = GarminDailyHrStats(
      currentBpm: allRawHr.last.value,
      lastSampleTsMs: allRawHr.last.tsMs,
      minBpm: minBpm,
      maxBpm: maxBpm,
      medianWakingBpm: median(wakingHr.hrPerMin)!,
      coveredWakingMinutes: wakingHr.coveredMinutes,
      wakingCoverage: wakingHr.coverage,
      cadenceSec: wakingHr.cadenceSec,
    );
  }

  // 8. Daily & hourly Keytel/Mifflin energy breakdown.
  GarminDailyEnergySummary? energySummary;
  final wp = profile.toWorkoutUserProfile();
  if (wp != null &&
      wakingHr.hrPerMin.isNotEmpty &&
      maxHr != null &&
      refRhr != null) {
    final dayMin = elapsedDayMinutes.clamp(1, 1440);
    final daily = Calories.dailyEnergy(
      wakingHr.hrPerMin,
      profile: wp,
      hrmax: maxHr,
      restingHr: refRhr,
      dayMinutes: dayMin,
    );
    final minSeries = Calories.minuteEnergy(
      wakingHr.hrPerMin,
      profile: wp,
      hrmax: maxHr,
      restingHr: refRhr,
      epochMinutes: wakingHr.minuteBuckets,
    );
    if (daily != null && minSeries != null) {
      energySummary = GarminDailyEnergySummary(
        totalKcal: daily.total,
        activeKcal: daily.active,
        basalKcal: daily.basal,
        walkingKcal: daily.walking,
        dayMinutesProRated: dayMin,
        hourly: Calories.hourlyRollup(
          minSeries.minutes,
          minuteOffset: offsetMin,
        ),
      );
    }
  }

  // 9. Sleep accounting & tonight's bedtime/wake coaching.
  final hyp = garminHypnogramMetrics(today.sleep);
  final sleepHours =
      (hyp.value != null && hyp.value!.tstS > 0) ? hyp.value!.tstS / 3600.0 : null;

  final baseNeedSec = (profile.baselineSleepNeedMin != null &&
          profile.baselineSleepNeedMin! > 0)
      ? profile.baselineSleepNeedMin! * 60.0
      : baselines.baselineSleepNeedSec;
  final napCreditSec = today.naps.fold<double>(
    0.0,
    (sum, nap) => sum + (nap.effectiveSleepSec ?? 0),
  );
  final needMetric = baseNeedSec != null
      ? sleepNeed(
          baselineNeedSec: baseNeedSec,
          sleepDebtSec: baselines.currentSleepDebtSec.clamp(0.0, 3 * 3600.0),
          dayStrain: strainMetric.value ?? 0.0,
          napCreditSec: napCreditSec,
        )
      : const Metric<SleepNeed>.absent(
          tier: Tier.estimate,
          inputs_used: ['sleep_need'],
          note: 'need baseline sleep history or profile baselineSleepNeedMin',
        );

  final perfMetric = (hyp.value != null && needMetric.value != null)
      ? sleepPerformance(hyp.value!.tstS.toDouble(), needMetric.value!.needSec)
      : const Metric<SleepPerformance>.absent(
          tier: Tier.estimate,
          inputs_used: ['sleep_sec', 'need_sec'],
          note: 'need both sleep duration and sleep need',
        );

  final typicalEffPct = baselines.typicalSleepEfficiencyPct ??
      (hyp.value != null ? hyp.value!.efficiency * 100.0 : null);
  final typicalWake = baselines.typicalWakeMinOfDay ??
      _wakeMinOfDay(today.sleep);

  final bedtimeMetric =
      (needMetric.value != null && typicalWake != null && typicalEffPct != null)
          ? recommendedBedtime(
              needSec: needMetric.value!.needSec,
              typicalWakeMinOfDay: typicalWake,
              typicalEfficiencyPct: typicalEffPct,
            )
          : const Metric<BedtimeRec>.absent(
              tier: Tier.estimate,
              inputs_used: ['sleep_need', 'wake_time', 'efficiency'],
              note: 'need sleep need, wake time, and sleep efficiency',
            );

  final wakeMetric = (bedtimeMetric.value != null &&
          needMetric.value != null &&
          typicalEffPct != null)
      ? recommendedWake(
          bedtimeMinOfDay: bedtimeMetric.value!.bedtimeMinOfDay,
          needSec: needMetric.value!.needSec,
          typicalEfficiencyPct: typicalEffPct,
        )
      : const Metric<WakeRec>.absent(
          tier: Tier.estimate,
          inputs_used: ['sleep_need', 'bedtime', 'efficiency'],
          note: 'need recommended bedtime, sleep need, and sleep efficiency',
        );

  // 10. Personal Percentile-of-You rankings.
  final pcts = GarminDayPercentiles(
    hrv: rmssd != null
        ? percentileOfYou(rmssd, baselines.priorRmssds, better: Better.higher)
        : const Metric<PercentileOfYou>.absent(
            tier: Tier.relative,
            inputs_used: ['hrv_history'],
          ),
    rhr: effRhr != null
        ? percentileOfYou(effRhr, baselines.priorRhrs, better: Better.lower)
        : const Metric<PercentileOfYou>.absent(
            tier: Tier.relative,
            inputs_used: ['rhr_history'],
          ),
    sleepHours: sleepHours != null
        ? percentileOfYou(
            sleepHours, baselines.priorSleepHours, better: Better.higher)
        : const Metric<PercentileOfYou>.absent(
            tier: Tier.relative,
            inputs_used: ['sleep_history'],
          ),
    strain: strainMetric.value != null
        ? percentileOfYou(
            strainMetric.value!, baselines.priorStrains, better: Better.neither)
        : const Metric<PercentileOfYou>.absent(
            tier: Tier.relative,
            inputs_used: ['strain_history'],
          ),
  );

  return GarminIntradaySnapshot(
    date: today.date,
    rhr: effRhr,
    rmssd: rmssd,
    respRate: effResp,
    skinTempDeltaC: today.skinTempDeltaC,
    spo2Avg: today.spo2Avg,
    stressAvg: today.stressAvg,
    bodyBatteryMin: today.bodyBatteryMin,
    bodyBatteryMax: today.bodyBatteryMax,
    steps: today.steps,
    nocturnalRhr: noctRhr,
    hrDip: dip,
    settledSkinTemp: settledTemp,
    readiness: readinessMetric,
    readinessLnRmssd: lnReadinessMetric,
    hrv5MinCurve: hrvCurve,
    dailyTrimp: dayTrimpMetric,
    strainScore: strainMetric,
    strainCurve: strainCurve,
    quietWakingLevel: quietMetric,
    trainingLoad: loadMetric,
    strainTarget: targetMetric,
    dailyHrZones: dailyZones,
    hrStats: hrStats,
    energy: energySummary,
    sleep: hyp,
    sleepNeed: needMetric,
    sleepPerformance: perfMetric,
    recommendedBedtime: bedtimeMetric,
    recommendedWake: wakeMetric,
    percentiles: pcts,
    workouts: workoutSummaries,
  );
}

List<double> _tail(List<double> xs, int n) =>
    xs.length > n ? xs.sublist(xs.length - n) : xs;

List<String> _tailStr(List<String> xs, int n) =>
    xs.length > n ? xs.sublist(xs.length - n) : xs;

double? _finiteInRange(double? v, double min, double max) =>
    (v != null && v.isFinite && v >= min && v <= max) ? v : null;

double? _wakeMinOfDay(GarminSleepInput? sleep) {
  if (sleep == null || sleep.endMs == null) return null;
  final localMs = sleep.endMs! + sleep.utcOffsetMinutes * 60000;
  final dt = DateTime.fromMillisecondsSinceEpoch(localMs, isUtc: true);
  return dt.hour * 60.0 + dt.minute + dt.second / 60.0;
}
