// Multi-day, multi-month, and multi-year Garmin analytics pipeline.
//
// Pure Dart, zero runtime dependencies, deterministic. Takes chronologically
// ordered [GarminDayInput] records (from days up to multi-year histories) and
// computes OpenStrap's published physiological metrics + monthly/yearly rollups:
//   - Per-day: Readiness composite, Plews lnRMSSD readiness, Banister TRIMP,
//     0–21 headline Strain (above personal quiet waking HRR), CTL/ATL/TSB,
//     nocturnal RHR, HR dip %, hypnogram metrics, sleep need & performance,
//     strain target, per-workout metrics, settled skin temp, and personal
//     Percentile-of-You rankings.
//   - Cross-day / Long-term: Page CUSUM RHR illness state machine, Mahalanobis
//     multivariate anomaly detection, cycle-aware skin-temp illness flag,
//     CUSUM regime changepoints (HRV, RHR, sleep, strain), Phillips 2017 SRI,
//     sleep debt, circular social jetlag, MCTQ chronotype, FDR-gated journal
//     tag correlations, and monthly (`YYYY-MM`) + yearly (`YYYY`) rollups.
//
// HONESTY: every metric obeys OpenStrap's abstention contract — missing inputs
// or cold-start baselines return absent metrics (`null` + confidence `0`) with
// machine-readable `need_baseline:have=H,need=N` notes. Never fabricates data
// and never asserts a cause for ambiguous nocturnal stress signatures.

import 'dart:math' as math;

import '../onehz/clinical/illness_cusum.dart' show IllnessDay, illnessCusum;
import '../onehz/clinical/load_trimp.dart'
    show
        LoadState,
        QuietLevel,
        banisterTrimp,
        ctlAtlTsb,
        dailyQuietWakingHrr,
        personalQuietWakingHrr,
        quietHrrTraitMinMinutes,
        steadyRestingHr,
        strainScoreFromSeries;
import '../onehz/clinical/nocturnal.dart' show HrDip, NocturnalRhr;
import '../onehz/clinical/readiness_lnrmssd.dart'
    show ReadinessLnRmssd, readinessLnRmssd;
import '../onehz/human/coaching.dart'
    show
        JournalDay,
        JournalTagCorrelation,
        SleepNeed,
        SleepPerformance,
        StrainTarget,
        journalCorrelations,
        sleepNeed,
        sleepPerformance,
        strainTarget;
import '../onehz/human/percentile_of_you.dart'
    show Better, PercentileOfYou, percentileOfYou;
import '../onehz/human/sleep_regularity.dart' show sleepDebt;
import '../onehz/sleep/hypnogram.dart' show HypnogramMetrics;
import '../onehz/types.dart' show AdcSample, Metric, NightlyRecord, Tier;
import '../onehz/util.dart' as onehz_util show mean, median, percentile;
import '../onehz/util.dart' show median, round6;
import '../onehz/wellness/anomaly.dart'
    show AnomalyDay, AnomalyFeatures, multivariateAnomaly;
import '../onehz/wellness/changepoint.dart'
    show CusumDetection, cusumChangePoints;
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
import '../onehz/wellness/temp_health.dart' show TempIllnessDay, tempIllnessFlag;
import 'daily_live.dart' show GarminPersonalBaselines;
import 'hr_adapter.dart';
import 'models.dart';
import 'load_calendar.dart';
import 'sleep_adapter.dart';

/// Within-user percentile rankings for one day against the user's prior history.
class GarminDayPercentiles {
  final Metric<PercentileOfYou> hrv;
  final Metric<PercentileOfYou> rhr;
  final Metric<PercentileOfYou> sleepHours;
  final Metric<PercentileOfYou> strain;

  const GarminDayPercentiles({
    required this.hrv,
    required this.rhr,
    required this.sleepHours,
    required this.strain,
  });

  Map<String, dynamic> toJson() => {
        'hrv': hrv.toJson((v) => v.toJson()),
        'rhr': rhr.toJson((v) => v.toJson()),
        'sleep_hours': sleepHours.toJson((v) => v.toJson()),
        'strain': strain.toJson((v) => v.toJson()),
      };
}

/// Complete OpenStrap analytics output for one Garmin day.
class GarminDayEvaluation {
  final String date;
  final NightlyRecord nightly;
  final Metric<NocturnalRhr> nocturnalRhr;
  final Metric<HrDip> hrDip;
  final Metric<SettledSkinTemp> settledSkinTemp;
  final Metric<Readiness> readiness;
  final Metric<ReadinessLnRmssd> readinessLnRmssd;
  final Metric<double> dailyTrimp;
  final Metric<double> strainScore;
  final Metric<QuietLevel> quietWakingLevel;
  final Metric<LoadState> trainingLoad;
  final Metric<HypnogramMetrics> sleep;
  final Metric<SleepNeed> sleepNeed;
  final Metric<SleepPerformance> sleepPerformance;
  final Metric<StrainTarget> strainTarget;
  final IllnessDay illness;
  final AnomalyDay anomaly;
  final TempIllnessDay tempIllness;
  final GarminDayPercentiles percentiles;
  final List<GarminWorkoutSummary> workouts;
  final double wakingHrCoverage;

  /// Garmin's own values carried through unchanged from the (de-duplicated)
  /// input day. Null when Garmin sent none (old data, other sources).
  final GarminHrvDetails? hrvDetails;
  final GarminSleepDetails? sleepDetails;
  final GarminDailyDetails? dailyDetails;

  /// Garmin's intraday Body Battery / stress curves, carried through for
  /// display. Not read by any computed metric.
  final GarminIntraday? intraday;

