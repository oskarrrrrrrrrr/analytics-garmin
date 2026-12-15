// Garmin sleep adapter.
//
// Translates Garmin sleep sessions (stage spans from Garmin Connect / FIT or
// summary durations from Intervals.icu) into OpenStrap's sleep accounting,
// Phillips 2017 epoch-by-epoch Sleep Regularity Index (`phillipsSri`),
// unconstrained-night `sleepDebt`, circular `socialJetlag`, and MCTQ
// `chronotype`.
//
// HONESTY: Garmin's optical+accel sleep stages are wrist-estimated, not PSG.
// We preserve every stage span without imputing missing spans or gaps, and we
// pass strict validity masks into `phillipsSri` so unobserved days never
// fabricate regularity.

import '../aggregate/aggregator.dart';
import '../onehz/human/circadian_lifestyle.dart'
    show Chronotype, SocialJetlag, chronotype, socialJetlag;
import '../onehz/human/sleep_regularity.dart' show SleepDebt, sleepDebt;
import '../onehz/sleep/hypnogram.dart'
    show HypnogramMetrics, SleepSession, StageSegment;
import '../onehz/sleep/hypnogram_aggregator.dart' show HypnogramAggregator;
import '../onehz/sleep/sri.dart' show SriResult, phillipsSri;
import '../onehz/types.dart' show Metric, Tier;
import 'models.dart';

/// Convert a [GarminSleepInput] into an OpenStrap [SleepSession] (timestamps
/// in Unix seconds, matching `SleepSession` & `HypnogramAggregator`).
///
/// Returns null when start/end bounds are missing or non-positive.
SleepSession? garminSleepToSession(
  GarminSleepInput sleep, {
  int? restingHr,
  double? avgHrv,
}) {
  final startMs = sleep.startMs;
  final endMs = sleep.endMs;
  if (startMs == null || endMs == null || endMs <= startMs) return null;

  final startS = (startMs / 1000.0).round();
  final endS = (endMs / 1000.0).round();
  final segments = <StageSegment>[
    for (final s in sleep.stages)
      if (s.endMs > s.startMs)
        StageSegment(
          (s.startMs / 1000.0).round(),
          (s.endMs / 1000.0).round(),
          s.stage,
        ),
  ]..sort((a, b) => a.start.compareTo(b.start));

  final tibS = endS - startS;
  final effSec = sleep.effectiveSleepSec;
  final efficiency = (tibS > 0 && effSec != null)
      ? (effSec / tibS).clamp(0.0, 1.0)
      : 0.0;

  return SleepSession(
    start: startS,
    end: endS,
    efficiency: efficiency,
    stages: segments,
    restingHr: restingHr,
    avgHrv: avgHrv,
  );
}

