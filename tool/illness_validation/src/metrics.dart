// Validation metrics: hit rate, lead time, false alarms per person-month,
// chance baseline and leave-one-participant-out parameter selection.
//
// Definitions (calendar days relative to a labelled onset, day 0):
//   * detection window [−7, +3]. An onset is *evaluable* if at least one
//     night in it is scored (baseline ready); a *hit* if any scored night in
//     it is at or above the alert level.
//   * alert run: alerting nights joined into one run when they are separated
//     by at most [maxBridgeNights] nights that are missing or not scored. A
//     scored non-alerting night always ends a run.
//   * lead time (any): onset − first alerting night inside the window.
//   * fresh: only runs that START inside the window count. Removes alerts
//     that were already running when the window opened.
//   * early: a run that starts in [−7, −1], i.e. a genuine warning ≥ 1 day
//     before symptom onset.
//   * illness window [−7, +21]. A run that overlaps any illness window is
//     never a false alarm (so a run starting at −8 is a hit, not also a false
//     alarm). False alarm = a run entirely outside every illness window.
//     Exposure = scored nights outside illness windows.
//   * chance: for each episode, every day a of the same participant whose
//     window [a−7, a+3] lies entirely outside every illness window and holds
//     at least one scored night is an anchor. c_e = share of anchors whose
//     window would count as a hit (same mode). Lift = mean(hit_e − c_e).

import 'dart:math' as math;

import 'model.dart';

const int windowBefore = 7;
const int windowAfter = 3;
const int illnessBefore = 7;
const int illnessAfter = 21;
const int maxBridgeNights = 2;
const double daysPerMonth = 30.44;

enum WindowMode { any, fresh, early }

class EpisodeStat {
  final int onset;
  final bool evaluable;

  /// Whether the participant has any night (scored or not) in the window,
  /// and any night at all before the window. Used to explain why an
  /// episode is not evaluable.
  final bool anyNightInWindow;
  final bool anyNightBefore;
  final int? leadAny;
  final int? leadFresh;
  final bool early;

  /// Per-anchor outcomes on the same participant (shared between the
  /// participant's episodes). Empty = no clean anchor window.
  final List<bool> anchorAny;
  final List<bool> anchorFresh;
  final List<bool> anchorEarly;

  const EpisodeStat({
    required this.onset,
    required this.evaluable,
    required this.anyNightInWindow,
    required this.anyNightBefore,
    required this.leadAny,
    required this.leadFresh,
    required this.early,
    required this.anchorAny,
    required this.anchorFresh,
    required this.anchorEarly,
  });

  bool hit(WindowMode m) => switch (m) {
        WindowMode.any => leadAny != null,
        WindowMode.fresh => leadFresh != null,
        WindowMode.early => early,
      };

  List<bool> anchors(WindowMode m) => switch (m) {
        WindowMode.any => anchorAny,
        WindowMode.fresh => anchorFresh,
        WindowMode.early => anchorEarly,
      };

  double chance(WindowMode m) {
    final a = anchors(m);
    if (a.isEmpty) return double.nan;
    return a.where((x) => x).length / a.length;
  }
}

class ParticipantStat {
  final String id;
  final bool healthy;
  final List<EpisodeStat> episodes;
  final int falseAlarms;
  final int exposureNights;
  final int scoredNights;
  const ParticipantStat({
    required this.id,
    required this.healthy,
    required this.episodes,
    required this.falseAlarms,
    required this.exposureNights,
    required this.scoredNights,
  });
}

/// Alert runs as (start, end) day pairs, bridging up to [maxBridgeNights]
/// missing or unscored nights.
List<(int, int)> alertRuns(List<NightVerdict> verdicts, AlertLevel alertAt) {
  final scored = {for (final v in verdicts) if (v.baselineReady) v.day};
  final runs = <(int, int)>[];
  for (final v in verdicts) {
    if (!v.baselineReady || v.level.index < alertAt.index) continue;
    if (runs.isNotEmpty) {
      final (s, e) = runs.last;
      final gap = v.day - e - 1;
      var bridge = gap <= maxBridgeNights;
      for (var d = e + 1; bridge && d < v.day; d++) {
        if (scored.contains(d)) bridge = false;
      }
      if (bridge) {
        runs[runs.length - 1] = (s, v.day);
        continue;
      }
    }
    runs.add((v.day, v.day));
  }
  return runs;
}