  const GarminDayEvaluation({
    required this.date,
    required this.nightly,
    required this.nocturnalRhr,
    required this.hrDip,
    required this.settledSkinTemp,
    required this.readiness,
    required this.readinessLnRmssd,
    required this.dailyTrimp,
    required this.strainScore,
    required this.quietWakingLevel,
    required this.trainingLoad,
    required this.sleep,
    required this.sleepNeed,
    required this.sleepPerformance,
    required this.strainTarget,
    required this.illness,
    required this.anomaly,
    required this.tempIllness,
    required this.percentiles,
    required this.workouts,
    required this.wakingHrCoverage,
    this.hrvDetails,
    this.sleepDetails,
    this.dailyDetails,
    this.intraday,
  });

  Map<String, dynamic> toJson() => {
        'date': date,
        'waking_hr_coverage': round6(wakingHrCoverage),
        'rhr': nightly.rhr == null ? null : round6(nightly.rhr!),
        'rmssd': nightly.rmssd == null ? null : round6(nightly.rmssd!),
        'resp_rate': nightly.respRate == null ? null : round6(nightly.respRate!),
        'nocturnal_rhr': nocturnalRhr.toJson((v) => v.toJson()),
        'hr_dip': hrDip.toJson((v) => v.toJson()),
        'settled_skin_temp': settledSkinTemp.toJson((v) => v.toJson()),
        'readiness': readiness.toJson((v) => v.toJson()),
        'readiness_ln_rmssd': readinessLnRmssd.toJson((v) => v.toJson()),
        'daily_trimp': dailyTrimp.toJson(),
        'strain_score': strainScore.toJson(),
        'quiet_waking_level': quietWakingLevel.toJson((v) => v.toJson()),
        'training_load': trainingLoad.toJson((v) => v.toJson()),
        'sleep': sleep.toJson((v) => v.toJson()),
        'sleep_need': sleepNeed.toJson((v) => v.toJson()),
        'sleep_performance': sleepPerformance.toJson((v) => v.toJson()),
        'strain_target': strainTarget.toJson((v) => v.toJson()),
        'illness': illness.toJson(),
        'anomaly': anomaly.toJson(),
        'temp_illness': tempIllness.toJson(),
        'percentiles': percentiles.toJson(),
        'workouts': [for (final w in workouts) w.toJson()],
        if (hrvDetails != null) 'garmin_hrv': hrvDetails!.toJson(),
        if (sleepDetails != null) 'garmin_sleep': sleepDetails!.toJson(),
        if (dailyDetails != null) 'garmin_daily': dailyDetails!.toJson(),
        if (intraday != null) 'garmin_intraday': intraday!.toJson(),
      };
}

/// Summary distribution (median, mean, p10, p90, sample count) for one metric
/// across a month or year.
class GarminMetricDistribution {
  final int count;
  final double median;
  final double mean;
  final double p10;
  final double p90;
  final double min;
  final double max;

  const GarminMetricDistribution({
    required this.count,
    required this.median,
    required this.mean,
    required this.p10,
    required this.p90,
    required this.min,
    required this.max,
  });

  static GarminMetricDistribution? fromValues(List<double> raw) {
    final xs = <double>[
      for (final v in raw)
        if (v.isFinite) v,
    ];
    if (xs.isEmpty) return null;
    xs.sort();
    return GarminMetricDistribution(
      count: xs.length,
      median: onehz_util.median(xs)!,
      mean: onehz_util.mean(xs)!,
      p10: onehz_util.percentile(xs, 10)!,
      p90: onehz_util.percentile(xs, 90)!,
      min: xs.first,
      max: xs.last,
    );
  }

  Map<String, dynamic> toJson() => {
        'count': count,
        'median': round6(median),
        'mean': round6(mean),
        'p10': round6(p10),
        'p90': round6(p90),
        'min': round6(min),
        'max': round6(max),
      };
}

/// Monthly (`YYYY-MM`) or yearly (`YYYY`) aggregate summary over Garmin history.
class GarminPeriodSummary {
  /// Period key: `'YYYY-MM'` for monthly rollups or `'YYYY'` for yearly rollups.
  final String period;
  final int daysObserved;
  final GarminMetricDistribution? hrvMs;
  final GarminMetricDistribution? rhrBpm;
  final GarminMetricDistribution? respRate;
  final GarminMetricDistribution? readinessScore;
  final GarminMetricDistribution? strainScore;
  final GarminMetricDistribution? sleepHours;
  final GarminMetricDistribution? sleepEfficiencyPct;
  final GarminMetricDistribution? ctl;
  final GarminMetricDistribution? steps;
  final double totalTrimp;
  final int workoutCount;
  final double totalWorkoutMin;
  final int illnessRedDays;
  final int anomalyFlaggedDays;

  const GarminPeriodSummary({
    required this.period,
    required this.daysObserved,
    this.hrvMs,
    this.rhrBpm,
    this.respRate,
    this.readinessScore,
    this.strainScore,
    this.sleepHours,
    this.sleepEfficiencyPct,
    this.ctl,
    this.steps,
    required this.totalTrimp,
    required this.workoutCount,
    required this.totalWorkoutMin,
    required this.illnessRedDays,
    required this.anomalyFlaggedDays,
  });

  Map<String, dynamic> toJson() => {
        'period': period,
        'days_observed': daysObserved,
        if (hrvMs != null) 'hrv_ms': hrvMs!.toJson(),
        if (rhrBpm != null) 'rhr_bpm': rhrBpm!.toJson(),
        if (respRate != null) 'resp_rate': respRate!.toJson(),
        if (readinessScore != null) 'readiness_score': readinessScore!.toJson(),
        if (strainScore != null) 'strain_score': strainScore!.toJson(),
        if (sleepHours != null) 'sleep_hours': sleepHours!.toJson(),
        if (sleepEfficiencyPct != null)
          'sleep_efficiency_pct': sleepEfficiencyPct!.toJson(),
        if (ctl != null) 'ctl': ctl!.toJson(),
        if (steps != null) 'steps': steps!.toJson(),
        'total_trimp': round6(totalTrimp),
        'workout_count': workoutCount,
        'total_workout_min': round6(totalWorkoutMin),
        'illness_red_days': illnessRedDays,
        'anomaly_flagged_days': anomalyFlaggedDays,
      };
}

