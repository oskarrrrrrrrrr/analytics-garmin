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

// ---------------------------------------------------------------------------
// Chance baseline and cleaned lead time.
//
// For every evaluable episode we draw [permutations] random 11-day windows
// [a−7, a+3] on the SAME participant, fully outside every illness window
// [onset−7, onset+21], with at least one scored night (same evaluability rule
// as the real window). c_e = share of those windows containing an alert is the
// episode's chance hit probability. Lift = mean(hit_e − c_e); its 95 % CI is a
// percentile bootstrap over episodes. The permutation p-value compares the
// observed hit rate with the distribution of per-permutation chance rates.
//
// "Fresh" mode only counts an alert whose run STARTS inside the window (the
// night before the first alerting night is not alerting). It removes alerts
// that were already running when the window opened, the source of the +7
// pile-up in the plain lead-time histogram.

class ChanceResult {
  final bool fresh;
  final int episodes;
  final int droppedNoAnchor;
  final double observed;
  final double chance;
  final double lift;
  final double ciLow;
  final double ciHigh;
  final double pValue;
  final List<int> leadDays;
  const ChanceResult({
    required this.fresh,
    required this.episodes,
    required this.droppedNoAnchor,
    required this.observed,
    required this.chance,
    required this.lift,
    required this.ciLow,
    required this.ciHigh,
    required this.pValue,
    required this.leadDays,
  });

  double get medianLead {
    if (leadDays.isEmpty) return double.nan;
    final s = [...leadDays]..sort();
    final n = s.length;
    return n.isOdd ? s[n ~/ 2].toDouble() : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
  }

  double shareLeadAtLeast(int days) =>
      episodes == 0 ? double.nan : leadDays.where((d) => d >= days).length / episodes;
}

/// First qualifying alert day in [anchor−7, anchor+3], or null.
int? _windowAlert(int anchor, Set<int> ready, Map<int, bool> alert, bool fresh) {
  for (var d = anchor - windowBefore; d <= anchor + windowAfter; d++) {
    if (!ready.contains(d) || !(alert[d] ?? false)) continue;
    if (fresh && (alert[d - 1] ?? false)) {
      // Part of a run that began earlier. In fresh mode it only counts if
      // that run started inside the window too, which cannot be the case
      // for the FIRST alerting night, so skip the whole run.
      while (alert[d + 1] ?? false) {
        d++;
      }
      continue;
    }
    return d;
  }
  return null;
}

bool _evaluableAt(int anchor, Set<int> ready) {
  for (var d = anchor - windowBefore; d <= anchor + windowAfter; d++) {
    if (ready.contains(d)) return true;
  }
  return false;
}

ChanceResult chanceBaseline(
  List<Participant> participants,
  IllnessDetector detector, {
  AlertLevel alertAt = AlertLevel.yellow,
  bool fresh = false,
  int permutations = 200,
  int bootstrap = 2000,
  int seed = 42,
}) {
  final rnd = _Lcg(seed);
  final hits = <double>[];
  final chances = <double>[];
  final draws = <List<bool>>[]; // per episode, per permutation
  final leads = <int>[];
  var dropped = 0;
  for (final p in participants) {
    if (p.onsets.isEmpty || p.nights.isEmpty) continue;
    final verdicts = detector.evaluate(p.nights);
    final ready = {for (final v in verdicts) if (v.baselineReady) v.day};
    final alert = {
      for (final v in verdicts)
        v.day: v.baselineReady && v.level.index >= alertAt.index,
    };
    bool clear(int a) => p.onsets.every((o) =>
        a + windowAfter < o - illnessBefore || a - windowBefore > o + illnessAfter);
    final anchors = [
      for (var a = p.nights.first.day; a <= p.nights.last.day; a++)
        if (clear(a) && _evaluableAt(a, ready)) a,
    ];
    for (final o in p.onsets) {
      if (!_evaluableAt(o, ready)) continue;
      if (anchors.isEmpty) {
        dropped++;
        continue;
      }
      final first = _windowAlert(o, ready, alert, fresh);
      hits.add(first == null ? 0 : 1);
      if (first != null) leads.add(o - first);
      final row = <bool>[];
      for (var k = 0; k < permutations; k++) {
        final a = anchors[rnd.nextInt(anchors.length)];
        row.add(_windowAlert(a, ready, alert, fresh) != null);
      }
      draws.add(row);
      chances.add(row.where((b) => b).length / permutations);
    }
  }
  final n = hits.length;
  if (n == 0) {
    return ChanceResult(
        fresh: fresh, episodes: 0, droppedNoAnchor: dropped,
        observed: double.nan, chance: double.nan, lift: double.nan,
        ciLow: double.nan, ciHigh: double.nan, pValue: double.nan,
        leadDays: const []);
  }
  double mean(Iterable<double> xs) => xs.fold<double>(0, (a, b) => a + b) / n;
  final observed = mean(hits);
  final chance = mean(chances);
  final diffs = [for (var i = 0; i < n; i++) hits[i] - chances[i]];
  final boots = <double>[];
  for (var b = 0; b < bootstrap; b++) {
    var s = 0.0;
    for (var i = 0; i < n; i++) {
      s += diffs[rnd.nextInt(n)];
    }
    boots.add(s / n);
  }
  boots.sort();
  var ge = 0;
  for (var k = 0; k < permutations; k++) {
    var s = 0;
    for (final row in draws) {
      if (row[k]) s++;
    }
    if (s / n >= observed) ge++;
  }
  return ChanceResult(
    fresh: fresh,
    episodes: n,
    droppedNoAnchor: dropped,
    observed: observed,
    chance: chance,
    lift: observed - chance,
    ciLow: boots[(0.025 * bootstrap).floor()],
    ciHigh: boots[(0.975 * bootstrap).ceil() - 1],
    pValue: (ge + 1) / (permutations + 1),
    leadDays: leads,
  );
}

/// Tiny deterministic PRNG (64-bit LCG, Knuth MMIX constants, top bits used)
/// so results are identical across Dart versions and platforms.
class _Lcg {
  int _s;
  _Lcg(int seed) : _s = seed ^ 0x5DEECE66D;
  int nextInt(int max) {
    _s = (_s * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF;
    return ((_s >>> 33) % max).toInt();
  }
}
