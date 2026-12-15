// OpenStrap ChatGPT-Coach SQL-view row exporter for Garmin data.
//
// Translates [GarminIntradaySnapshot] / [GarminHistoryReport] into exact,
// schema-compatible row maps matching OpenStrap Edge's read-only Coach views
// (`v_metric`, `v_series`, `v_hypnogram`, `v_sessions`, `v_baselines`), so
// "Sign in with ChatGPT" (`coach_chatgpt.dart`) can query days, months, and
// years of Garmin metrics directly via `run_sql` with zero extra translation.
//
// HONESTY (Coach Law #2 — "ABSENT IS AN ANSWER"):
//   * Absent / null / non-finite values are OMITTED, never written as `0.0`.
//   * Timestamps in `v_series`, `v_hypnogram`, and `v_sessions` are Unix epoch
//     SECONDS (matching OpenStrap Edge's SQLite schema).
//   * Workout `source` is stamped `'garmin'`.

import 'dart:convert' show jsonEncode;

import '../onehz/util.dart' show mean, robustZ, round6;
import 'daily_live.dart';
import 'models.dart';
import 'pipeline.dart';

/// One scalar row for OpenStrap's `metric_series` / `v_metric` view.
class CoachMetricRow {
  final String date;
  final String key;
  final double value;
  const CoachMetricRow({
    required this.date,
    required this.key,
    required this.value,
  });

  Map<String, Object?> toMap() => {
        'date': date,
        'key': key,
        'value': round6(value),
      };
}

/// One intraday point for OpenStrap's `v_series(date, series, t, v)` view.
class CoachSeriesRow {
  final String date;

  /// Canonical OpenStrap series name: `'hr_curve'`, `'strain_curve'`,
  /// `'hrv_timeline'`, or `'skin_temp_day'`.
  final String series;

  /// Unix timestamp in whole SECONDS.
  final int t;
  final double v;
  const CoachSeriesRow({
    required this.date,
    required this.series,
    required this.t,
    required this.v,
  });

  Map<String, Object?> toMap() => {
        'date': date,
        'series': series,
        't': t,
        'v': round6(v),
      };
}

/// One stage span for OpenStrap's `v_hypnogram(date, start_ts, end_ts, stage)`.
class CoachHypnogramRow {
  final String date;
  final int startTs; // epoch seconds
  final int endTs; // epoch seconds
  final String stage; // wake | light | deep | rem
  const CoachHypnogramRow({
    required this.date,
    required this.startTs,
    required this.endTs,
    required this.stage,
  });

  Map<String, Object> toMap() => {
        'date': date,
        'start_ts': startTs,
        'end_ts': endTs,
        'stage': stage,
      };
}

/// One workout row for OpenStrap's `v_sessions` view.
class CoachSessionRow {
  final String id;
  final int startTs; // epoch seconds
  final int endTs; // epoch seconds
  final String date;
  final String type;
  final String status;
  final double? calories;
  final double? maxHr;
  final double durationMin;
  final double? hrrBpm;
  final String source;
  final String? zoneMinJson;

  /// Garmin activity extras; emitted in [toMap] only when present so the
  /// base `v_sessions` columns stay unchanged for older data. The activity
  /// name is deliberately absent: Garmin auto-names activities
  /// "<City> <Sport>", which would leak the home city to the coach model.
  final double? elevationGainM;
  final double? averageSpeedMps;
  final double? aerobicTrainingEffect;
  final double? anaerobicTrainingEffect;
  final double? vo2MaxValue;

  const CoachSessionRow({
    required this.id,
    required this.startTs,
    required this.endTs,
    required this.date,
    required this.type,
    this.status = 'done',
    this.calories,
    this.maxHr,
    required this.durationMin,
    this.hrrBpm,
    this.source = kGarminDeviceFamily,
    this.zoneMinJson,
    this.elevationGainM,
    this.averageSpeedMps,
    this.aerobicTrainingEffect,
    this.anaerobicTrainingEffect,
    this.vo2MaxValue,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'start_ts': startTs,
        'end_ts': endTs,
        'date': date,
        'type': type,
        'status': status,
        'calories': calories == null ? null : round6(calories!),
        'max_hr': maxHr == null ? null : round6(maxHr!),
        'duration_min': round6(durationMin),
        'hrr_bpm': hrrBpm == null ? null : round6(hrrBpm!),
        'source': source,
        'zone_min_json': zoneMinJson,
        if (elevationGainM != null) 'elevation_gain_m': round6(elevationGainM!),
        if (averageSpeedMps != null)
          'average_speed_mps': round6(averageSpeedMps!),
        if (aerobicTrainingEffect != null)
          'aerobic_te': round6(aerobicTrainingEffect!),
        if (anaerobicTrainingEffect != null)
          'anaerobic_te': round6(anaerobicTrainingEffect!),
        if (vo2MaxValue != null) 'vo2max': round6(vo2MaxValue!),
      };
}

/// One summary row for OpenStrap's `v_baselines(key, value, mean, z, delta, ratio, n, updated_at)`.
class CoachBaselineRow {
  final String key;
  final double value;
  final double meanValue;
  final double? z;
  final double delta;
  final double? ratio;
  final int n;
  final int updatedAt; // epoch seconds

