// Validation metrics: hit rate, lead time, false alarms per person-month.
//
// Definitions (all in calendar days relative to a labelled onset day 0):
//   * detection window: [−7, +3]. An onset is *evaluable* if at least one
//     night in that window has a ready baseline; it is a *hit* if any such
//     night is at or above the alert level.
//   * lead time: onset − first alerting night inside the window (positive =
//     before symptom onset, range −3..+7).
//   * illness window, excluded from false-alarm counting: [−7, +21].
//   * false alarm: the start of an alert run (an alerting night whose previous
//     calendar night was not alerting) on an evaluable night outside every
//     illness window. Exposure = evaluable nights outside illness windows.

import 'model.dart';

const int windowBefore = 7;
const int windowAfter = 3;
const int illnessBefore = 7;
const int illnessAfter = 21;
const double daysPerMonth = 30.44;

class EvalResult {
  int participants = 0;
  int positives = 0;
  int healthy = 0;
  int onsets = 0;
  int evaluableOnsets = 0;
  int hits = 0;
  final List<int> leadDays = [];

  int healthyFalseAlarms = 0;
  int healthyNights = 0;
  int positiveFalseAlarms = 0;
  int positiveNights = 0;

  double get hitRate => evaluableOnsets == 0 ? double.nan : hits / evaluableOnsets;

  double get healthyFaPerMonth => healthyNights == 0
      ? double.nan
      : healthyFalseAlarms / (healthyNights / daysPerMonth);

  double get positiveFaPerMonth => positiveNights == 0
      ? double.nan
      : positiveFalseAlarms / (positiveNights / daysPerMonth);

  /// False alarms per person-month over all evaluable nights outside illness
  /// windows (healthy and positive participants pooled).
  double get pooledFaPerMonth {
    final n = healthyNights + positiveNights;
    return n == 0
        ? double.nan
        : (healthyFalseAlarms + positiveFalseAlarms) / (n / daysPerMonth);
  }

  double get medianLead {
    if (leadDays.isEmpty) return double.nan;
    final s = [...leadDays]..sort();
    final n = s.length;
    return n.isOdd ? s[n ~/ 2].toDouble() : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
  }

  /// Share of evaluable onsets alerted at least [days] before onset.
  double shareLeadAtLeast(int days) => evaluableOnsets == 0
      ? double.nan
      : leadDays.where((d) => d >= days).length / evaluableOnsets;

  /// Histogram lead day → count, from +7 down to −3.
  Map<int, int> get leadHistogram {
    final h = {for (var d = windowBefore; d >= -windowAfter; d--) d: 0};
    for (final d in leadDays) {
      h[d] = (h[d] ?? 0) + 1;
    }
    return h;
  }
}

/// Runs [detector] on every participant and aggregates the metrics.
EvalResult evaluate(
  List<Participant> participants,
  IllnessDetector detector, {
  AlertLevel alertAt = AlertLevel.yellow,
}) {
  final r = EvalResult();
  for (final p in participants) {
    if (!p.healthy && p.onsets.isEmpty) continue; // ill but undated: skip
    r.participants++;
    if (p.healthy) r.healthy++;
    if (p.onsets.isNotEmpty) r.positives++;
    final verdicts = detector.evaluate(p.nights);
    if (verdicts.length != p.nights.length) {
      throw StateError('${detector.name}: ${verdicts.length} verdicts for '
          '${p.nights.length} nights (${p.id})');
    }
    final alertByDay = <int, bool>{};
    for (final v in verdicts) {
      alertByDay[v.day] = v.baselineReady && v.level.index >= alertAt.index;
    }

    for (final onset in p.onsets) {
      r.onsets++;
      var evaluable = false;
      int? firstAlert;
      for (final v in verdicts) {
        final rel = v.day - onset;
        if (rel < -windowBefore || rel > windowAfter || !v.baselineReady) {
          continue;
        }
        evaluable = true;
        if (alertByDay[v.day]! && firstAlert == null) firstAlert = v.day;
      }
      if (!evaluable) continue;
      r.evaluableOnsets++;
      if (firstAlert != null) {
        r.hits++;
        r.leadDays.add(onset - firstAlert);
      }
    }

    bool inIllness(int day) => p.onsets
        .any((o) => day - o >= -illnessBefore && day - o <= illnessAfter);
    var fa = 0;
    var nights = 0;
    for (final v in verdicts) {
      if (!v.baselineReady || inIllness(v.day)) continue;
      nights++;
      if (alertByDay[v.day]! && !(alertByDay[v.day - 1] ?? false)) fa++;
    }
    if (p.healthy) {
      r.healthyFalseAlarms += fa;
      r.healthyNights += nights;
    } else {
      r.positiveFalseAlarms += fa;
      r.positiveNights += nights;
    }
  }
  return r;
}

String fmt(double v, [int digits = 2]) =>
    v.isNaN ? 'n/a' : v.toStringAsFixed(digits);

String pct(double v) => v.isNaN ? 'n/a' : '${(v * 100).toStringAsFixed(0)} %';