/// Detected regime changepoints across multi-week / multi-month series.
class GarminChangePoints {
  final List<({String date, CusumDetection detection})> hrv;
  final List<({String date, CusumDetection detection})> rhr;
  final List<({String date, CusumDetection detection})> sleepHours;
  final List<({String date, CusumDetection detection})> strain;

  const GarminChangePoints({
    required this.hrv,
    required this.rhr,
    required this.sleepHours,
    required this.strain,
  });

  Map<String, dynamic> toJson() => {
        'hrv': [
          for (final c in hrv) {'date': c.date, ...c.detection.toJson()},
        ],
        'rhr': [
          for (final c in rhr) {'date': c.date, ...c.detection.toJson()},
        ],
        'sleep_hours': [
          for (final c in sleepHours) {'date': c.date, ...c.detection.toJson()},
        ],
        'strain': [
          for (final c in strain) {'date': c.date, ...c.detection.toJson()},
        ],
      };
}

/// Full multi-day / multi-month / multi-year evaluation result.
class GarminHistoryReport {
  final List<GarminDayEvaluation> days;
  final GarminSleepLongTerm sleepLongTerm;
  final GarminChangePoints changePoints;
  final List<JournalTagCorrelation> journalCorrelations;
  final List<GarminPeriodSummary> monthlySummaries;
  final List<GarminPeriodSummary> yearlySummaries;

  /// Personal baseline snapshot built from ALL evaluated days EXCEPT the final
  /// day, ready to pass straight into `evaluateGarminToday(days.last, ...)`
  /// without running `evaluateGarminHistory` a second time.
  final GarminPersonalBaselines baselinesBeforeLastDay;

  /// Personal baseline snapshot built from ALL evaluated days in [days], ready
  /// to pass straight into `evaluateGarminToday(tomorrow, baselines: ..., ...)`
  /// for fast live intraday refreshes without reprocessing multi-year history.
  final GarminPersonalBaselines baselinesForNextDay;

  const GarminHistoryReport({
    required this.days,
    required this.sleepLongTerm,
    required this.changePoints,
    required this.journalCorrelations,
    required this.monthlySummaries,
    required this.yearlySummaries,
    required this.baselinesBeforeLastDay,
    required this.baselinesForNextDay,
  });

  GarminDayEvaluation? get latestDay => days.isEmpty ? null : days.last;

  Map<String, dynamic> toJson() => {
        'days_count': days.length,
        'latest_day': latestDay?.toJson(),
        'sleep_long_term': sleepLongTerm.toJson(),
        'change_points': changePoints.toJson(),
        'monthly_summaries': [for (final m in monthlySummaries) m.toJson()],
        'yearly_summaries': [for (final y in yearlySummaries) y.toJson()],
      };
}