ParticipantStat participantStat(
  Participant p,
  IllnessDetector detector,
  AlertLevel alertAt,
) {
  final verdicts = detector.evaluate(p.nights);
  if (verdicts.length != p.nights.length) {
    throw StateError('${detector.name}: ${verdicts.length} verdicts for '
        '${p.nights.length} nights (${p.id})');
  }
  final scored = {for (final v in verdicts) if (v.baselineReady) v.day};
  final alerting = {
    for (final v in verdicts)
      if (v.baselineReady && v.level.index >= alertAt.index) v.day,
  };
  final runs = alertRuns(verdicts, alertAt);
  final starts = {for (final r in runs) r.$1};

  bool inIllness(int day) => p.onsets
      .any((o) => day - o >= -illnessBefore && day - o <= illnessAfter);
  bool evaluableAt(int a) {
    for (var d = a - windowBefore; d <= a + windowAfter; d++) {
      if (scored.contains(d)) return true;
    }
    return false;
  }

  int? firstIn(Set<int> days, int lo, int hi) {
    for (var d = lo; d <= hi; d++) {
      if (days.contains(d)) return d;
    }
    return null;
  }

  final anchorAny = <bool>[];
  final anchorFresh = <bool>[];
  final anchorEarly = <bool>[];
  if (p.onsets.isNotEmpty && p.nights.isNotEmpty) {
    for (var a = p.nights.first.day; a <= p.nights.last.day; a++) {
      final clear = p.onsets.every((o) =>
          a + windowAfter < o - illnessBefore ||
          a - windowBefore > o + illnessAfter);
      if (!clear || !evaluableAt(a)) continue;
      anchorAny.add(firstIn(alerting, a - windowBefore, a + windowAfter) != null);
      anchorFresh.add(firstIn(starts, a - windowBefore, a + windowAfter) != null);
      anchorEarly.add(firstIn(starts, a - windowBefore, a - 1) != null);
    }
  }

  final episodes = <EpisodeStat>[];
  for (final o in p.onsets) {
    final lo = o - windowBefore, hi = o + windowAfter;
    final anyDay = firstIn(alerting, lo, hi);
    final freshDay = firstIn(starts, lo, hi);
    episodes.add(EpisodeStat(
      onset: o,
      evaluable: evaluableAt(o),
      anyNightInWindow:
          p.nights.any((n) => n.day >= lo && n.day <= hi),
      anyNightBefore: p.nights.isNotEmpty && p.nights.first.day < lo,
      leadAny: anyDay == null ? null : o - anyDay,
      leadFresh: freshDay == null ? null : o - freshDay,
      early: firstIn(starts, lo, o - 1) != null,
      anchorAny: anchorAny,
      anchorFresh: anchorFresh,
      anchorEarly: anchorEarly,
    ));
  }

  var fa = 0;
  for (final (s, e) in runs) {
    final overlaps = p.onsets
        .any((o) => s <= o + illnessAfter && e >= o - illnessBefore);
    if (!overlaps) fa++;
  }
  var exposure = 0;
  for (final d in scored) {
    if (!inIllness(d)) exposure++;
  }
  return ParticipantStat(
    id: p.id,
    healthy: p.healthy,
    episodes: episodes,
    falseAlarms: fa,
    exposureNights: exposure,
    scoredNights: scored.length,
  );
}