/// Compute AASM-style [HypnogramMetrics] from a [GarminSleepInput] using
/// OpenStrap's [HypnogramAggregator] when stage spans exist, or an honest
/// summary-level metric when only Garmin stage totals exist.
Metric<HypnogramMetrics> garminHypnogramMetrics(GarminSleepInput? sleep) {
  const inputs = ['garmin_sleep'];
  if (sleep == null) {
    return const Metric<HypnogramMetrics>.absent(
      tier: Tier.estimate,
      inputs_used: inputs,
      note: 'no Garmin sleep session present',
    );
  }

  // Path 1: full scored stage spans -> canonical HypnogramAggregator.
  if (sleep.stages.isNotEmpty &&
      sleep.startMs != null &&
      sleep.endMs != null &&
      sleep.endMs! > sleep.startMs!) {
    final startS = (sleep.startMs! / 1000.0).round();
    final endS = (sleep.endMs! / 1000.0).round();
    final segs = <StageSegment>[
      for (final s in sleep.stages)
        if (s.endMs > s.startMs)
          StageSegment(
            (s.startMs / 1000.0).round(),
            (s.endMs / 1000.0).round(),
            s.stage,
          ),
    ]..sort((a, b) => a.start.compareTo(b.start));
    final agg = HypnogramAggregator(startS, endS);
    final m = agg.runList(segs);
    return Metric<HypnogramMetrics>(
      value: m,
      confidence: 0.65,
      tier: Tier.estimate,
      inputs_used: const ['garmin_sleep_stages'],
      note: 'hypnogram metrics from Garmin stage spans (wrist estimate, not PSG)',
    );
  }

  // Path 2: summary-only totals (e.g. Intervals.icu `sleepSecs` or Garmin DTO
  // totals without `sleepLevels`). Never fabricate SOL/REM-latency/disturbances.
  final tstS = sleep.effectiveSleepSec;
  if (tstS == null || tstS <= 0) {
    return const Metric<HypnogramMetrics>.absent(
      tier: Tier.estimate,
      inputs_used: inputs,
      note: 'sleep session contains neither stage spans nor positive sleep duration',
    );
  }
  final awakeS = (sleep.awakeSec ?? 0) < 0 ? 0 : (sleep.awakeSec ?? 0);
  final deepS = (sleep.deepSec ?? 0) < 0 ? 0 : (sleep.deepSec ?? 0);
  final lightS = (sleep.lightSec ?? 0) < 0 ? 0 : (sleep.lightSec ?? 0);
  final remS = (sleep.remSec ?? 0) < 0 ? 0 : (sleep.remSec ?? 0);
  final rawTibS = (sleep.startMs != null &&
          sleep.endMs != null &&
          sleep.endMs! > sleep.startMs!)
      ? ((sleep.endMs! - sleep.startMs!) / 1000.0).round()
      : tstS + awakeS;
  final tibS = rawTibS < tstS ? tstS : rawTibS;
  final deepMin = deepS / 60.0;
  final lightMin = lightS / 60.0;
  final remMin = remS / 60.0;
  final eff = tibS > 0 ? (tstS / tibS).clamp(0.0, 1.0) : 1.0;

  return Metric<HypnogramMetrics>(
    value: HypnogramMetrics(
      tibS: tibS,
      tstS: tstS,
      sptS: tstS + awakeS,
      solS: null,
      remLatencyS: double.nan,
      wasoS: awakeS,
      efficiency: eff,
      disturbances: 0,
      deepMin: deepMin,
      remMin: remMin,
      lightMin: lightMin,
      deepPct: (deepS / tstS * 100.0).clamp(0.0, 100.0),
      remPct: (remS / tstS * 100.0).clamp(0.0, 100.0),
      lightPct: (lightS / tstS * 100.0).clamp(0.0, 100.0),
    ),
    confidence: 0.45,
    tier: Tier.estimate,
    inputs_used: const ['garmin_sleep_summary'],
    note: 'summary-only Garmin sleep totals (no per-epoch stage spans)',
  );
}

/// Local clock-hour midpoint `[0, 24)` of a Garmin sleep session, or null when
/// timestamps are missing.
double? garminMidSleepLocalHour(GarminSleepInput? sleep) {
  if (sleep == null ||
      sleep.startMs == null ||
      sleep.endMs == null ||
      sleep.endMs! <= sleep.startMs!) {
    return null;
  }
  final midMs = ((sleep.startMs! + sleep.endMs!) / 2.0).round() +
      sleep.utcOffsetMinutes * 60000;
  final dt = DateTime.fromMillisecondsSinceEpoch(midMs, isUtc: true);
  return dt.hour + dt.minute / 60.0 + dt.second / 3600.0;
}

/// Whether [day] is treated as an unconstrained/free night.
///
/// Explicit [GarminSleepInput.isFreeNight] always wins. Otherwise, when
/// [inferWeekendsAsFree] is true, Saturday and Sunday wake dates (Friday/
/// Saturday nights) are treated as free nights — matching MCTQ convention.
bool? resolveFreeNight(
  GarminDayInput day, {
  bool inferWeekendsAsFree = true,
}) {
  if (day.sleep?.isFreeNight != null) return day.sleep!.isFreeNight;
  if (!inferWeekendsAsFree) return null;
  final dt = DateTime.tryParse(day.date);
  if (dt == null) return null;
  return dt.weekday == DateTime.saturday || dt.weekday == DateTime.sunday;
}

/// Multi-day circadian & regularity bundle over Garmin sleep history.
class GarminSleepLongTerm {
  final Metric<SriResult> sri;
  final Metric<SleepDebt> sleepDebt;
  final Metric<SocialJetlag> socialJetlag;
  final Metric<Chronotype> chronotype;

  const GarminSleepLongTerm({
    required this.sri,
    required this.sleepDebt,
    required this.socialJetlag,
    required this.chronotype,
  });