/// Evaluate a chronologically ordered Garmin history (days, months, or years)
/// with OpenStrap's published algorithms and produce daily evaluations plus
/// monthly and yearly rollups.
GarminHistoryReport evaluateGarminHistory(
  List<GarminDayInput> rawDays, {
  required GarminProfile profile,
  bool inferWeekendsAsFree = true,
  int readinessBaselineDays = 28,
}) {
  // Deduplicate by valid ISO calendar date and sort chronologically without
  // mutating the caller's list.
  final days = deduplicateAndSortGarminDays(rawDays);
  final n = days.length;
  if (n == 0) {
    return GarminHistoryReport(
      days: const [],
      sleepLongTerm: evaluateGarminSleepLongTerm(const []),
      changePoints: const GarminChangePoints(
        hrv: [],
        rhr: [],
        sleepHours: [],
        strain: [],
      ),
      journalCorrelations: const [],
      monthlySummaries: const [],
      yearlySummaries: const [],
      baselinesBeforeLastDay: const GarminPersonalBaselines(),
      baselinesForNextDay: const GarminPersonalBaselines(),
    );
  }

  final dates = [for (final d in days) d.date];
  final maxHr = profile.effectiveMaxHr;

  // Precompute per-day core signals (HR, nocturnal RHR, HRV, skin temp, sleep).
  final wakingHrs = <GarminWakingHrSeries>[];
  final nocturnalRhrs = <Metric<NocturnalRhr>>[];
  final hrDips = <Metric<HrDip>>[];
  final settledTemps = <Metric<SettledSkinTemp>>[];
  final hypnograms = <Metric<HypnogramMetrics>>[];

  final rhrSeries = <double?>[];
  final rmssdSeries = <double?>[];
  final lnRmssdSeries = <double?>[];
  final respSeries = <double?>[];
  final rawTempCentiCSeries = <double?>[];
  final sleepHoursSeries = <double?>[];
  final lutealFlags = <bool>[];
  var anyLuteal = false;

  for (final d in days) {
    wakingHrs.add(buildGarminWakingHr(d));

    final noctRhr = garminNocturnalRhr(d);
    nocturnalRhrs.add(noctRhr);
    // Prefer lowest-30-min nocturnal RHR when HR stream was supplied, else
    // fall back to Garmin's own restingHr summary.
    final rawEffRhr = noctRhr.value?.low30Mean ?? d.restingHr;
    final effRhr = _finiteInRange(rawEffRhr, 25.0, 160.0);
    rhrSeries.add(effRhr);

    hrDips.add(garminHrDip(d));

    // HRV: prefer Garmin's nightly average, or median of 5-min overnight series.
    double? rmssd = _finiteInRange(d.hrvNightlyMs, 1.0, 350.0);
    if (rmssd == null && d.hrv5MinSeries.isNotEmpty) {
      final vals = [
        for (final s in d.hrv5MinSeries)
          if (s.value.isFinite && s.value >= 1.0 && s.value <= 350.0) s.value,
      ];
      if (vals.isNotEmpty) rmssd = median(vals);
    }
    rmssdSeries.add(rmssd);
    lnRmssdSeries.add(rmssd != null && rmssd > 0 ? math.log(rmssd) : null);

    respSeries.add(_finiteInRange(d.respRate, 4.0, 60.0));

    // Skin temperature:
    //  - If raw overnight °C samples exist, run `nightlySkinTemp` with
    //    `deviceFamily: 'garmin'` (centi-°C) to get settled mean + fraction.
    //  - Otherwise, if Garmin's precomputed nightly deviation °C exists, track
    //    it in centi-°C for `tempIllnessFlag` & `multivariateAnomaly` while
    //    keeping `nightlySkinTemp` honestly absent.
    if (d.skinTempSeriesC.isNotEmpty) {
      final adcSamples = [
        for (final s in d.skinTempSeriesC)
          if (s.value.isFinite && s.value >= 20.0 && s.value <= 45.0)
            AdcSample(s.tsMs.toDouble(), s.value * 100.0),
      ];
      final st = adcSamples.isNotEmpty
          ? nightlySkinTemp(
              adcSamples,
              deviceFamily: kGarminDeviceFamily,
              minSamples: 12,
            )
          : const Metric<SettledSkinTemp>.absent(
              tier: Tier.relative,
              inputs_used: ['garmin_skin_temp_series'],
              note: 'no physiologically valid skin-temperature samples supplied',
            );
      settledTemps.add(st);
      rawTempCentiCSeries.add(st.value?.mean);
    } else {
      settledTemps.add(const Metric<SettledSkinTemp>.absent(
        tier: Tier.relative,
        inputs_used: ['garmin_skin_temp_series'],
        note: 'no overnight skin-temperature sample series supplied',
      ));
      final delta = _finiteInRange(d.skinTempDeltaC, -5.0, 5.0);
      rawTempCentiCSeries.add(delta != null ? delta * 100.0 : null);
    }

    final hyp = garminHypnogramMetrics(d.sleep);
    hypnograms.add(hyp);
    final tstS = hyp.value?.tstS;
    sleepHoursSeries.add(tstS != null && tstS > 0 ? tstS / 3600.0 : null);

    final lut = d.lutealPhase ?? false;
    if (d.lutealPhase != null) anyLuteal = true;
    lutealFlags.add(lut);
  }

  // Cross-day detectors over the full chronological series.
  final illnessDays = illnessCusum(dates, rhrSeries);
  final anomalyDays = multivariateAnomaly(
    dates,
    [
      for (var i = 0; i < n; i++)
        AnomalyFeatures(
          rhr: rhrSeries[i],
          hrv: lnRmssdSeries[i],
          temp: rawTempCentiCSeries[i],
          resp: respSeries[i],
        ),
    ],
  );
  final tempIllnessDays = tempIllnessFlag(
    dates,
    rawTempCentiCSeries,
    luteal: anyLuteal ? lutealFlags : null,
  );

  // Multi-day sleep regularity, debt, social jetlag, and chronotype.
  final sleepLongTerm = evaluateGarminSleepLongTerm(
    days,
    inferWeekendsAsFree: inferWeekendsAsFree,
  );

  // Sequential per-day evaluation (rolling personal baselines — strictly causal,
  // never peeking into future days!).
  final evaluations = <GarminDayEvaluation>[];
  final priorRhrs = <double>[];
  final priorLnRmssds = <double>[];
  final priorLnRmssdDates = <String>[];
  final priorRmssds = <double>[];
  final priorResps = <double>[];
  final priorSettledTemps = <double>[];
  final priorCompositeZs = <double>[];
  final priorQuietHrrs = <double>[];
  final dailyTrimpsForLoad = <double>[];
  DateTime? lastTrimpDate;
  final priorSleepHours = <double>[];
  final priorFreeSleepHours = <double>[];
  final priorStrains = <double>[];
  final priorEfficienciesPct = <double>[];
  final priorWakeMinsOfDay = <double>[];
  GarminPersonalBaselines? snapshotBeforeLastDay;

  // Outcome series aligned to `dates` for journal correlations & changepoints.
  final readinessOutcome = <double?>[];
  final strainOutcome = <double?>[];

  for (var i = 0; i < n; i++) {
    final d = days[i];
    final rhr = rhrSeries[i];
    final rmssd = rmssdSeries[i];
    final lnRmssd = lnRmssdSeries[i];
    final resp = respSeries[i];
    final st = settledTemps[i];
    final hyp = hypnograms[i];
    final wakeHr = wakingHrs[i];

    // 1. Canonical Readiness Composite (trailing baseline strictly before day i).
    final rInputs = <ReadinessInput>[
      hrvInput(lnRmssd, _trailing(priorLnRmssds, readinessBaselineDays)),
      rhrInput(rhr, _trailing(priorRhrs, readinessBaselineDays)),
      respInput(resp, _trailing(priorResps, readinessBaselineDays)),
      tempInput(
        st.value?.mean,
        _trailing(priorSettledTemps, readinessBaselineDays),
        settledFraction: st.value?.settledFraction,
      ),
    ];
    final readinessMetric = readinessComposite(
      rInputs,
      compositeZHistory: _trailing(priorCompositeZs, 60),
    );

    // 2. Plews lnRMSSD Readiness (includes today as last element when present).
    // Pass only the trailing 14 prior nights (windowDays = 7) so multi-year
    // histories stay O(n) with bit-identical output.
    Metric<ReadinessLnRmssd> lnReadinessMetric;
    if (lnRmssd != null) {
      lnReadinessMetric = readinessLnRmssd(
        [..._trailing(priorLnRmssds, 14), lnRmssd],
        dates: [..._trailingStr(priorLnRmssdDates, 14), d.date],
      );
    } else {
      lnReadinessMetric = const Metric<ReadinessLnRmssd>.absent(
        tier: Tier.high,
        inputs_used: ['ln_rmssd'],
        note: 'no nocturnal HRV present for this night',
      );
    }

    // 3. Steady RHR + Personal Quiet Waking HRR + Daily TRIMP + 0–21 Strain.
    final refRhr = steadyRestingHr(rhr, priorRhrs);
    final quietMetric = personalQuietWakingHrr(priorQuietHrrs);

    // Evaluate workouts first (so days without 2-min all-day HR can still sum
    // workout TRIMP cleanly).
    final workoutSummaries = <GarminWorkoutSummary>[
      for (final w in d.workouts)
        evaluateGarminWorkout(w, profile: profile, restingHr: refRhr),
    ];

    Metric<double> dayTrimpMetric;
    if (wakeHr.hrPerMin.isNotEmpty) {
      dayTrimpMetric = banisterTrimp(
        wakeHr.hrPerMin,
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

    Metric<double> strainMetric;
    if (wakeHr.hrPerMin.isNotEmpty && quietMetric.value != null) {
      strainMetric = strainScoreFromSeries(
        wakeHr.hrPerMin,
        restingHr: refRhr,
        maxHr: maxHr,
        quietHrr: quietMetric.value!.hrr,
        sex: profile.sex,
        quietSettled: quietMetric.value!.settled,
        // Same daily banking as the live Today path (daily_live.dart).
        bankDailyLoad: true,
      );
    } else {
      strainMetric = Metric<double>.absent(
        tier: Tier.estimate,
        inputs_used: const ['garmin_waking_hr', 'quiet_waking_hrr'],
        note: wakeHr.hrPerMin.isEmpty
            ? 'need all-day waking HR stream for 0–21 daily strain'
            : quietMetric.note,
      );
    }

    // 4. CTL / ATL / TSB (Fitness / Fatigue / Form) — calendar-gap aware!
    // Snapshot prior load state BEFORE mutating for the final day so
    // `baselinesBeforeLastDay` never double-decays across a pre-today gap.
    final List<double>? trimpsBeforeLastDay =
        i == n - 1 ? List<double>.from(dailyTrimpsForLoad) : null;
    final String? lastTrimpDateBeforeLastDay = (i == n - 1 && lastTrimpDate != null)
        ? '${lastTrimpDate.year.toString().padLeft(4, '0')}-'
            '${lastTrimpDate.month.toString().padLeft(2, '0')}-'
            '${lastTrimpDate.day.toString().padLeft(2, '0')}'
        : null;

    // Pad unobserved calendar gaps with 0.0 rest days so fitness (CTL, 42d)
    // and fatigue (ATL, 7d) decay exponentially across vacations/gaps rather
    // than freezing indefinitely.
    final curDt = calendarDay(d.date);
    appendCalendarLoad(dailyTrimpsForLoad, lastTrimpDate, curDt, dayTrimpMetric.value);
    if (dailyTrimpsForLoad.isNotEmpty) lastTrimpDate = curDt;
    final loadMetric = dailyTrimpsForLoad.isNotEmpty
        ? ctlAtlTsb(dailyTrimpsForLoad)
        : const Metric<LoadState>.absent(
            tier: Tier.estimate,
            inputs_used: ['daily_trimp'],
            note: 'need_baseline:have=0,need=14',
          );

    // 5. Coaching: strictly CAUSAL Sleep Need (only prior nights, never
    // peeking into future nights!), Sleep Performance, Strain Target.
    final causalRecentSleep = priorSleepHours.length > 14
        ? priorSleepHours.sublist(priorSleepHours.length - 14)
        : priorSleepHours;
    final causalDebt = sleepDebt(causalRecentSleep, priorFreeSleepHours);
    final baselineNeedSec = (profile.baselineSleepNeedMin != null &&
            profile.baselineSleepNeedMin! > 0)
        ? profile.baselineSleepNeedMin! * 60.0
        : (causalDebt.value?.osdHours != null
            ? causalDebt.value!.osdHours! * 3600.0
            : (causalDebt.value != null
                ? causalDebt.value!.habitualHours * 3600.0
                : null));
    final debtSec = (causalDebt.value?.debtHours ?? 0.0).clamp(0.0, 3.0) * 3600.0;
    final napCreditSec = d.naps.fold<double>(
      0.0,
      (sum, nap) => sum + (nap.effectiveSleepSec ?? 0),
    );
    final needMetric = baselineNeedSec != null
        ? sleepNeed(
            baselineNeedSec: baselineNeedSec,
            sleepDebtSec: debtSec,
            dayStrain: strainMetric.value ?? 0.0,
            napCreditSec: napCreditSec,
          )
        : const Metric<SleepNeed>.absent(
            tier: Tier.estimate,
            inputs_used: ['sleep_need'],
            note: 'need baseline sleep history or profile baselineSleepNeedMin',
          );

    final perfMetric =
        (hyp.value != null && needMetric.value != null)
            ? sleepPerformance(
                hyp.value!.tstS.toDouble(),
                needMetric.value!.needSec,
              )
            : const Metric<SleepPerformance>.absent(
                tier: Tier.estimate,
                inputs_used: ['sleep_sec', 'need_sec'],
                note: 'need both sleep duration and sleep need',
              );

    final targetMetric = strainTarget(
      recovery0to100: readinessMetric.value?.score,
      ctl: loadMetric.value?.ctl,
      atl: loadMetric.value?.atl,
      tsb: loadMetric.value?.tsb,
    );

    // 6. Within-user Percentile-of-You rankings (strictly vs prior history).
    final pcts = GarminDayPercentiles(
      hrv: rmssd != null
          ? percentileOfYou(rmssd, priorRmssds, better: Better.higher)
          : const Metric<PercentileOfYou>.absent(
              tier: Tier.relative,
              inputs_used: ['hrv_history'],
            ),
      rhr: rhr != null
          ? percentileOfYou(rhr, priorRhrs, better: Better.lower)
          : const Metric<PercentileOfYou>.absent(
              tier: Tier.relative,
              inputs_used: ['rhr_history'],
            ),
      sleepHours: sleepHoursSeries[i] != null
          ? percentileOfYou(
              sleepHoursSeries[i]!,
              priorSleepHours,
              better: Better.higher,
            )
          : const Metric<PercentileOfYou>.absent(
              tier: Tier.relative,
              inputs_used: ['sleep_history'],
            ),
      strain: strainMetric.value != null
          ? percentileOfYou(
              strainMetric.value!,
              priorStrains,
              better: Better.neither,
            )
          : const Metric<PercentileOfYou>.absent(
              tier: Tier.relative,
              inputs_used: ['strain_history'],
            ),
    );

    final nightly = NightlyRecord(
      d.date,
      rhr: rhr,
      lnRmssd: lnRmssd,
      rmssd: rmssd,
      respRate: resp,
      coverage: wakeHr.coverage,
    );

    evaluations.add(GarminDayEvaluation(
      date: d.date,
      nightly: nightly,
      nocturnalRhr: nocturnalRhrs[i],
      hrDip: hrDips[i],
      settledSkinTemp: st,
      readiness: readinessMetric,
      readinessLnRmssd: lnReadinessMetric,
      dailyTrimp: dayTrimpMetric,
      strainScore: strainMetric,
      quietWakingLevel: quietMetric,
      trainingLoad: loadMetric,
      sleep: hyp,
      sleepNeed: needMetric,
      sleepPerformance: perfMetric,
      strainTarget: targetMetric,
      illness: illnessDays[i],
      anomaly: anomalyDays[i],
      tempIllness: tempIllnessDays[i],
      percentiles: pcts,
      workouts: workoutSummaries,
      wakingHrCoverage: wakeHr.coverage,
      hrvDetails: d.hrvDetails,
      sleepDetails: d.sleepDetails,
      dailyDetails: d.dailyDetails,
      intraday: d.intraday,
    ));

    readinessOutcome.add(readinessMetric.value?.score);
    strainOutcome.add(strainMetric.value);

    // Capture strictly-prior baselines right before processing the final day
    // so callers can run `evaluateGarminToday(days.last, ...)` in ONE pass.
    if (i == n - 1) {
      snapshotBeforeLastDay = GarminPersonalBaselines(
        priorRhrs: List<double>.from(priorRhrs),
        priorRmssds: List<double>.from(priorRmssds),
        priorLnRmssds: List<double>.from(priorLnRmssds),
        priorLnRmssdDates: List<String>.from(priorLnRmssdDates),
        priorResps: List<double>.from(priorResps),
        priorSettledTemps: List<double>.from(priorSettledTemps),
        priorCompositeZs: List<double>.from(priorCompositeZs),
        priorQuietWakingHrrs: List<double>.from(priorQuietHrrs),
        priorDailyTrimps: trimpsBeforeLastDay ?? const [],
        priorSleepHours: List<double>.from(priorSleepHours),
        priorStrains: List<double>.from(priorStrains),
        typicalWakeMinOfDay:
            priorWakeMinsOfDay.isNotEmpty ? median(priorWakeMinsOfDay) : null,
        typicalSleepEfficiencyPct: priorEfficienciesPct.isNotEmpty
            ? median(priorEfficienciesPct)
            : null,
        baselineSleepNeedSec: baselineNeedSec,
        currentSleepDebtSec: debtSec,
        lastTrimpDate: lastTrimpDateBeforeLastDay,
      );
    }

    // Update strictly-prior histories AFTER evaluating day i.
    if (rhr != null && rhr.isFinite) priorRhrs.add(rhr);
    if (rmssd != null && rmssd.isFinite) priorRmssds.add(rmssd);
    if (lnRmssd != null && lnRmssd.isFinite) {
      priorLnRmssds.add(lnRmssd);
      priorLnRmssdDates.add(d.date);
    }
    if (resp != null && resp.isFinite) priorResps.add(resp);
    if (st.value != null && st.value!.mean.isFinite) {
      priorSettledTemps.add(st.value!.mean);
    }
    if (readinessMetric.value != null &&
        readinessMetric.value!.compositeZ.isFinite) {
      priorCompositeZs.add(readinessMetric.value!.compositeZ);
    }
    if (wakeHr.hrPerMin.length >= quietHrrTraitMinMinutes) {
      final todayQuiet = dailyQuietWakingHrr(
        wakeHr.hrPerMin,
        restingHr: refRhr,
        maxHr: maxHr,
        minMinutes: quietHrrTraitMinMinutes,
      );
      if (todayQuiet != null) priorQuietHrrs.add(todayQuiet);
    }
    if (sleepHoursSeries[i] != null) {
      priorSleepHours.add(sleepHoursSeries[i]!);
      if (resolveFreeNight(d, inferWeekendsAsFree: inferWeekendsAsFree) ==
          true) {
        priorFreeSleepHours.add(sleepHoursSeries[i]!);
      }
    }
    if (strainMetric.value != null) priorStrains.add(strainMetric.value!);
    if (hyp.value != null) {
      priorEfficienciesPct.add(hyp.value!.efficiency * 100.0);
    }
    final sleepEndMs = d.sleep?.endMs;
    if (sleepEndMs != null) {
      final localEnd = DateTime.fromMillisecondsSinceEpoch(
        sleepEndMs + (d.sleep?.utcOffsetMinutes ?? 0) * 60000,
        isUtc: true,
      );
      priorWakeMinsOfDay.add(
        localEnd.hour * 60.0 + localEnd.minute + localEnd.second / 60.0,
      );
    }
  }

  // Long-term regime changepoints (gap-aware via `dates`).
  final changePoints = GarminChangePoints(
    hrv: _datedCusum(dates, rmssdSeries),
    rhr: _datedCusum(dates, rhrSeries),
    sleepHours: _datedCusum(dates, sleepHoursSeries),
    strain: _datedCusum(dates, strainOutcome),
  );

  // Personal journal tag correlations across the full history.
  final journalRows = <JournalDay>[
    for (final d in days)
      if (d.journalTags.isNotEmpty) JournalDay(d.date, d.journalTags),
  ];
  final correlations = journalRows.isNotEmpty
      ? journalCorrelations(
          journal: journalRows,
          dates: dates,
          outcomes: {
            'hrv_ms': rmssdSeries,
            'rhr_bpm': rhrSeries,
            'readiness': readinessOutcome,
            'sleep_hours': sleepHoursSeries,
          },
        )
      : const <JournalTagCorrelation>[];

  // Monthly (`YYYY-MM`) and Yearly (`YYYY`) rollups for long-term exploration.
  final monthly = _rollupByPrefix(days, evaluations, prefixLen: 7);
  final yearly = _rollupByPrefix(days, evaluations, prefixLen: 4);

  final nextBaselines = GarminPersonalBaselines(
    priorRhrs: priorRhrs,
    priorRmssds: priorRmssds,
    priorLnRmssds: priorLnRmssds,
    priorLnRmssdDates: priorLnRmssdDates,
    priorResps: priorResps,
    priorSettledTemps: priorSettledTemps,
    priorCompositeZs: priorCompositeZs,
    priorQuietWakingHrrs: priorQuietHrrs,
    priorDailyTrimps: dailyTrimpsForLoad,
    priorSleepHours: priorSleepHours,
    priorStrains: priorStrains,
    typicalWakeMinOfDay:
        priorWakeMinsOfDay.isNotEmpty ? median(priorWakeMinsOfDay) : null,
    typicalSleepEfficiencyPct:
        priorEfficienciesPct.isNotEmpty ? median(priorEfficienciesPct) : null,
    baselineSleepNeedSec: sleepLongTerm.sleepDebt.value?.osdHours != null
        ? sleepLongTerm.sleepDebt.value!.osdHours! * 3600.0
        : (sleepLongTerm.sleepDebt.value != null
            ? sleepLongTerm.sleepDebt.value!.habitualHours * 3600.0
            : null),
    currentSleepDebtSec:
        (sleepLongTerm.sleepDebt.value?.debtHours ?? 0.0).clamp(0.0, 3.0) *
            3600.0,
    lastTrimpDate: days.last.date,
  );

  return GarminHistoryReport(
    days: evaluations,
    sleepLongTerm: sleepLongTerm,
    changePoints: changePoints,
    journalCorrelations: correlations,
    monthlySummaries: monthly,
    yearlySummaries: yearly,
    baselinesBeforeLastDay:
        snapshotBeforeLastDay ?? const GarminPersonalBaselines(),
    baselinesForNextDay: nextBaselines,
  );
}

List<double> _trailing(List<double> xs, int n) =>
    xs.length > n ? xs.sublist(xs.length - n) : xs;

List<String> _trailingStr(List<String> xs, int n) =>
    xs.length > n ? xs.sublist(xs.length - n) : xs;

double? _finiteInRange(double? v, double min, double max) =>
    (v != null && v.isFinite && v >= min && v <= max) ? v : null;

/// Drops days with malformed dates, merges duplicate dates (later entries win
/// per field) and sorts by date: the exact day list [evaluateGarminHistory]
/// evaluates. Package-internal: hidden from the public `garmin.dart` library.
List<GarminDayInput> deduplicateAndSortGarminDays(
  List<GarminDayInput> rawDays,
) {
  final byDate = <String, GarminDayInput>{};
  for (final d in rawDays) {
    final s = d.date.trim();
    if (s != d.date || calendarDay(s) == null) continue;
    final prev = byDate[s];
    if (prev == null) {
      byDate[s] = d;
    } else {
      byDate[s] = GarminDayInput(
        date: s,
        restingHr: d.restingHr ?? prev.restingHr,
        hrvNightlyMs: d.hrvNightlyMs ?? prev.hrvNightlyMs,
        hrv5MinSeries:
            d.hrv5MinSeries.isNotEmpty ? d.hrv5MinSeries : prev.hrv5MinSeries,
        hrSeries: d.hrSeries.isNotEmpty ? d.hrSeries : prev.hrSeries,
        respRate: d.respRate ?? prev.respRate,
        skinTempDeltaC: d.skinTempDeltaC ?? prev.skinTempDeltaC,
        skinTempSeriesC: d.skinTempSeriesC.isNotEmpty
            ? d.skinTempSeriesC
            : prev.skinTempSeriesC,
        spo2Avg: d.spo2Avg ?? prev.spo2Avg,
        garminSleepScore: d.garminSleepScore ?? prev.garminSleepScore,
        garminSleepNeedMin: d.garminSleepNeedMin ?? prev.garminSleepNeedMin,
        garminTrainingReadiness:
            d.garminTrainingReadiness ?? prev.garminTrainingReadiness,
        stressAvg: d.stressAvg ?? prev.stressAvg,
        bodyBatteryMin: d.bodyBatteryMin ?? prev.bodyBatteryMin,
        bodyBatteryMax: d.bodyBatteryMax ?? prev.bodyBatteryMax,
        steps: d.steps ?? prev.steps,
        hrvDetails: d.hrvDetails?.mergedWith(prev.hrvDetails) ?? prev.hrvDetails,
        sleepDetails:
            d.sleepDetails?.mergedWith(prev.sleepDetails) ?? prev.sleepDetails,
        dailyDetails:
            d.dailyDetails?.mergedWith(prev.dailyDetails) ?? prev.dailyDetails,
        intraday: d.intraday?.mergedWith(prev.intraday) ?? prev.intraday,
        sleep: (d.sleep?.effectiveSleepSec ?? 0) > 0 ? d.sleep : prev.sleep,
        naps: d.naps.isNotEmpty ? d.naps : prev.naps,
        workouts: d.workouts.isNotEmpty ? d.workouts : prev.workouts,
        lutealPhase: d.lutealPhase ?? prev.lutealPhase,
        journalTags: {...prev.journalTags, ...d.journalTags},
      );
    }
  }
  final keys = byDate.keys.toList()..sort();
  return [for (final k in keys) byDate[k]!];
}

List<({String date, CusumDetection detection})> _datedCusum(
  List<String> dates,
  List<double?> values,
) {
  final compactedVals = <double>[];
  final compactedDates = <String>[];
  for (var i = 0; i < values.length; i++) {
    final v = values[i];
    if (v != null && v.isFinite) {
      compactedVals.add(v);
      compactedDates.add(dates[i]);
    }
  }
  if (compactedVals.isEmpty) return const [];
  final dets = cusumChangePoints(compactedVals, dates: compactedDates);
  return [
    for (final det in dets)
      (date: compactedDates[det.index], detection: det),
  ];
}

List<GarminPeriodSummary> _rollupByPrefix(
  List<GarminDayInput> inputs,
  List<GarminDayEvaluation> evals, {
  required int prefixLen,
}) {
  final grouped = <String, List<int>>{};
  for (var i = 0; i < evals.length; i++) {
    final d = evals[i].date;
    if (d.length < prefixLen) continue;
    final key = d.substring(0, prefixLen);
    (grouped[key] ??= <int>[]).add(i);
  }
  final keys = grouped.keys.toList()..sort();
  final out = <GarminPeriodSummary>[];

  for (final key in keys) {
    final idxs = grouped[key]!;
    final hrvs = <double>[];
    final rhrs = <double>[];
    final resps = <double>[];
    final readiness = <double>[];
    final strains = <double>[];
    final sleepH = <double>[];
    final sleepEff = <double>[];
    final ctls = <double>[];
    final steps = <double>[];
    var totalTrimp = 0.0;
    var workoutCount = 0;
    var totalWorkoutMin = 0.0;
    var illnessRed = 0;
    var anomalyFlagged = 0;

    for (final idx in idxs) {
      final inp = inputs[idx];
      final ev = evals[idx];
      if (ev.nightly.rmssd != null) hrvs.add(ev.nightly.rmssd!);
      if (ev.nightly.rhr != null) rhrs.add(ev.nightly.rhr!);
      if (ev.nightly.respRate != null) resps.add(ev.nightly.respRate!);
      if (ev.readiness.value != null) readiness.add(ev.readiness.value!.score);
      if (ev.strainScore.value != null) strains.add(ev.strainScore.value!);
      if (ev.sleep.value != null && ev.sleep.value!.tstS > 0) {
        sleepH.add(ev.sleep.value!.tstS / 3600.0);
        sleepEff.add(ev.sleep.value!.efficiency * 100.0);
      }
      if (ev.trainingLoad.value != null) ctls.add(ev.trainingLoad.value!.ctl);
      if (inp.steps != null && inp.steps! >= 0) steps.add(inp.steps!.toDouble());
      if (ev.dailyTrimp.value != null &&
          ev.dailyTrimp.value!.isFinite &&
          ev.dailyTrimp.value! >= 0) {
        totalTrimp += ev.dailyTrimp.value!;
      }
      workoutCount += ev.workouts.length;
      for (final w in ev.workouts) {
        if (w.durationMin.isFinite && w.durationMin > 0) {
          totalWorkoutMin += w.durationMin;
        }
      }
      if (ev.illness.state.name == 'red') illnessRed++;
      if (ev.anomaly.flagged) anomalyFlagged++;
    }

    out.add(GarminPeriodSummary(
      period: key,
      daysObserved: idxs.length,
      hrvMs: GarminMetricDistribution.fromValues(hrvs),
      rhrBpm: GarminMetricDistribution.fromValues(rhrs),
      respRate: GarminMetricDistribution.fromValues(resps),
      readinessScore: GarminMetricDistribution.fromValues(readiness),
      strainScore: GarminMetricDistribution.fromValues(strains),
      sleepHours: GarminMetricDistribution.fromValues(sleepH),
      sleepEfficiencyPct: GarminMetricDistribution.fromValues(sleepEff),
      ctl: GarminMetricDistribution.fromValues(ctls),
      steps: GarminMetricDistribution.fromValues(steps),
      totalTrimp: totalTrimp,
      workoutCount: workoutCount,
      totalWorkoutMin: totalWorkoutMin,
      illnessRedDays: illnessRed,
      anomalyFlaggedDays: anomalyFlagged,
    ));
  }
  return out;
}