/// Stats for every participant that is either healthy or has an onset
/// (labelled-ill participants without a date are skipped).
List<ParticipantStat> participantStats(
  List<Participant> participants,
  IllnessDetector detector, {
  AlertLevel alertAt = AlertLevel.yellow,
}) =>
    [
      for (final p in participants)
        if (p.healthy || p.onsets.isNotEmpty)
          participantStat(p, detector, alertAt),
    ];

/// Wilson score interval (95 %) for k successes out of n.
(double, double) wilson(int k, int n, [double z = 1.96]) {
  if (n == 0) return (double.nan, double.nan);
  final p = k / n;
  final z2 = z * z;
  final denom = 1 + z2 / n;
  final centre = (p + z2 / (2 * n)) / denom;
  final half = z * math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / denom;
  return (centre - half, centre + half);
}

class EvalResult {
  int participants = 0;
  int positives = 0;
  int healthy = 0;
  int scoredParticipants = 0;
  int onsets = 0;
  int evaluableOnsets = 0;

  /// Non-evaluable onsets: no recorded night before the window at all
  /// (recording started later), nights exist but none in the window, or
  /// nights in the window but no ready baseline (< 14 clean nights).
  int notEvalNoHistory = 0;
  int notEvalNoNightInWindow = 0;
  int notEvalBaselineNotReady = 0;
  int hits = 0;
  int freshHits = 0;
  int earlyHits = 0;
  final List<int> leadDays = [];
  final List<int> freshLeadDays = [];

  int healthyFalseAlarms = 0;
  int healthyNights = 0;
  int positiveFalseAlarms = 0;
  int positiveNights = 0;

  double get hitRate => evaluableOnsets == 0 ? double.nan : hits / evaluableOnsets;
  (double, double) get hitRateCi => wilson(hits, evaluableOnsets);
  double get freshHitRate =>
      evaluableOnsets == 0 ? double.nan : freshHits / evaluableOnsets;
  double get earlyRate =>
      evaluableOnsets == 0 ? double.nan : earlyHits / evaluableOnsets;
  (double, double) get earlyRateCi => wilson(earlyHits, evaluableOnsets);

  double get healthyFaPerMonth => healthyNights == 0
      ? double.nan
      : healthyFalseAlarms / (healthyNights / daysPerMonth);

  double get positiveFaPerMonth => positiveNights == 0
      ? double.nan
      : positiveFalseAlarms / (positiveNights / daysPerMonth);

  double get pooledFaPerMonth {
    final n = healthyNights + positiveNights;
    return n == 0
        ? double.nan
        : (healthyFalseAlarms + positiveFalseAlarms) / (n / daysPerMonth);
  }

