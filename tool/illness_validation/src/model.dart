// Data model and detector interface for the Körper-Check validation harness.
//
// The real engine (`lib/src/garmin/koerper_check.dart`, branch
// `ps/koerper-check-engine`) is not on this branch. The harness therefore
// talks to any detector through the small [IllnessDetector] interface below:
// a per-night feature list in, one [NightVerdict] per night out. Plugging the
// engine in means writing one adapter class (see docs/KOERPER-CHECK-VALIDATION.md).

/// Calendar day without a time zone, as days since 1970-01-01.
///
/// Wearable timestamps in the datasets are naive local times; working on plain
/// day numbers keeps DST and time-zone arithmetic out of the harness.
int dayNumber(int year, int month, int day) {
  // Howard Hinnant's days_from_civil.
  final y = month <= 2 ? year - 1 : year;
  final era = (y >= 0 ? y : y - 399) ~/ 400;
  final yoe = y - era * 400;
  final mp = (month + 9) % 12;
  final doy = (153 * mp + 2) ~/ 5 + day - 1;
  final doe = yoe * 365 + yoe ~/ 4 - yoe ~/ 100 + doy;
  return era * 146097 + doe - 719468;
}

/// Inverse of [dayNumber], formatted as `YYYY-MM-DD`.
String dayToIso(int z) {
  z += 719468;
  final era = (z >= 0 ? z : z - 146096) ~/ 146097;
  final doe = z - era * 146097;
  final yoe = (doe - doe ~/ 1460 + doe ~/ 36524 - doe ~/ 146096) ~/ 365;
  final doy = doe - (365 * yoe + yoe ~/ 4 - yoe ~/ 100);
  final mp = (5 * doy + 2) ~/ 153;
  final d = doy - (153 * mp + 2) ~/ 5 + 1;
  final m = mp < 10 ? mp + 3 : mp - 9;
  final y = yoe + era * 400 + (m <= 2 ? 1 : 0);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${y.toString().padLeft(4, '0')}-${two(m)}-${two(d)}';
}

/// Parses `YYYY-MM-DD` (anything after the date is ignored) into a [dayNumber].
int parseIsoDay(String s) => dayNumber(
      int.parse(s.substring(0, 4)),
      int.parse(s.substring(5, 7)),
      int.parse(s.substring(8, 10)),
    );

/// Per-night physiological features. Every signal is optional: the Stanford
/// data only has heart rate, a Garmin night has all five.
class NightlyFeatures {
  /// Night key: the calendar day the night ends on (wake-up day).
  final int day;

  /// Nightly resting heart rate, bpm.
  final double? restingHr;

  /// Respiratory rate, breaths/min.
  final double? respiratoryRate;

  /// Skin temperature deviation, °C.
  final double? skinTempDelta;

  /// Overnight HRV (e.g. RMSSD), ms.
  final double? hrv;

  /// Overnight SpO₂, %.
  final double? spo2;

  /// The user marked this day as sick. Sick nights never enter a baseline.
  final bool sick;

  const NightlyFeatures({
    required this.day,
    this.restingHr,
    this.respiratoryRate,
    this.skinTempDelta,
    this.hrv,
    this.spo2,
    this.sick = false,
  });

  NightlyFeatures withSick(bool value) => NightlyFeatures(
        day: day,
        restingHr: restingHr,
        respiratoryRate: respiratoryRate,
        skinTempDelta: skinTempDelta,
        hrv: hrv,
        spo2: spo2,
        sick: value,
      );
}

/// Alert levels of the Körper-Check, in increasing severity.
enum AlertLevel { green, yellow, red }

/// One detector output per input night.
class NightVerdict {
  final int day;
  final AlertLevel level;

  /// False while the personal baseline is not yet established (fewer than the
  /// minimum number of baseline nights). Such nights count neither as alerts
  /// nor as observed exposure.
  final bool baselineReady;

  /// Optional diagnostics (z-score, CUSUM statistic) for debugging.
  final double? score;

  const NightVerdict({
    required this.day,
    required this.level,
    required this.baselineReady,
    this.score,
  });
}

/// Anything that maps a participant's night series to verdicts.
///
/// Contract: [evaluate] gets nights sorted by [NightlyFeatures.day] (gaps
/// allowed, no duplicates) and returns exactly one verdict per input night, in
/// the same order. It must be causal: a night's verdict may only depend on
/// that night and earlier nights.
abstract interface class IllnessDetector {
  String get name;
  List<NightVerdict> evaluate(List<NightlyFeatures> nights);
}

/// One study participant: nights plus labelled illness onsets (day numbers).
/// An empty [onsets] list together with [healthy] marks a control.
class Participant {
  final String id;
  final List<NightlyFeatures> nights;
  final List<int> onsets;

  /// True for participants with no illness label at all. Participants that
  /// are labelled ill but have no usable date are neither healthy nor
  /// positive and are skipped by the metrics.
  final bool healthy;

  const Participant({
    required this.id,
    required this.nights,
    required this.onsets,
    required this.healthy,
  });
}