  Map<String, dynamic> toJson() => {
        'sri': sri.toJson((v) => v.toJson()),
        'sleep_debt': sleepDebt.toJson((v) => v.toJson()),
        'social_jetlag': socialJetlag.toJson((v) => v.toJson()),
        'chronotype': chronotype.toJson((v) => v.toJson()),
      };
}

/// Compute Phillips 2017 SRI, unconstrained sleep debt, circular social jetlag,
/// and MCTQ chronotype over chronologically ordered [days].
GarminSleepLongTerm evaluateGarminSleepLongTerm(
  List<GarminDayInput> days, {
  bool inferWeekendsAsFree = true,
}) {
  if (days.isEmpty) {
    return const GarminSleepLongTerm(
      sri: Metric<SriResult>.absent(
        tier: Tier.high,
        inputs_used: ['garmin_sleep'],
        note: 'no days supplied',
      ),
      sleepDebt: Metric<SleepDebt>.absent(
        tier: Tier.high,
        inputs_used: ['garmin_sleep'],
        note: 'no days supplied',
      ),
      socialJetlag: Metric<SocialJetlag>.absent(
        tier: Tier.high,
        inputs_used: ['garmin_sleep'],
        note: 'no days supplied',
      ),
      chronotype: Metric<Chronotype>.absent(
        tier: Tier.high,
        inputs_used: ['garmin_sleep'],
        note: 'no days supplied',
      ),
    );
  }

  // 1. Collect durations & circular midpoints split by free vs. work nights.
  final allSleepH = <double>[];
  final freeSleepH = <double>[];
  final freeMidH = <double>[];
  final workMidH = <double>[];
  final freeMidPairedH = <double>[];
  final freeDurPairedH = <double>[];

  for (final d in days) {
    final s = d.sleep;
    final durSec = s?.effectiveSleepSec;
    final durH = durSec != null && durSec > 0 ? durSec / 3600.0 : null;
    if (durH != null) allSleepH.add(durH);

    final isFree = resolveFreeNight(d, inferWeekendsAsFree: inferWeekendsAsFree);
    if (isFree == true && durH != null) freeSleepH.add(durH);

    final midH = garminMidSleepLocalHour(s);
    if (midH != null && isFree != null) {
      if (isFree) {
        freeMidH.add(midH);
        if (durH != null) {
          freeMidPairedH.add(midH);
          freeDurPairedH.add(durH);
        }
      } else {
        workMidH.add(midH);
      }
    }
  }

  // 2. Phillips 2017 SRI on 1-minute clock-aligned calendar days (1440 epochs/d).
  final sriMetric = _computeGarminSri(days);

  // 3. Sleep debt (recent habitual vs. unconstrained p75).
  final recentWindow = allSleepH.length > 14
      ? allSleepH.sublist(allSleepH.length - 14)
      : allSleepH;
  final debtMetric = sleepDebt(recentWindow, freeSleepH);

  // 4. Circular social jetlag & MCTQ chronotype.
  final sjlMetric = socialJetlag(freeMidH, workMidH);
  final avgWeekH = allSleepH.isEmpty
      ? 0.0
      : allSleepH.fold<double>(0.0, (a, b) => a + b) / allSleepH.length;
  final chronoMetric = chronotype(
    freeMidPairedH,
    freeDurPairedH,
    avgWeekSleepDurH: avgWeekH,
    totalDaysObserved: allSleepH.length,
  );

  return GarminSleepLongTerm(
    sri: sriMetric,
    sleepDebt: debtMetric,
    socialJetlag: sjlMetric,
    chronotype: chronoMetric,
  );
}