  double get medianLead => _medianInt(leadDays);
  double get medianFreshLead => _medianInt(freshLeadDays);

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

double _medianInt(List<int> xs) {
  if (xs.isEmpty) return double.nan;
  final s = [...xs]..sort();
  final n = s.length;
  return n.isOdd ? s[n ~/ 2].toDouble() : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

EvalResult aggregate(Iterable<ParticipantStat> stats) {
  final r = EvalResult();
  for (final s in stats) {
    r.participants++;
    if (s.healthy) r.healthy++;
    if (s.episodes.isNotEmpty) r.positives++;
    if (s.scoredNights > 0) r.scoredParticipants++;
    for (final e in s.episodes) {
      r.onsets++;
      if (!e.evaluable) {
        if (!e.anyNightBefore) {
          r.notEvalNoHistory++;
        } else if (!e.anyNightInWindow) {
          r.notEvalNoNightInWindow++;
        } else {
          r.notEvalBaselineNotReady++;
        }
        continue;
      }
      r.evaluableOnsets++;
      if (e.leadAny != null) {
        r.hits++;
        r.leadDays.add(e.leadAny!);
      }
      if (e.leadFresh != null) {
        r.freshHits++;
        r.freshLeadDays.add(e.leadFresh!);
      }
      if (e.early) r.earlyHits++;
    }
    if (s.healthy) {
      r.healthyFalseAlarms += s.falseAlarms;
      r.healthyNights += s.exposureNights;
    } else {
      r.positiveFalseAlarms += s.falseAlarms;
      r.positiveNights += s.exposureNights;
    }
  }
  return r;
}

/// Runs [detector] on every participant and aggregates the metrics.
EvalResult evaluate(
  List<Participant> participants,
  IllnessDetector detector, {
  AlertLevel alertAt = AlertLevel.yellow,
}) =>
    aggregate(participantStats(participants, detector, alertAt: alertAt));

String fmt(double v, [int digits = 2]) =>
    v.isNaN ? 'n/a' : v.toStringAsFixed(digits);

String pct(double v) => v.isNaN ? 'n/a' : '${(v * 100).toStringAsFixed(0)} %';

String ci((double, double) c) =>
    c.$1.isNaN ? 'n/a' : '[${(math.max(0.0, c.$1) * 100).toStringAsFixed(0)}, '
        '${(c.$2 * 100).toStringAsFixed(0)}]';

// ---------------------------------------------------------------------------
// Chance baseline.

class ChanceResult {
  final WindowMode mode;
  final int episodes;
  final int droppedNoAnchor;
  final int hits;
  final double observed;
  final double chance;
  final double lift;
  final double ciLow;
  final double ciHigh;
  final double pValue;
  final List<int> leadDays;
  const ChanceResult({
    required this.mode,
    required this.episodes,
    required this.droppedNoAnchor,
    required this.hits,
    required this.observed,
    required this.chance,
    required this.lift,
    required this.ciLow,
    required this.ciHigh,
    required this.pValue,
    required this.leadDays,
  });

  bool get fresh => mode == WindowMode.fresh;
  (double, double) get observedCi => wilson(hits, episodes);
  double get medianLead => _medianInt(leadDays);
  double shareLeadAtLeast(int days) => episodes == 0
      ? double.nan
      : leadDays.where((d) => d >= days).length / episodes;
}

/// Lift of the observed hit rate over the participant-matched chance rate.
/// The permutation p-value draws one random anchor per episode
/// [permutations] times; the CI is a percentile bootstrap over episodes.
ChanceResult chanceFromStats(
  Iterable<ParticipantStat> stats, {
  WindowMode mode = WindowMode.any,
  int permutations = 1000,
  int bootstrap = 2000,
  int seed = 42,
}) {
  final rnd = _Lcg(seed);
  final eps = <EpisodeStat>[];
  var dropped = 0;
  for (final s in stats) {
    for (final e in s.episodes) {
      if (!e.evaluable) continue;
      if (e.anchors(mode).isEmpty) {
        dropped++;
      } else {
        eps.add(e);
      }
    }
  }
  final n = eps.length;
  if (n == 0) {
    return ChanceResult(
        mode: mode, episodes: 0, droppedNoAnchor: dropped, hits: 0,
        observed: double.nan, chance: double.nan, lift: double.nan,
        ciLow: double.nan, ciHigh: double.nan, pValue: double.nan,
        leadDays: const []);
  }
  final hits = [for (final e in eps) e.hit(mode) ? 1.0 : 0.0];
  final chances = [for (final e in eps) e.chance(mode)];
  final observed = hits.reduce((a, b) => a + b) / n;
  final chance = chances.reduce((a, b) => a + b) / n;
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
    for (final e in eps) {
      final a = e.anchors(mode);
      if (a[rnd.nextInt(a.length)]) s++;
    }
    if (s / n >= observed) ge++;
  }
  return ChanceResult(
    mode: mode,
    episodes: n,
    droppedNoAnchor: dropped,
    hits: hits.where((h) => h > 0).length,
    observed: observed,
    chance: chance,
    lift: observed - chance,
    ciLow: boots[(0.025 * bootstrap).floor()],
    ciHigh: boots[(0.975 * bootstrap).ceil() - 1],
    pValue: (ge + 1) / (permutations + 1),
    leadDays: [
      for (final e in eps)
        if (mode == WindowMode.fresh && e.leadFresh != null)
          e.leadFresh!
        else if (mode == WindowMode.any && e.leadAny != null)
          e.leadAny!
        else if (mode == WindowMode.early && e.early)
          e.leadFresh!,
    ],
  );
}

ChanceResult chanceBaseline(
  List<Participant> participants,
  IllnessDetector detector, {
  AlertLevel alertAt = AlertLevel.yellow,
  bool fresh = false,
  WindowMode? mode,
  int permutations = 200,
  int bootstrap = 2000,
  int seed = 42,
}) =>
    chanceFromStats(
      participantStats(participants, detector, alertAt: alertAt),
      mode: mode ?? (fresh ? WindowMode.fresh : WindowMode.any),
      permutations: permutations,
      bootstrap: bootstrap,
      seed: seed,
    );

// ---------------------------------------------------------------------------
// Leave-one-participant-out parameter selection.

/// One parameter setting with its per-participant stats (same participant
/// order in every cell).
class GridCell {
  final String label;
  final List<ParticipantStat> stats;
  const GridCell(this.label, this.stats);
}

/// Selection rule used both in-sample and inside every LOPO fold: maximise
/// the hit rate subject to pooled false alarms ≤ [faCap] per person-month;
/// ties → fewer false alarms. If no cell meets the cap, take the fewest
/// false alarms.
int selectCell(List<(int hits, int evaluable, int fa, int exposure)> totals,
    double faCap) {
  var best = -1;
  double bestHit = -1, bestFa = double.infinity;
  var fallback = 0;
  var fallbackFa = double.infinity;
  for (var i = 0; i < totals.length; i++) {
    final (h, n, fa, exp) = totals[i];
    final hit = n == 0 ? 0.0 : h / n;
    final faRate = exp == 0 ? double.infinity : fa / (exp / daysPerMonth);
    if (faRate < fallbackFa) {
      fallbackFa = faRate;
      fallback = i;
    }
    if (faRate > faCap) continue;
    if (hit > bestHit || (hit == bestHit && faRate < bestFa)) {
      best = i;
      bestHit = hit;
      bestFa = faRate;
    }
  }
  return best >= 0 ? best : fallback;
}

(int, int, int, int) _totals(ParticipantStat s) {
  var h = 0, n = 0;
  for (final e in s.episodes) {
    if (!e.evaluable) continue;
    n++;
    if (e.leadAny != null) h++;
  }
  return (h, n, s.falseAlarms, s.exposureNights);
}

class LopoResult {
  /// Held-out stats: participant i evaluated with the cell chosen without i.
  final List<ParticipantStat> heldOut;
  final Map<String, int> chosenCount;
  final String inSampleChoice;
  const LopoResult(this.heldOut, this.chosenCount, this.inSampleChoice);
}

LopoResult leaveOneParticipantOut(List<GridCell> grid, {double faCap = 1.0}) {
  final m = grid.first.stats.length;
  final per = [
    for (final c in grid) [for (final s in c.stats) _totals(s)],
  ];
  (int, int, int, int) sum(List<(int, int, int, int)> xs, [int skip = -1]) {
    var a = 0, b = 0, c = 0, d = 0;
    for (var i = 0; i < xs.length; i++) {
      if (i == skip) continue;
      a += xs[i].$1;
      b += xs[i].$2;
      c += xs[i].$3;
      d += xs[i].$4;
    }
    return (a, b, c, d);
  }

  final inSample = selectCell([for (final t in per) sum(t)], faCap);
  final heldOut = <ParticipantStat>[];
  final chosen = <String, int>{};
  for (var i = 0; i < m; i++) {
    final pick = selectCell([for (final t in per) sum(t, i)], faCap);
    heldOut.add(grid[pick].stats[i]);
    chosen[grid[pick].label] = (chosen[grid[pick].label] ?? 0) + 1;
  }
  return LopoResult(heldOut, chosen, grid[inSample].label);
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