  const CoachBaselineRow({
    required this.key,
    required this.value,
    required this.meanValue,
    this.z,
    required this.delta,
    this.ratio,
    required this.n,
    required this.updatedAt,
  });

  Map<String, Object?> toMap() => {
        'key': key,
        'value': round6(value),
        'mean': round6(meanValue),
        'z': z == null ? null : round6(z!),
        'delta': round6(delta),
        'ratio': ratio == null ? null : round6(ratio!),
        'n': n,
        'updated_at': updatedAt,
      };
}

/// Complete Coach-DB export bundle for one day (or an entire multi-year history).
class GarminCoachExport {
  final List<CoachMetricRow> metrics;
  final List<CoachSeriesRow> series;
  final List<CoachHypnogramRow> hypnogram;
  final List<CoachSessionRow> sessions;
  final List<CoachBaselineRow> baselines;

  const GarminCoachExport({
    required this.metrics,
    required this.series,
    required this.hypnogram,
    required this.sessions,
    required this.baselines,
  });

  Map<String, dynamic> toJson() => {
        'metrics': [for (final m in metrics) m.toMap()],
        'series': [for (final s in series) s.toMap()],
        'hypnogram': [for (final h in hypnogram) h.toMap()],
        'sessions': [for (final w in sessions) w.toMap()],
        'baselines': [for (final b in baselines) b.toMap()],
      };
}

/// Export one live [GarminIntradaySnapshot] + its raw [GarminDayInput] + prior
/// [GarminPersonalBaselines] into OpenStrap Coach SQL view rows.
GarminCoachExport exportGarminDayForCoach({
  required GarminDayInput input,
  required GarminIntradaySnapshot snapshot,
  GarminPersonalBaselines? baselines,
  int? updatedAtEpochSec,
}) {
  final metrics = <CoachMetricRow>[];
  void addMetric(String key, double? v) {
    if (v != null && v.isFinite) {
      metrics.add(CoachMetricRow(date: snapshot.date, key: key, value: v));
    }
  }

  addMetric('rhr', snapshot.rhr);
  addMetric('rmssd', snapshot.rmssd);
  addMetric('readiness', snapshot.readiness.value?.score);
  addMetric('strain', snapshot.strainScore.value);
  addMetric('trimp', snapshot.dailyTrimp.value);
  addMetric('resp_rate', snapshot.respRate);
  addMetric('stress', snapshot.stressAvg);
  addMetric('dip_pct', snapshot.hrDip.value?.dipPct);
  addMetric('hrv_cv', snapshot.readinessLnRmssd.value?.cvPct);
  addMetric('calories', snapshot.energy?.activeKcal);
  addMetric('calories_total', snapshot.energy?.totalKcal);
  addMetric('steps', snapshot.steps?.toDouble());
  addMetric('ctl', snapshot.trainingLoad.value?.ctl);
  addMetric('atl', snapshot.trainingLoad.value?.atl);
  addMetric('tsb', snapshot.trainingLoad.value?.tsb);
  addMetric('garmin_sleep_score', input.garminSleepScore);
  addMetric('garmin_sleep_need_min', input.garminSleepNeedMin);
  addMetric('garmin_training_readiness', input.garminTrainingReadiness);
  addMetric('body_battery_max', input.bodyBatteryMax);
  addMetric('body_battery_min', input.bodyBatteryMin);
  for (final m in [
    ...?input.hrvDetails?.toCoachMetrics().entries,
    ...?input.sleepDetails?.toCoachMetrics().entries,
    ...?input.dailyDetails?.toCoachMetrics().entries,
  ]) {
    addMetric(m.key, m.value);
  }

  if (snapshot.hrStats != null) {
    addMetric('worn_min', snapshot.hrStats!.coveredWakingMinutes.toDouble());
  }

  // Sleep metrics (minutes & 0..100 efficiency %, matching v_daily; omit stage
  // breakdowns when Garmin provided only a total duration without stages).
  final hyp = snapshot.sleep.value;
  final hasStageBreakdown = (input.sleep?.stages.isNotEmpty ?? false) ||
      input.sleep?.deepSec != null ||
      input.sleep?.remSec != null ||
      input.sleep?.lightSec != null;
  if (hyp != null && hyp.tstS > 0) {
    addMetric('tst_min', hyp.tstS / 60.0);
    if (hasStageBreakdown) {
      addMetric('deep_min', hyp.deepMin);
      addMetric('rem_min', hyp.remMin);
      addMetric('light_min', hyp.lightMin);
    }
    addMetric('efficiency', hyp.efficiency * 100.0);
  }

  // Nap minutes.
  final napSec = input.naps.fold<int>(
    0,
    (sum, nap) => sum + (nap.effectiveSleepSec ?? 0),
  );
  if (napSec > 0) {
    addMetric('nap_min', napSec / 60.0);
  }

  // Best post-workout HR recovery bpm observed today (if any).
  double? bestHrr;
  for (final w in snapshot.workouts) {
    final d = w.hrRecovery.value?.dropBpm;
    if (d != null && d.isFinite && (bestHrr == null || d > bestHrr)) {
      bestHrr = d;
    }
  }
  addMetric('hrr_bpm', bestHrr);

  // Skin-temp z against prior baseline when available (relative, never °C).
  if (baselines != null &&
      snapshot.settledSkinTemp.value != null &&
      baselines.priorSettledTemps.length >= 7) {
    final z = robustZ(
      snapshot.settledSkinTemp.value!.mean,
      baselines.priorSettledTemps,
    );
    addMetric('skin_temp_z', z);
  }

  // Intraday series rows (epoch SECONDS).
  final series = <CoachSeriesRow>[];
  for (final p in input.hrSeries) {
    if (p.value.isFinite && p.value > 0) {
      series.add(CoachSeriesRow(
        date: snapshot.date,
        series: 'hr_curve',
        t: (p.tsMs / 1000.0).round(),
        v: p.value,
      ));
    }
  }
  for (final p in snapshot.strainCurve) {
    if (p.value.isFinite) {
      series.add(CoachSeriesRow(
        date: snapshot.date,
        series: 'strain_curve',
        t: (p.tsMs / 1000.0).round(),
        v: p.value,
      ));
    }
  }
  for (final p in snapshot.hrv5MinCurve) {
    if (p.value.isFinite && p.value > 0) {
      series.add(CoachSeriesRow(
        date: snapshot.date,
        series: 'hrv_timeline',
        t: (p.tsMs / 1000.0).round(),
        v: p.value,
      ));
    }
  }
  for (final p in input.skinTempSeriesC) {
    if (p.value.isFinite) {
      series.add(CoachSeriesRow(
        date: snapshot.date,
        series: 'skin_temp_day',
        t: (p.tsMs / 1000.0).round(),
        v: p.value * 100.0, // centi-°C relative channel
      ));
    }
  }

  // Hypnogram rows (epoch SECONDS).
  final hypnogram = <CoachHypnogramRow>[];
  final stages = input.sleep?.stages ?? const [];
  for (final s in stages) {
    if (s.endMs > s.startMs) {
      hypnogram.add(CoachHypnogramRow(
        date: snapshot.date,
        startTs: (s.startMs / 1000.0).round(),
        endTs: (s.endMs / 1000.0).round(),
        stage: s.stage,
      ));
    }
  }

  // Workout sessions (epoch SECONDS).
  final sessions = <CoachSessionRow>[];
  for (var i = 0; i < snapshot.workouts.length; i++) {
    final w = snapshot.workouts[i];
    final rawW = i < input.workouts.length ? input.workouts[i] : null;
    final zones = w.timeInZone;
    sessions.add(CoachSessionRow(
      id: w.id ?? 'garmin_${snapshot.date}_$i',
      startTs: (w.startMs / 1000.0).round(),
      endTs: (w.endMs / 1000.0).round(),
      date: snapshot.date,
      type: w.sport,
      calories: w.estimatedKcal ?? rawW?.garminCaloriesKcal,
      maxHr: w.maxHr,
      durationMin: w.durationMin,
      hrrBpm: w.hrRecovery.value?.dropBpm,
      source: kGarminDeviceFamily,
      zoneMinJson: zones != null
          ? jsonEncode([for (final s in zones.seconds) round6(s / 60.0)])
          : null,
      elevationGainM: w.elevationGainM,
      averageSpeedMps: w.averageSpeedMps,
      aerobicTrainingEffect: w.aerobicTrainingEffect,
      anaerobicTrainingEffect: w.anaerobicTrainingEffect,
      vo2MaxValue: w.vo2MaxValue,
    ));
  }

  // Personal baselines for `v_baselines`.
  final baselineRows = <CoachBaselineRow>[];
  if (baselines != null) {
    final tsSec = updatedAtEpochSec ??
        ((snapshot.hrStats?.lastSampleTsMs ?? 0) / 1000.0).round();
    void addBaseline(String key, double? current, List<double> hist) {
      if (current == null || !current.isFinite || hist.length < 3) return;
      final m = mean(hist);
      if (m == null || !m.isFinite) return;
      baselineRows.add(CoachBaselineRow(
        key: key,
        value: current,
        meanValue: m,
        z: robustZ(current, hist),
        delta: current - m,
        ratio: m != 0 ? current / m : null,
        n: hist.length,
        updatedAt: tsSec,
      ));
    }

    addBaseline('rhr', snapshot.rhr, baselines.priorRhrs);
    addBaseline('rmssd', snapshot.rmssd, baselines.priorRmssds);
    addBaseline('resp_rate', snapshot.respRate, baselines.priorResps);
    addBaseline('strain', snapshot.strainScore.value, baselines.priorStrains);
    if (hyp != null && hyp.tstS > 0) {
      addBaseline(
        'tst_min',
        hyp.tstS / 60.0,
        [for (final h in baselines.priorSleepHours) h * 60.0],
      );
    }
  }

  return GarminCoachExport(
    metrics: metrics,
    series: series,
    hypnogram: hypnogram,
    sessions: sessions,
    baselines: baselineRows,
  );
}

/// Export an entire multi-month / multi-year [GarminHistoryReport] (paired
/// with its input days) into OpenStrap Coach SQL view rows.
GarminCoachExport exportGarminHistoryForCoach({
  required List<GarminDayInput> rawDays,
  required GarminHistoryReport report,
  int? updatedAtEpochSec,
}) {
  // Pair each evaluation with the same merged day the pipeline evaluated, so
  // duplicate dates keep raw fields (calories, curves) aligned with
  // `ev.workouts` by index.
  final byDate = {
    for (final d in deduplicateAndSortGarminDays(rawDays)) d.date: d,
  };
  final metrics = <CoachMetricRow>[];
  final series = <CoachSeriesRow>[];
  final hypnogram = <CoachHypnogramRow>[];
  final sessions = <CoachSessionRow>[];

  for (final ev in report.days) {
    final inp = byDate[ev.date];
    void addMetric(String key, double? v) {
      if (v != null && v.isFinite) {
        metrics.add(CoachMetricRow(date: ev.date, key: key, value: v));
      }
    }

    addMetric('rhr', ev.nightly.rhr);
    addMetric('rmssd', ev.nightly.rmssd);
    addMetric('readiness', ev.readiness.value?.score);
    addMetric('strain', ev.strainScore.value);
    addMetric('trimp', ev.dailyTrimp.value);
    addMetric('resp_rate', ev.nightly.respRate);
    addMetric('stress', inp?.stressAvg);
    addMetric('dip_pct', ev.hrDip.value?.dipPct);
    addMetric('hrv_cv', ev.readinessLnRmssd.value?.cvPct);
    addMetric('steps', inp?.steps?.toDouble());
    addMetric('ctl', ev.trainingLoad.value?.ctl);
    addMetric('atl', ev.trainingLoad.value?.atl);
    addMetric('tsb', ev.trainingLoad.value?.tsb);
    addMetric('garmin_sleep_score', inp?.garminSleepScore);
    addMetric('garmin_sleep_need_min', inp?.garminSleepNeedMin);
    addMetric('garmin_training_readiness', inp?.garminTrainingReadiness);
    addMetric('body_battery_max', inp?.bodyBatteryMax);
    addMetric('body_battery_min', inp?.bodyBatteryMin);
    // Prefer the evaluation's de-duplicated details; fall back to the raw day.
    for (final m in [
      ...?(ev.hrvDetails ?? inp?.hrvDetails)?.toCoachMetrics().entries,
      ...?(ev.sleepDetails ?? inp?.sleepDetails)?.toCoachMetrics().entries,
      ...?(ev.dailyDetails ?? inp?.dailyDetails)?.toCoachMetrics().entries,
    ]) {
      addMetric(m.key, m.value);
    }

    final hyp = ev.sleep.value;
    final hasStageBreakdown = (inp?.sleep?.stages.isNotEmpty ?? false) ||
        inp?.sleep?.deepSec != null ||
        inp?.sleep?.remSec != null ||
        inp?.sleep?.lightSec != null;
    if (hyp != null && hyp.tstS > 0) {
      addMetric('tst_min', hyp.tstS / 60.0);
      if (hasStageBreakdown) {
        addMetric('deep_min', hyp.deepMin);
        addMetric('rem_min', hyp.remMin);
        addMetric('light_min', hyp.lightMin);
      }
      addMetric('efficiency', hyp.efficiency * 100.0);
    }

    if (inp != null) {
      final napSec = inp.naps.fold<int>(
        0,
        (sum, nap) => sum + (nap.effectiveSleepSec ?? 0),
      );
      if (napSec > 0) addMetric('nap_min', napSec / 60.0);

      for (final p in inp.hrSeries) {
        if (p.value.isFinite && p.value > 0) {
          series.add(CoachSeriesRow(
            date: ev.date,
            series: 'hr_curve',
            t: (p.tsMs / 1000.0).round(),
            v: p.value,
          ));
        }
      }
      for (final p in inp.hrv5MinSeries) {
        if (p.value.isFinite && p.value > 0) {
          series.add(CoachSeriesRow(
            date: ev.date,
            series: 'hrv_timeline',
            t: (p.tsMs / 1000.0).round(),
            v: p.value,
          ));
        }
      }

      for (final s in inp.sleep?.stages ?? const <GarminSleepStage>[]) {
        if (s.endMs > s.startMs) {
          hypnogram.add(CoachHypnogramRow(
            date: ev.date,
            startTs: (s.startMs / 1000.0).round(),
            endTs: (s.endMs / 1000.0).round(),
            stage: s.stage,
          ));
        }
      }
    }

    for (var i = 0; i < ev.workouts.length; i++) {
      final w = ev.workouts[i];
      final rawW =
          (inp != null && i < inp.workouts.length) ? inp.workouts[i] : null;
      final zones = w.timeInZone;
      sessions.add(CoachSessionRow(
        id: w.id ?? 'garmin_${ev.date}_$i',
        startTs: (w.startMs / 1000.0).round(),
        endTs: (w.endMs / 1000.0).round(),
        date: ev.date,
        type: w.sport,
        calories: w.estimatedKcal ?? rawW?.garminCaloriesKcal,
        maxHr: w.maxHr,
        durationMin: w.durationMin,
        hrrBpm: w.hrRecovery.value?.dropBpm,
        source: kGarminDeviceFamily,
        zoneMinJson: zones != null
            ? jsonEncode([for (final s in zones.seconds) round6(s / 60.0)])
            : null,
          elevationGainM: w.elevationGainM,
        averageSpeedMps: w.averageSpeedMps,
        aerobicTrainingEffect: w.aerobicTrainingEffect,
        anaerobicTrainingEffect: w.anaerobicTrainingEffect,
        vo2MaxValue: w.vo2MaxValue,
      ));
    }
  }

  // Baselines from the latest day against the days before it (causal, like
  // the day export): the latest value must not be part of its own baseline.
  final baselineRows = <CoachBaselineRow>[];
  final latest = report.latestDay;
  if (latest != null) {
    final b = report.baselinesBeforeLastDay;
    final tsSec = updatedAtEpochSec ?? 0;
    void addBaseline(String key, double? current, List<double> hist) {
      if (current == null || !current.isFinite || hist.length < 3) return;
      final m = mean(hist);
      if (m == null || !m.isFinite) return;
      baselineRows.add(CoachBaselineRow(
        key: key,
        value: current,
        meanValue: m,
        z: robustZ(current, hist),
        delta: current - m,
        ratio: m != 0 ? current / m : null,
        n: hist.length,
        updatedAt: tsSec,
      ));
    }

    addBaseline('rhr', latest.nightly.rhr, b.priorRhrs);
    addBaseline('rmssd', latest.nightly.rmssd, b.priorRmssds);
    addBaseline('resp_rate', latest.nightly.respRate, b.priorResps);
    addBaseline('strain', latest.strainScore.value, b.priorStrains);
  }

  return GarminCoachExport(
    metrics: metrics,
    series: series,
    hypnogram: hypnogram,
    sessions: sessions,
    baselines: baselineRows,
  );
}