Metric<SriResult> _computeGarminSri(List<GarminDayInput> days) {
  // Find contiguous calendar span covering all days that have bounded sleep.
  // Deduplicate by calendar date (keep longest sleep session if repeated).
  final byDate = <DateTime, GarminDayInput>{};
  for (final d in days) {
    final dt = DateTime.tryParse(d.date);
    if (dt != null) {
      final key = DateTime.utc(dt.year, dt.month, dt.day);
      final prev = byDate[key];
      if (prev == null ||
          (d.sleep?.effectiveSleepSec ?? 0) >=
              (prev.sleep?.effectiveSleepSec ?? 0)) {
        byDate[key] = d;
      }
    }
  }
  final parsedDates = [
    for (final e in byDate.entries) (date: e.key, day: e.value),
  ];
  if (parsedDates.length < 2) {
    return const Metric<SriResult>.absent(
      tier: Tier.high,
      inputs_used: ['garmin_sleep_epochs'],
      note: 'need at least 2 dated days for Phillips SRI',
    );
  }
  parsedDates.sort((a, b) => a.date.compareTo(b.date));
  final firstDate = parsedDates.first.date;
  final lastDate = parsedDates.last.date;
  final totalCalendarDays = lastDate.difference(firstDate).inDays + 1;
  // Guard against absurd sparse ranges (e.g. two dates 20 years apart).
  if (totalCalendarDays < 2 || totalCalendarDays > 4000) {
    return const Metric<SriResult>.absent(
      tier: Tier.high,
      inputs_used: ['garmin_sleep_epochs'],
      note: 'calendar span out of supported range for epoch-aligned SRI',
    );
  }

  const epochsPerDay = 1440;
  final totalEpochs = totalCalendarDays * epochsPerDay;
  final sleepWake = List<bool>.filled(totalEpochs, false);
  final valid = List<bool>.filled(totalEpochs, false);

  final originMs = firstDate.millisecondsSinceEpoch;
  bool usable(GarminSleepInput? s) =>
      s != null &&
      s.startMs != null &&
      s.endMs != null &&
      s.endMs! > s.startMs! &&
      (s.endMs! - s.startMs!) <= 86400000;
  // Calendar days whose night is recorded, and the earliest local bedtime
  // seen, in minutes relative to 00:00 of the record's date (negative = the
  // previous evening). A record dated D holds the night that ends on D, so
  // the evening of D belongs to the night recorded under D+1.
  final recordedDays = <int>{};
  int? earliestBedtimeMin;
  for (final entry in parsedDates) {
    final s = entry.day.sleep;
    if (s == null || !usable(s)) continue;
    final dayIdx = entry.date.difference(firstDate).inDays;
    recordedDays.add(dayIdx);
    final offsetMs = s.utcOffsetMinutes.clamp(-720, 840) * 60000;
    final bedMin = ((s.startMs! + offsetMs - originMs) / 60000.0).floor() -
        dayIdx * epochsPerDay;
    if (earliestBedtimeMin == null || bedMin < earliestBedtimeMin) {
      earliestBedtimeMin = bedMin;
    }
  }
  // When the next night is missing (last day, or a day before a gap), the
  // evening is not observed: the person may already be asleep. Wake counts
  // only up to the earliest bedtime the data shows.
  final openEveningEnd =
      (epochsPerDay + (earliestBedtimeMin ?? 0)).clamp(0, epochsPerDay);

  for (final entry in parsedDates) {
    final maybeSleep = entry.day.sleep;
    if (!usable(maybeSleep)) continue;
    final s = maybeSleep!;
    final dayIdx = entry.date.difference(firstDate).inDays;
    final dayStartEpoch = dayIdx * epochsPerDay;
    // Mark this observed calendar day valid (so wake outside sleep counts as
    // observed wake, while days with no sleep record stay invalid/excluded).
    final validEnd =
        recordedDays.contains(dayIdx + 1) ? epochsPerDay : openEveningEnd;
    for (var e = 0; e < validEnd; e++) {
      valid[dayStartEpoch + e] = true;
    }

    final offsetMs = s.utcOffsetMinutes.clamp(-720, 840) * 60000;
    if (s.stages.isNotEmpty) {
      for (final seg in s.stages) {
        if (seg.stage == 'wake') continue;
        final lo = ((seg.startMs + offsetMs - originMs) / 60000.0).floor();
        final hi = ((seg.endMs + offsetMs - originMs) / 60000.0).ceil();
        for (var idx = lo; idx < hi; idx++) {
          if (idx >= 0 && idx < totalEpochs) {
            sleepWake[idx] = true;
            valid[idx] = true;
          }
        }
      }
    } else {
      final lo = ((s.startMs! + offsetMs - originMs) / 60000.0).floor();
      final hi = ((s.endMs! + offsetMs - originMs) / 60000.0).ceil();
      for (var idx = lo; idx < hi; idx++) {
        if (idx >= 0 && idx < totalEpochs) {
          sleepWake[idx] = true;
          valid[idx] = true;
        }
      }
    }
  }

  return phillipsSri(
    sleepWake,
    epochsPerDay,
    valid: valid,
  );
}
