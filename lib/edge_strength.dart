/// Descriptive, on-demand comparisons. These do not score physiological
/// strain, predict injury, or reproduce a proprietary algorithm.
library;

enum WorkUnit { kgReps, bodyweightReps, holdSeconds }

typedef ExerciseWork = ({WorkUnit unit, double amount});
typedef RelativeLoad = ({double reference, double ratio, int count});

double _median(List<double> values) {
  final sorted = values.toList()..sort();
  final i = sorted.length ~/ 2;
  return sorted.length.isOdd ? sorted[i] : sorted[i - 1] / 2 + sorted[i] / 2;
}

/// Caller groups complete logs by exercise and supplies the preceding 30
/// local days. Never mix units or interpret missing weight as bodyweight.
RelativeLoad? relativeLoad(ExerciseWork? current, Iterable<ExerciseWork> past) {
  if (current == null || !current.amount.isFinite || current.amount <= 0) {
    return null;
  }
  final values = [
    for (final work in past)
      if (work.unit == current.unit && work.amount.isFinite && work.amount > 0)
        work.amount,
  ];
  if (values.length < 2) return null;
  final reference = _median(values);
  final ratio = current.amount / reference;
  if (!ratio.isFinite) return null;
  return (reference: reference, ratio: ratio, count: values.length);
}

/// A session with a measured pulse and *complete* external volume per lift.
/// Null coverage means unavailable, distinct from a measured short trace.
typedef StrengthSession = ({
  int start,
  int end,
  int? covered,
  double? bpm,
  Map<String, double>? volumeKg,
});
typedef LabelledStrength = ({
  StrengthSession session,
  int muscular,
  int cardio,
});

enum SplitGap { volume, pulse, comparisons, inconsistent }

class StrengthEstimate {
  const StrengthEstimate._(this.gap, this.matches, [this.muscular, this.error]);
  final SplitGap? gap;
  final int matches;
  final int? muscular;
  int? get cardio => muscular == null ? null : 100 - muscular!;

  /// Leave-one-out mean absolute error in percentage points within the
  /// matching group. Descriptive only, not an independent validation set.
  final double? error;
}

SplitGap? _gap(StrengthSession s) {
  final volumes = s.volumeKg;
  if (volumes == null ||
      volumes.isEmpty ||
      volumes.entries.any(
          (e) => e.key.trim().isEmpty || !e.value.isFinite || e.value <= 0)) {
    return SplitGap.volume;
  }
  final seconds = s.end - s.start;
  final bpm = s.bpm;
  final covered = s.covered;
  if (seconds < 300 ||
      covered == null ||
      covered > seconds ||
      covered * 5 < seconds * 4 ||
      bpm == null ||
      !bpm.isFinite ||
      bpm < 30 ||
      bpm > 240) return SplitGap.pulse;
  return null;
}

bool _similar(StrengthSession a, StrengthSession b) {
  bool close(num x, num y) => x >= .8 * y && y >= .8 * x;
  if ((a.bpm! - b.bpm!).abs() > 10 ||
      !close(a.end - a.start, b.end - b.start)) {
    return false;
  }
  final x = a.volumeKg!, y = b.volumeKg!;
  return x.length == y.length &&
      x.entries.every((e) => y.containsKey(e.key) && close(e.value, y[e.key]!));
}

/// Local matched-sample median. Thresholds are conservative eligibility
/// rules, not validated physiology. The caller restricts to the same sport
/// and local history window. The target's own label is never an input.
StrengthEstimate estimateStrengthSplit(
  StrengthSession target,
  Iterable<LabelledStrength> history,
) {
  final gap = _gap(target);
  if (gap != null) return StrengthEstimate._(gap, 0);
  final matches = history.where((entry) {
    final s = entry.session;
    return s.end <= target.start &&
        entry.muscular >= 0 &&
        entry.cardio >= 0 &&
        entry.muscular <= 100 &&
        entry.cardio <= 100 &&
        entry.muscular + entry.cardio == 100 &&
        _gap(s) == null &&
        _similar(target, s);
  }).toList()
    ..sort((a, b) => a.session.start.compareTo(b.session.start));
  // Overlapping imports could otherwise vote twice or contradict each other.
  final labels = <double>[];
  for (var i = 0; i < matches.length; i++) {
    final s = matches[i].session;
    if (matches.indexed.any((other) =>
        other.$1 != i &&
        other.$2.session.start < s.end &&
        other.$2.session.end > s.start)) continue;
    labels.add(matches[i].muscular.toDouble());
  }
  final n = labels.length;
  if (n < 3) return StrengthEstimate._(SplitGap.comparisons, n);
  var error = 0.0;
  for (var i = 0; i < n; i++) {
    final others = labels.toList()..removeAt(i);
    error += (labels[i] - _median(others).round()).abs();
  }
  error /= n;
  labels.sort();
  if (labels.last - labels.first > 20 || error > 10) {
    return StrengthEstimate._(SplitGap.inconsistent, n, null, error);
  }
  return StrengthEstimate._(null, n, _median(labels).round(), error);
}

/// Epley (1985), Poundage Chart. Estimate only for 2–10 repetitions at
/// a known external load. Added weight alone cannot represent body weight.
/// A measured single is an observation, not an extrapolation.
double? epleyOneRepMax({
  required double? loadKg,
  required int reps,
  required bool bodyweight,
}) {
  if (bodyweight ||
      loadKg == null ||
      !loadKg.isFinite ||
      loadKg <= 0 ||
      reps < 2 ||
      reps > 10) return null;
  final estimate = loadKg * (1 + reps / 30);
  return estimate.isFinite ? estimate : null;
}
