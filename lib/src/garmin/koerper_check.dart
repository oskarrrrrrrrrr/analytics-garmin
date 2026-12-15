// Körper-Check — one combined, explainable early warning for an illness that
// is starting, built from nightly Garmin signals.
//
// WHAT THIS IS. Every night, each available signal (respiratory rate, resting
// HR, skin-temperature deviation, HRV, SpO₂, plus Body Battery charge and sleep
// stress as support) is compared with the user's OWN robust baseline: median
// and MAD over the trailing 28 calendar nights, skipping the 2 most recent
// nights (so an infection that is already building cannot pull its own
// baseline up) and every night the user marked as sick. Only a deviation in
// the illness direction counts (resp/RHR/temp up, HRV/SpO₂ down). The per
// signal z-scores are then fused by a small, fully transparent rule set into a
// single light (green / yellow / red), with structured reasons the UI can turn
// into a sentence like "Ruhepuls +6 seit 2 Nächten".
//
// WHY ROBUST. Median + MAD (scaled by 1.4826 to be consistent with σ under
// normality; Hampel 1974; Leys et al., J Exp Soc Psychol 2013;49:764-766) so a
// single bad night does not move the reference. The slow-rise rule is a
// one-sided Page CUSUM per signal (Page, Biometrika 1954;41:100-115).
// Respiratory rate as the earliest nightly marker follows Miller et al.,
// PNAS 2020 (WHOOP/COVID-19); multi-signal fusion of RHR, temperature and
// HRV follows Mishra et al., Nat Biomed Eng 2020 and Mason et al., Sci Rep
// 2022 (TemPredict).
//
// HONESTY. The thresholds and the fusion rules are an internal rule set,
// ESTIMATE with low confidence. Defaults follow the first validation pass on
// the Stanford wearable data (heart-rate signal only; see
// docs/KOERPER-CHECK-VALIDATION.md): outside at z 2.5, red at z 3.5, a strong
// signal alone yellow from z 4.5, CUSUM k 0.25 / h 5, ≈1.1 yellow false alarms
// per person-month, and red always gated on two independent strong signals.
// Product rule: only red may push a notification; yellow is passive. Every
// threshold lives in [KoerperCheckConfig] for further tuning. The
// output reports a STATE ("several signals are off in the illness
// direction"), never a diagnosis. A night without enough history says
// `learning`; a night without any measured core signal says `noData` — neither
// is ever rendered as green.
//
// Pure, deterministic, no I/O.

import 'dart:math' as math;

import '../onehz/util.dart' show median, round6, stddev;
import 'models.dart' show GarminDayInput;

/// The signals the Körper-Check reads, in display order.
enum KoerperSignal {
  respRate,
  restingHr,
  skinTemp,
  hrv,
  spo2,
  bodyBatteryCharge,
  sleepStress,
}

/// How a signal takes part in the verdict.
enum KoerperRole {
  /// High weight; counts as "outside" and is one of the strong signals used
  /// by the red two-night rule (respiratory rate, resting HR, skin temp).
  strong,

  /// Medium weight; counts as "outside" (HRV).
  medium,

  /// Low weight; counts as "outside" only when another counting signal is
  /// already outside on the same night (SpO₂).
  confirming,

  /// Never changes the light; reported as supporting evidence only
  /// (Body Battery charge, sleep stress).
  support,
}

/// The night's verdict.
enum KoerperLight {
  /// Not enough personal history yet (fewer than
  /// [KoerperCheckConfig.minReadySignals] signals have a baseline).
  learning,

  /// Baselines exist, but tonight no strong signal (respiratory rate,
  /// resting HR, skin temp) could be evaluated — missing or abstained — and
  /// nothing else was alarming. Never shown as green: HRV or SpO₂ alone, or
  /// no data at all, is not "all good". (HRV + SpO₂ outside can still give
  /// yellow; red always needs two strong signals.)
  noData,
  green,
  yellow,
  red,
}

/// Coarse confidence derived from how much weight was actually measured.
enum KoerperConfidence { none, low, medium, high }

/// Per-signal evaluation state for one night.
enum KoerperSignalState {
  /// No value tonight.
  missing,

  /// Value present, but fewer than [KoerperCheckConfig.minBaselineNights]
  /// valid baseline nights.
  learning,

  /// Value present and evaluated against a ready baseline.
  evaluated,

  /// Value and enough baseline nights, but no scale at all: the baseline has
  /// zero spread and the config gives the signal neither a floor
  /// ([KoerperCheckConfig.minScale]) nor a quantum. z is undefined, so the
  /// signal abstains: not evaluable, never outside.
  /// [KoerperSignalReading.note] says why. With the default config a signal
  /// never abstains: a constant or whole-unit baseline is scored with a scale
  /// of at least one reporting step.
  abstained,
}

/// Note on an abstained signal whose baseline has zero spread (MAD and SD 0).
const String koerperDegenerateBaselineNote = 'degenerate_baseline:scale=0';

/// Former note on a signal whose baseline spread sat below its quantum. Such
/// a baseline is now scored with the quantum as its scale, so the engine no
/// longer emits this note; kept so callers that match on it still compile.
const String koerperBelowQuantumNote = 'baseline_dispersion_below_quantum';

/// A cause other than illness that can explain the same signature.
enum KoerperCause {
  trainingLoad,
  alcohol,
  vaccination,
  timeZoneChange,
  lateBedtime,
}

/// Why a reason was raised.
enum KoerperReasonKind {
  /// The signal sits outside its typical range in the illness direction.
  outside,

  /// Respiratory rate or temperature alone far outside (single-signal yellow).
  strongSingle,

  /// Slow, sustained rise detected by the one-sided CUSUM.
  slowRise,

  /// Support signal (Body Battery, sleep stress) outside; informational.
  supporting,
}

/// One night of input. Every measurement is optional.
class KoerperNight {
  /// Wake-day label `YYYY-MM-DD`. Nights with an unparsable date are dropped.
  final String date;

  /// Nightly average respiratory rate (breaths/min).
  final double? respRate;

  /// Resting or sleeping heart rate (bpm).
  final double? restingHr;

  /// Skin-temperature deviation from the watch's own baseline (°C).
  final double? skinTempDev;

  /// Nightly HRV (RMSSD, ms), e.g. Garmin `lastNightAvg`.
  final double? hrvMs;

  /// Nightly average SpO₂ (%).
  final double? spo2;

  /// Body Battery change over the night (points, −100..100). Negative after a
  /// night that drained more than it charged, the most suspicious case.
  final double? bodyBatteryCharge;

  /// Average stress during sleep (0..100).
  final double? sleepStress;

  /// The user marked this day as sick. Such nights never enter a baseline.
  final bool markedSick;

  /// Training load of the PREVIOUS day, in any consistent unit (TRIMP,
  /// Garmin load, ...). Compared with the user's own recent loads.
  final double? priorDayTrainingLoad;

  /// Alcohol the evening before.
  final bool alcohol;

  /// Vaccination within the last days.
  final bool vaccination;

  /// Time-zone change (travel) affecting this night.
  final bool timeZoneChange;

  /// Clearly later bedtime than usual.
  final bool lateBedtime;

  const KoerperNight({
    required this.date,
    this.respRate,
    this.restingHr,
    this.skinTempDev,
    this.hrvMs,
    this.spo2,
    this.bodyBatteryCharge,
    this.sleepStress,
    this.markedSick = false,
    this.priorDayTrainingLoad,
    this.alcohol = false,
    this.vaccination = false,
    this.timeZoneChange = false,
    this.lateBedtime = false,
  });

  /// Map a [GarminDayInput] onto a Körper-Check night.
  ///
  /// The two support signals use sleep-only values: Body Battery charge from
  /// the sleep payload's `bodyBatteryChange`
  /// (`GarminSleepDetails.bodyBatteryChange`) and sleep stress from
  /// `GarminSleepDetails.avgSleepStress`. Garmin's all-day values
  /// (`GarminDailyDetails.bodyBatteryCharged`, `GarminDayInput.stressAvg`) are
  /// deliberately NOT used: they mix in the waking day and would shift the
  /// baseline. Explicit [bodyBatteryCharge] / [sleepStress] arguments win.
  /// Days without sleep details keep both signals null, as before.
  ///
  /// SpO₂ stays [GarminDayInput.spo2Avg]: both parsers already prefer the
  /// sleep average there and the details carry no separate sleep average
  /// (only the lowest value).
  ///
  /// HRV falls back to the median of the 5-min overnight readings when the
  /// nightly average is absent.
  factory KoerperNight.fromGarminDay(
    GarminDayInput d, {
    double? bodyBatteryCharge,
    double? sleepStress,
    bool markedSick = false,
    double? priorDayTrainingLoad,
    bool alcohol = false,
    bool vaccination = false,
    bool timeZoneChange = false,
    bool lateBedtime = false,
  }) {
    var hrv = d.hrvNightlyMs;
    if (hrv == null && d.hrv5MinSeries.isNotEmpty) {
      hrv = median([
        for (final s in d.hrv5MinSeries)
          if (s.value.isFinite && s.value >= 1 && s.value <= 350) s.value,
      ]);
    }
    return KoerperNight(
      date: d.date,
      respRate: d.respRate,
      restingHr: d.restingHr,
      skinTempDev: d.skinTempDeltaC,
      hrvMs: hrv,
      spo2: d.spo2Avg,
      bodyBatteryCharge:
          bodyBatteryCharge ?? d.sleepDetails?.bodyBatteryChange,
      sleepStress: sleepStress ?? d.sleepDetails?.avgSleepStress,
      markedSick: markedSick,
      priorDayTrainingLoad: priorDayTrainingLoad,
      alcohol: alcohol,
      vaccination: vaccination,
      timeZoneChange: timeZoneChange,
      lateBedtime: lateBedtime,
    );
  }

  /// Raw value of [s], or null.
  double? valueOf(KoerperSignal s) => switch (s) {
        KoerperSignal.respRate => respRate,
        KoerperSignal.restingHr => restingHr,
        KoerperSignal.skinTemp => skinTempDev,
        KoerperSignal.hrv => hrvMs,
        KoerperSignal.spo2 => spo2,
        KoerperSignal.bodyBatteryCharge => bodyBatteryCharge,
        KoerperSignal.sleepStress => sleepStress,
      };
}

/// Every tunable threshold of the Körper-Check. Defaults are engineering
/// choices (ESTIMATE) meant to be tuned by a validation step.
class KoerperCheckConfig {
  /// Calendar nights in the baseline window.
  final int baselineNights;

  /// Most recent nights before tonight that are kept OUT of the baseline.
  final int skipRecentNights;

  /// Minimum valid baseline nights per signal; below this the signal learns.
  final int minBaselineNights;

  /// Minimum number of counting signals (strong, medium, confirming) with a
  /// ready baseline before a night gets a light; below this it is `learning`.
  final int minReadySignals;

  /// MAD → σ consistency factor.
  final double madToSigma;

  /// Smallest scale (σ-equivalent, in the signal's unit) per signal, so a
  /// very flat baseline cannot turn a trivial change into a huge z.
  final Map<KoerperSignal, double> minScale;

  /// Smallest scale for HRV as a fraction of its baseline median.
  ///
  /// [minScale], this fraction and [quantum] only ever RAISE the measured
  /// spread. A zero MAD falls back to the SD; a zero SD leaves the floor and
  /// the quantum as the scale.
  final double hrvMinScaleFraction;

  /// Reporting resolution per signal. For a baseline mostly on this grid
  /// (whole-unit respiration or resting HR) or a constant one, the scale is
  /// at least one step: the instrument cannot resolve less, so a one-step
  /// change is z ≤ 1. Continuous baselines are unaffected.
  final Map<KoerperSignal, double> quantum;

  /// z (illness direction) at which a signal counts as outside its range.
  final double outsideZ;

  /// z at which respiratory rate or temperature alone gives yellow.
  final double strongSingleZ;

  /// Signals that may trigger yellow on their own above [strongSingleZ].
  final Set<KoerperSignal> singleSignalYellow;

  /// z at which ANY strong signal alone gives yellow, so that e.g. a resting
  /// HR 17 bpm above normal is never green. In practice this is the resting
  /// HR rule: respiratory rate and temperature already warn at
  /// [strongSingleZ].
  ///
  /// 4.5, not [redZ]: on the Stanford heart-rate data every illness the
  /// single-night rule caught between z 3.5 and 4.5 was also caught by the
  /// slow-rise rule (26 of 41 onsets either way), while yellow false alarms
  /// fell from 1.26 to 1.08 per person-month (paired bootstrap over
  /// participants: −0.24 to −0.13). At 5.0 two onsets were lost. A
  /// leave-one-participant-out choice over 3.0–7.0 picked 4.5 in at least
  /// 116 of 117 folds. On a constant whole-number baseline z 4.5 means that
  /// resting HR alone warns from +5 bpm, not from +4.
  /// See docs/KOERPER-CHECK-VALIDATION.md, second pass.
  final double loneStrongZ;

  /// Counting signals outside → yellow.
  final int yellowOutsideCount;

  /// HARD GATE for red: at least this many independent strong signals
  /// (respiratory rate, resting HR, skin temp) must be outside the same night.
  /// Resting HR alone — however far out — therefore never reaches red, and
  /// neither does HR plus the HR-derived HRV. Validation on the Stanford
  /// data showed no single signal gets below 0.5 false alarms per
  /// person-month.
  final int redStrongCount;

  /// With the gate met, red also needs ONE of: this many counting signals
  /// outside, ...
  final int redOutsideCount;

  /// ... the gate met on this many consecutive calendar nights, ...
  final int redConsecutiveNights;

  /// ... or [redStrongCount] strong signals at or above this z tonight.
  /// (A single strong signal alone is handled by [loneStrongZ].)
  final double redZ;

  /// One-sided CUSUM slack (z units).
  final double cusumK;

  /// CUSUM decision threshold (z units).
  final double cusumH;

  /// Consecutive scored nights with z > [cusumK] required for a slow rise.
  final int cusumMinNights;

  /// Largest z one night may add to the CUSUM, so a single spike cannot
  /// stand in for a slow rise.
  final double cusumZCap;

  /// Signals watched by the CUSUM. Default: resting HR only — the validated
  /// configuration. Running k 0.25 / h 5 on all four core signals measured
  /// ≈3.2 yellow nights per person-month on simulated healthy noise (vs ≈1.1
  /// for HR alone); add signals here only after validating them.
  final Set<KoerperSignal> cusumSignals;

  /// Unscored calendar nights allowed between two scored nights before the
  /// CUSUM and run counters reset.
  final int maxGapNights;

  /// Weight per signal, used for confidence and the combined score.
  final Map<KoerperSignal, double> weights;

  /// Previous-day load ≥ this × the user's median load over the TRAINING
  /// days (load > 0) of the baseline window counts as a training confounder.
  final double trainingLoadRatio;

  /// Minimum load history (nights with a known load, rest days included)
  /// before the ratio rule can fire.
  final int trainingLoadMinHistory;

  /// Minimum training days (load > 0) in the window before the ratio rule
  /// can fire; with fewer there is no typical session to compare with.
  final int trainingLoadMinSessions;

  /// Optional absolute load threshold in the caller's unit; fires on its own.
  final double? trainingLoadAbsolute;

  /// Nights in the per-signal trend of [KoerperCheckHistory].
  final int trendNights;

  const KoerperCheckConfig({
    this.baselineNights = 28,
    this.skipRecentNights = 2,
    this.minBaselineNights = 14,
    this.minReadySignals = 2,
    this.madToSigma = 1.4826,
    this.minScale = const {
      KoerperSignal.respRate: 0.3,
      KoerperSignal.restingHr: 1.0,
      KoerperSignal.skinTemp: 0.1,
      KoerperSignal.hrv: 2.0,
      KoerperSignal.spo2: 0.5,
      KoerperSignal.bodyBatteryCharge: 3.0,
      KoerperSignal.sleepStress: 2.0,
    },
    this.hrvMinScaleFraction = 0.05,
    this.quantum = const {
      KoerperSignal.respRate: 1.0,
      KoerperSignal.restingHr: 1.0,
      KoerperSignal.skinTemp: 0.1,
      KoerperSignal.hrv: 1.0,
      KoerperSignal.spo2: 1.0,
      KoerperSignal.bodyBatteryCharge: 1.0,
      KoerperSignal.sleepStress: 1.0,
    },
    this.outsideZ = 2.5,
    this.strongSingleZ = 3.0,
    this.singleSignalYellow = const {
      KoerperSignal.respRate,
      KoerperSignal.skinTemp,
    },
    this.loneStrongZ = 4.5,
    this.yellowOutsideCount = 2,
    this.redStrongCount = 2,
    this.redOutsideCount = 3,
    this.redConsecutiveNights = 2,
    this.redZ = 3.5,
    this.cusumK = 0.25,
    this.cusumH = 5.0,
    this.cusumMinNights = 3,
    this.cusumZCap = 3.0,
    this.cusumSignals = const {KoerperSignal.restingHr},
    this.maxGapNights = 2,
    this.weights = const {
      KoerperSignal.respRate: 1.0,
      KoerperSignal.restingHr: 1.0,
      KoerperSignal.skinTemp: 1.0,
      KoerperSignal.hrv: 0.6,
      KoerperSignal.spo2: 0.3,
      KoerperSignal.bodyBatteryCharge: 0.15,
      KoerperSignal.sleepStress: 0.15,
    },
    this.trainingLoadRatio = 1.5,
    this.trainingLoadMinHistory = 7,
    this.trainingLoadMinSessions = 3,
    this.trainingLoadAbsolute,
    this.trendNights = 14,
  });
}

/// Illness direction: +1 = up is suspicious, −1 = down is suspicious.
int koerperDirection(KoerperSignal s) => switch (s) {
      KoerperSignal.respRate ||
      KoerperSignal.restingHr ||
      KoerperSignal.skinTemp ||
      KoerperSignal.sleepStress =>
        1,
      KoerperSignal.hrv ||
      KoerperSignal.spo2 ||
      KoerperSignal.bodyBatteryCharge =>
        -1,
    };

/// Role of a signal in the verdict.
KoerperRole koerperRole(KoerperSignal s) => switch (s) {
      KoerperSignal.respRate ||
      KoerperSignal.restingHr ||
      KoerperSignal.skinTemp =>
        KoerperRole.strong,
      KoerperSignal.hrv => KoerperRole.medium,
      KoerperSignal.spo2 => KoerperRole.confirming,
      KoerperSignal.bodyBatteryCharge ||
      KoerperSignal.sleepStress =>
        KoerperRole.support,
    };

bool _counts(KoerperSignal s) => koerperRole(s) != KoerperRole.support;

/// Physiological plausibility bounds; values outside are treated as missing.
(double, double) _bounds(KoerperSignal s) => switch (s) {
      KoerperSignal.respRate => (4.0, 60.0),
      KoerperSignal.restingHr => (25.0, 160.0),
      KoerperSignal.skinTemp => (-5.0, 5.0),
      KoerperSignal.hrv => (1.0, 350.0),
      KoerperSignal.spo2 => (50.0, 100.0),
      // Overnight change: a night can drain more than it charges.
      KoerperSignal.bodyBatteryCharge => (-100.0, 100.0),
      KoerperSignal.sleepStress => (0.0, 100.0),
    };

/// At least half of [values] sit on the [quantum] grid: whole-unit data, as
/// in `dispersionBelowQuantum`. Continuous nightly averages are not.
bool _mostlyOnGrid(List<double> values, double quantum) {
  if (quantum <= 0 || values.isEmpty) return false;
  var onGrid = 0;
  for (final v in values) {
    final r = v / quantum;
    if ((r - r.roundToDouble()).abs() <= 1e-9) onGrid++;
  }
  return onGrid * 2 >= values.length;
}

/// Median of whole-unit data as grouped data: within the step that holds
/// the middle observation, interpolate by the share of that step's count
/// needed to reach half of [values]. Equals the plain median for continuous
/// data spread evenly over a step and stays inside the median's step.
double _gridMedian(List<double> values, double quantum) {
  final counts = <int, int>{};
  for (final v in values) {
    final k = (v / quantum).round();
    counts[k] = (counts[k] ?? 0) + 1;
  }
  final keys = counts.keys.toList()..sort();
  final half = values.length / 2;
  var below = 0;
  for (final k in keys) {
    final c = counts[k]!;
    if (below + c >= half) return (k - 0.5 + (half - below) / c) * quantum;
    below += c;
  }
  return keys.last * quantum; // unreachable for a non-empty list
}

double? _clean(KoerperSignal s, double? v) {
  if (v == null || !v.isFinite) return null;
  final (lo, hi) = _bounds(s);
  return (v < lo || v > hi) ? null : v;
}

/// One signal on one night.
class KoerperSignalReading {
  final KoerperSignal signal;
  final KoerperSignalState state;

  /// Tonight's value (null when missing).
  final double? value;

  /// Baseline median (null while learning with no history at all).
  final double? baselineMedian;

  /// Robust scale (σ-equivalent) used for z.
  final double? scale;

  /// Typical range: median ± outsideZ·scale (two-sided, for display).
  final double? rangeLow;
  final double? rangeHigh;

  /// z in the ILLNESS direction (positive = worse), null unless evaluated.
  final double? z;

  /// Outside the typical range in the illness direction.
  final bool outside;

  /// Valid baseline nights found.
  final int baselineNights;

  /// One-sided CUSUM accumulator after tonight (CUSUM signals only).
  final double? cusum;

  /// Machine-readable reason for an abstained signal.
  final String? note;

  const KoerperSignalReading({
    required this.signal,
    required this.state,
    this.value,
    this.baselineMedian,
    this.scale,
    this.rangeLow,
    this.rangeHigh,
    this.z,
    this.outside = false,
    this.baselineNights = 0,
    this.cusum,
    this.note,
  });

  KoerperRole get role => koerperRole(signal);

  /// value − median, in the signal's unit.
  double? get delta => (value != null && baselineMedian != null)
      ? value! - baselineMedian!
      : null;

  /// (value − median) / median × 100, null when the median is ~0
  /// (skin-temperature deviation is centred on 0, use [delta] there).
  double? get deltaPct => (delta != null && baselineMedian!.abs() > 1e-9)
      ? delta! / baselineMedian!.abs() * 100.0
      : null;

  Map<String, dynamic> toJson() => {
        'signal': signal.name,
        'state': state.name,
        if (value != null) 'value': round6(value!),
        if (baselineMedian != null) 'median': round6(baselineMedian!),
        if (rangeLow != null) 'range_low': round6(rangeLow!),
        if (rangeHigh != null) 'range_high': round6(rangeHigh!),
        if (z != null) 'z': round6(z!),
        'outside': outside,
        'baseline_nights': baselineNights,
        if (cusum != null) 'cusum': round6(cusum!),
        if (note != null) 'note': note,
      };
}

/// One structured reason. The UI renders it, e.g. "Ruhepuls +6 seit 2 Nächten".
class KoerperReason {
  final KoerperSignal signal;
  final KoerperReasonKind kind;

  /// value − baseline median in the signal's unit (bpm, br/min, °C, ms, %).
  final double delta;

  /// Relative deviation in %, null for signals centred on 0 (skin temp).
  final double? deltaPct;

  /// Consecutive nights (including tonight) this signal has been outside, or
  /// the length of the rising run for [KoerperReasonKind.slowRise].
  final int nights;

  /// z in the illness direction.
  final double z;

  const KoerperReason({
    required this.signal,
    required this.kind,
    required this.delta,
    required this.deltaPct,
    required this.nights,
    required this.z,
  });

  Map<String, dynamic> toJson() => {
        'signal': signal.name,
        'kind': kind.name,
        'delta': round6(delta),
        if (deltaPct != null) 'delta_pct': round6(deltaPct!),
        'nights': nights,
        'z': round6(z),
      };
}

/// The Körper-Check verdict for one night.
class KoerperCheckDay {
  final String date;

  /// Final light after confounder damping. Equal to [rawLight] unless
  /// [damped] is true, in which case it is exactly one level lower
  /// (red → yellow, yellow → green). The UI should render a damped light
  /// differently (e.g. "gelb, vermutlich Alkohol") and may show [rawLight].
  /// Push notifications key off [light] being red.
  final KoerperLight light;

  /// Light from the signals alone, before damping. Always in `toJson` as
  /// `raw_light`, next to `light` and `damped`.
  final KoerperLight rawLight;

  /// One entry per [KoerperSignal], in enum order.
  final List<KoerperSignalReading> signals;

  /// Why the light is what it is, strongest first.
  final List<KoerperReason> reasons;

  /// Confounders present tonight (empty if none).
  final List<KoerperCause> confounders;

  /// The most likely non-illness explanation, set when a confounder is present
  /// and the raw light is yellow or red.
  final KoerperCause? likelyCause;

  /// True when [light] is one level below [rawLight] because of a confounder
  /// ([likelyCause]). A red that lasted 2 raw-red nights is never damped.
  /// Damped or not, a confounded night never feeds the CUSUM and never
  /// completes a two-night red streak.
  final bool damped;

  /// Counting signals that were evaluated tonight / that exist.
  final int signalsAvailable;
  final int signalsTotal;

  /// Evaluated weight ÷ total counting weight, 0..1.
  final double coverage;
  final KoerperConfidence confidence;

  /// Σ weight · z over counting signals outside tonight (explainability only).
  final double score;

  const KoerperCheckDay({
    required this.date,
    required this.light,
    required this.rawLight,
    required this.signals,
    required this.reasons,
    required this.confounders,
    required this.likelyCause,
    required this.damped,
    required this.signalsAvailable,
    required this.signalsTotal,
    required this.coverage,
    required this.confidence,
    required this.score,
  });

  KoerperSignalReading reading(KoerperSignal s) => signals[s.index];

  Map<String, dynamic> toJson() => {
        'date': date,
        'light': light.name,
        'raw_light': rawLight.name,
        'signals': [for (final s in signals) s.toJson()],
        'reasons': [for (final r in reasons) r.toJson()],
        if (confounders.isNotEmpty)
          'confounders': [for (final c in confounders) c.name],
        if (likelyCause != null) 'likely_cause': likelyCause!.name,
        'damped': damped,
        'signals_available': signalsAvailable,
        'signals_total': signalsTotal,
        'coverage': round6(coverage),
        'confidence': confidence.name,
        'score': round6(score),
      };
}

/// One point of a per-signal trend.
class KoerperTrendPoint {
  final String date;
  final double? value;
  final double? baselineMedian;
  final double? rangeLow;
  final double? rangeHigh;
  final double? z;
  final bool outside;

  const KoerperTrendPoint({
    required this.date,
    this.value,
    this.baselineMedian,
    this.rangeLow,
    this.rangeHigh,
    this.z,
    this.outside = false,
  });

  Map<String, dynamic> toJson() => {
        'date': date,
        if (value != null) 'value': round6(value!),
        if (baselineMedian != null) 'median': round6(baselineMedian!),
        if (rangeLow != null) 'range_low': round6(rangeLow!),
        if (rangeHigh != null) 'range_high': round6(rangeHigh!),
        if (z != null) 'z': round6(z!),
        'outside': outside,
      };
}

/// The last [KoerperCheckConfig.trendNights] nights of one signal.
class KoerperTrend {
  final KoerperSignal signal;

  /// One point per evaluated input night inside the trend window, oldest first.
  final List<KoerperTrendPoint> points;

  /// Least-squares slope of the value per calendar night (signal unit), null
  /// with fewer than 3 values.
  final double? slopePerNight;

  /// The same slope signed in the illness direction (positive = worsening).
  final double? illnessSlopePerNight;

  const KoerperTrend({
    required this.signal,
    required this.points,
    required this.slopePerNight,
    required this.illnessSlopePerNight,
  });

  Map<String, dynamic> toJson() => {
        'signal': signal.name,
        'points': [for (final p in points) p.toJson()],
        if (slopePerNight != null) 'slope_per_night': round6(slopePerNight!),
        if (illnessSlopePerNight != null)
          'illness_slope_per_night': round6(illnessSlopePerNight!),
      };
}

/// Full history: one verdict per night plus a trend per signal.
class KoerperCheckHistory {
  final List<KoerperCheckDay> days;
  final Map<KoerperSignal, KoerperTrend> trends;

  const KoerperCheckHistory({required this.days, required this.trends});

  /// The most recent verdict, or null for an empty history.
  KoerperCheckDay? get latest => days.isEmpty ? null : days.last;

  Map<String, dynamic> toJson() => {
        'days': [for (final d in days) d.toJson()],
        'trends': {
          for (final e in trends.entries) e.key.name: e.value.toJson(),
        },
      };
}

// ---------------------------------------------------------------------------
// Engine
// ---------------------------------------------------------------------------

int _dayNumber(DateTime d) =>
    DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ 86400000;

/// Sort by date and drop unparsable dates. Several entries for the same
/// calendar day are MERGED, independent of input order: each measurement is
/// the median of its non-null values (mean of two), every flag is OR-ed, the
/// training load is the maximum, and the label is the smallest date string.
List<(int, KoerperNight)> _normalize(List<KoerperNight> nights) {
  final byDay = <int, List<KoerperNight>>{};
  for (final n in nights) {
    final d = DateTime.tryParse(n.date);
    if (d == null) continue;
    (byDay[_dayNumber(d)] ??= []).add(n);
  }
  final keys = byDay.keys.toList()..sort();
  return [for (final k in keys) (k, _merge(byDay[k]!))];
}

KoerperNight _merge(List<KoerperNight> group) {
  if (group.length == 1) return group.single;
  double? med(double? Function(KoerperNight) f) {
    final xs = [
      for (final n in group)
        if (f(n) case final v? when v.isFinite) v,
    ];
    return xs.isEmpty ? null : median(xs);
  }

  bool any(bool Function(KoerperNight) f) => group.any(f);
  final loads = [
    for (final n in group)
      if (n.priorDayTrainingLoad case final v? when v.isFinite) v,
  ];
  final labels = [for (final n in group) n.date]..sort();
  return KoerperNight(
    date: labels.first,
    respRate: med((n) => n.respRate),
    restingHr: med((n) => n.restingHr),
    skinTempDev: med((n) => n.skinTempDev),
    hrvMs: med((n) => n.hrvMs),
    spo2: med((n) => n.spo2),
    bodyBatteryCharge: med((n) => n.bodyBatteryCharge),
    sleepStress: med((n) => n.sleepStress),
    markedSick: any((n) => n.markedSick),
    priorDayTrainingLoad: loads.isEmpty ? null : loads.reduce(math.max),
    alcohol: any((n) => n.alcohol),
    vaccination: any((n) => n.vaccination),
    timeZoneChange: any((n) => n.timeZoneChange),
    lateBedtime: any((n) => n.lateBedtime),
  );
}

/// Per-signal state carried from night to night.
class _Track {
  double cusum = 0;
  int risingRun = 0;
  int outsideRun = 0;
  int? lastScoredDay;
  int? lastOutsideDay;
}

/// Evaluate every night of [nights] (any order; sorted internally).
///
/// Deterministic: the same input always yields the same output. Each night
/// only looks at earlier nights, so the verdict for a date never changes when
/// later nights are appended.
List<KoerperCheckDay> koerperCheckSeries(
  List<KoerperNight> nights, {
  KoerperCheckConfig config = const KoerperCheckConfig(),
  Map<String, Set<KoerperSignal>> falseAlarms = const {},
}) {
  final rows = _normalize(nights);
  final cfg = config;
  // Feedback takes effect the following night. Only adjust the ordinary
  // range, never the independent severe or cumulative thresholds.
  final offsets = <KoerperSignal, double>{};
  final tracks = {for (final s in KoerperSignal.values) s: _Track()};
  final out = <KoerperCheckDay>[];
  final rawByDay = <int, KoerperLight>{};
  final strongOutsideByDay = <int, int>{};
  final countingWeight = KoerperSignal.values
      .where(_counts)
      .fold<double>(0, (a, s) => a + (cfg.weights[s] ?? 0));

  for (var i = 0; i < rows.length; i++) {
    final (day, night) = rows[i];
    if (i > 0) {
      final previous = rows[i - 1].$2;
      if (!previous.markedSick) {
        for (final s in falseAlarms[previous.date] ?? const <KoerperSignal>{}) {
          offsets[s] = math.min(0.3, (offsets[s] ?? 0) + 0.1);
        }
      }
    }
    // Confounders first: a confounded night neither feeds the CUSUM nor
    // completes a red streak.
    final confounders = _confounders(rows, i, cfg);
    final confounded = confounders.isNotEmpty;
    final windowStart = day - cfg.skipRecentNights - cfg.baselineNights;
    final windowEnd = day - cfg.skipRecentNights - 1; // inclusive

    final readings = <KoerperSignalReading>[];
    for (final s in KoerperSignal.values) {
      final value = _clean(s, night.valueOf(s));
      final hist = <double>[];
      for (var j = i - 1; j >= 0; j--) {
        final (dj, nj) = rows[j];
        if (dj < windowStart) break;
        if (dj > windowEnd || nj.markedSick) continue;
        final v = _clean(s, nj.valueOf(s));
        if (v != null) hist.add(v);
      }
      final track = tracks[s]!;
      if (value == null) {
        readings.add(KoerperSignalReading(
          signal: s,
          state: KoerperSignalState.missing,
          baselineNights: hist.length,
        ));
        continue;
      }
      if (hist.length < cfg.minBaselineNights) {
        readings.add(KoerperSignalReading(
          signal: s,
          state: KoerperSignalState.learning,
          value: value,
          baselineMedian: hist.isEmpty ? null : median(hist),
          baselineNights: hist.length,
        ));
        continue;
      }
      final med = median(hist)!;
      var spread =
          median([for (final v in hist) (v - med).abs()])! * cfg.madToSigma;
      // Quantized data can collapse the MAD to 0: fall back to the SD.
      if (spread <= 0) spread = stddev(hist) ?? 0;
      if (!spread.isFinite) spread = 0;
      var floor = cfg.minScale[s] ?? 0;
      if (s == KoerperSignal.hrv) {
        floor = math.max(floor, cfg.hrvMinScaleFraction * med.abs());
      }
      // Whole-unit data (Garmin's nightly respiration and resting HR) from a
      // stable person sits on one or two grid values: its spread is below one
      // reporting step, or 0. That is the instrument's resolution, not missing
      // dispersion, so the scale is raised to one step instead of abstaining;
      // a one-step change is then z = 1 and never outside. A constant
      // baseline counts as on the grid too. Continuous data keeps its own
      // spread: the quantum only applies to a baseline that sits on the grid.
      final q = cfg.quantum[s] ?? 0;
      final gridData = _mostlyOnGrid(hist, q);
      final onGrid = spread <= 0 || gridData;
      final scale = math.max(math.max(spread, floor), onGrid ? q : 0.0);
      // On the grid, the plain median is a grid value and sits up to half a
      // step off the true centre (true 58.4 bpm reads mostly 58, some 59, so
      // the median is 58 and every night averages z ≈ +0.4). That bias alone
      // would let the CUSUM drift up. The grouped-data median interpolates
      // within the median's step instead.
      final center = gridData ? _gridMedian(hist, q) : med;
      if (scale <= 0 || !scale.isFinite) {
        // Neither a spread, a floor nor a quantum: z is undefined.
        readings.add(KoerperSignalReading(
          signal: s,
          state: KoerperSignalState.abstained,
          value: value,
          baselineMedian: med,
          baselineNights: hist.length,
          note: koerperDegenerateBaselineNote,
        ));
        continue;
      }
      final z = koerperDirection(s) * (value - center) / scale;
      final threshold = cfg.outsideZ + (offsets[s] ?? 0);
      final outside = z >= threshold;

      // Gap handling: a long unscored stretch resets runs and the CUSUM.
      final last = track.lastScoredDay;
      if (last == null || day - last - 1 > cfg.maxGapNights) {
        track
          ..cusum = 0
          ..risingRun = 0;
      }
      if (outside) {
        final lo = track.lastOutsideDay;
        track.outsideRun =
            (lo != null && day - lo == 1) ? track.outsideRun + 1 : 1;
        track.lastOutsideDay = day;
      } else {
        track.outsideRun = 0;
      }
      double? cusum;
      if (cfg.cusumSignals.contains(s)) {
        // A confounded night adds nothing: the accumulator and the rising
        // run carry over unchanged.
        if (!confounded) {
          track.cusum = math.max(
              0, track.cusum + math.min(z, cfg.cusumZCap) - cfg.cusumK);
          track.risingRun = z > cfg.cusumK ? track.risingRun + 1 : 0;
        }
        cusum = track.cusum;
      }
      track.lastScoredDay = day;

      readings.add(KoerperSignalReading(
        signal: s,
        state: KoerperSignalState.evaluated,
        value: value,
        baselineMedian: center,
        scale: scale,
        rangeLow: center - threshold * scale,
        rangeHigh: center + threshold * scale,
        z: z,
        outside: outside,
        baselineNights: hist.length,
        cusum: cusum,
      ));
    }

    // Readiness: how many counting signals have a baseline at all.
    var ready = 0;
    for (final s in KoerperSignal.values.where(_counts)) {
      final r = readings[s.index];
      if (r.baselineNights >= cfg.minBaselineNights) ready++;
    }
    final evaluated = [
      for (final r in readings)
        if (_counts(r.signal) && r.state == KoerperSignalState.evaluated) r,
    ];

    // Which signals count as outside tonight.
    final nonConfirmingOutside = evaluated
        .where((r) => r.outside && r.role != KoerperRole.confirming)
        .toList();
    final countedOutside = [
      ...nonConfirmingOutside,
      if (nonConfirmingOutside.isNotEmpty)
        ...evaluated
            .where((r) => r.outside && r.role == KoerperRole.confirming),
    ];
    final strongOutside =
        countedOutside.where((r) => r.role == KoerperRole.strong).length;
    // A confounded night cannot complete tomorrow's two-night red streak.
    strongOutsideByDay[day] = confounded ? 0 : strongOutside;

    final reasons = <KoerperReason>[];
    KoerperReason reasonFor(
            KoerperSignalReading r, KoerperReasonKind kind, int nightsCount) =>
        KoerperReason(
          signal: r.signal,
          kind: kind,
          delta: r.delta!,
          deltaPct: r.signal == KoerperSignal.skinTemp ? null : r.deltaPct,
          nights: nightsCount,
          z: r.z!,
        );

    KoerperLight raw;
    if (ready < cfg.minReadySignals) {
      raw = KoerperLight.learning;
    } else if (evaluated.isEmpty) {
      raw = KoerperLight.noData;
    } else {
      final strongEvaluated =
          evaluated.any((r) => r.role == KoerperRole.strong);
      // Red gate: at least two independent strong signals outside tonight.
      final redGate = strongOutside >= cfg.redStrongCount;
      var strongStreak = redGate;
      for (var k = 1; strongStreak && k < cfg.redConsecutiveNights; k++) {
        strongStreak = (strongOutsideByDay[day - k] ?? 0) >= cfg.redStrongCount;
      }
      final strongAtRedZ = countedOutside
          .where((r) => r.role == KoerperRole.strong && r.z! >= cfg.redZ)
          .length;
      final slowRise = [
        for (final r in evaluated)
          if (r.cusum != null &&
              r.cusum! >= cfg.cusumH &&
              tracks[r.signal]!.risingRun >= cfg.cusumMinNights)
            r,
      ];
      // Resp/temp alone above strongSingleZ, or ANY strong signal alone at
      // or above loneStrongZ (e.g. RHR +17 bpm): never green, but never red
      // alone.
      final strongSingle = [
        for (final r in evaluated)
          if ((cfg.singleSignalYellow.contains(r.signal) &&
                  r.z! >= cfg.strongSingleZ) ||
              (r.role == KoerperRole.strong && r.z! >= cfg.loneStrongZ))
            r,
      ];

      if (redGate &&
          (countedOutside.length >= cfg.redOutsideCount ||
              strongStreak ||
              strongAtRedZ >= cfg.redStrongCount)) {
        raw = KoerperLight.red;
      } else if (countedOutside.length >= cfg.yellowOutsideCount ||
          slowRise.isNotEmpty ||
          strongSingle.isNotEmpty) {
        raw = KoerperLight.yellow;
      } else if (strongEvaluated) {
        raw = KoerperLight.green;
      } else {
        // Only HRV / SpO₂ measured tonight: too little to call it green.
        raw = KoerperLight.noData;
      }

      for (final r in countedOutside) {
        final single = strongSingle.contains(r);
        reasons.add(reasonFor(
          r,
          single ? KoerperReasonKind.strongSingle : KoerperReasonKind.outside,
          tracks[r.signal]!.outsideRun,
        ));
      }
      for (final r in strongSingle) {
        if (!countedOutside.contains(r)) {
          reasons.add(reasonFor(r, KoerperReasonKind.strongSingle, 1));
        }
      }
      for (final r in slowRise) {
        reasons.add(reasonFor(
            r, KoerperReasonKind.slowRise, tracks[r.signal]!.risingRun));
      }
      // A single signal slightly outside (green) is still worth explaining.
      if (raw == KoerperLight.green || raw == KoerperLight.noData) {
        for (final r in evaluated.where((r) => r.outside)) {
          if (!countedOutside.contains(r)) {
            reasons.add(reasonFor(
                r, KoerperReasonKind.outside, tracks[r.signal]!.outsideRun));
          }
        }
      }
      for (final r in readings) {
        if (r.role == KoerperRole.support && r.outside) {
          reasons.add(reasonFor(
              r, KoerperReasonKind.supporting, tracks[r.signal]!.outsideRun));
        }
      }
      reasons.sort((a, b) {
        final ka = a.kind == KoerperReasonKind.supporting ? 1 : 0;
        final kb = b.kind == KoerperReasonKind.supporting ? 1 : 0;
        if (ka != kb) return ka.compareTo(kb);
        final c = b.z.compareTo(a.z);
        return c != 0 ? c : a.signal.index.compareTo(b.signal.index);
      });
    }
    rawByDay[day] = raw;

    // Damping.
    var light = raw;
    var damped = false;
    KoerperCause? likelyCause;
    if (confounders.isNotEmpty &&
        (raw == KoerperLight.yellow || raw == KoerperLight.red)) {
      likelyCause = confounders.first;
      final sustainedRed =
          raw == KoerperLight.red && rawByDay[day - 1] == KoerperLight.red;
      if (!sustainedRed) {
        light =
            raw == KoerperLight.red ? KoerperLight.yellow : KoerperLight.green;
        damped = true;
      }
    }

    final availWeight =
        evaluated.fold<double>(0, (a, r) => a + (cfg.weights[r.signal] ?? 0));
    final coverage = countingWeight > 0 ? availWeight / countingWeight : 0.0;
    final confidence = evaluated.isEmpty || raw == KoerperLight.learning
        ? KoerperConfidence.none
        : coverage >= 0.75
            ? KoerperConfidence.high
            : coverage >= 0.4
                ? KoerperConfidence.medium
                : KoerperConfidence.low;
    final score = countedOutside.fold<double>(
        0, (a, r) => a + (cfg.weights[r.signal] ?? 0) * r.z!);

    out.add(KoerperCheckDay(
      date: night.date,
      light: light,
      rawLight: raw,
      signals: readings,
      reasons: reasons,
      confounders: confounders,
      likelyCause: likelyCause,
      damped: damped,
      signalsAvailable: evaluated.length,
      signalsTotal: KoerperSignal.values.where(_counts).length,
      coverage: coverage,
      confidence: confidence,
      score: score,
    ));
  }
  return out;
}

/// Confounders of night [i], strongest explanation first.
List<KoerperCause> _confounders(
    List<(int, KoerperNight)> rows, int i, KoerperCheckConfig cfg) {
  final (day, n) = rows[i];
  final out = <KoerperCause>[];
  if (n.vaccination) out.add(KoerperCause.vaccination);
  if (n.alcohol) out.add(KoerperCause.alcohol);
  final load = n.priorDayTrainingLoad;
  if (load != null && load.isFinite && load > 0) {
    var high =
        cfg.trainingLoadAbsolute != null && load >= cfg.trainingLoadAbsolute!;
    if (!high) {
      // Compare with the user's typical TRAINING day, not with every day:
      // with mostly rest days the median over all days is 0, and the ratio
      // rule could never fire. Rest days still count as known history.
      var known = 0;
      final sessions = <double>[];
      for (var j = i - 1; j >= 0; j--) {
        final (dj, nj) = rows[j];
        if (dj < day - cfg.baselineNights) break;
        final l = nj.priorDayTrainingLoad;
        if (l == null || !l.isFinite || l < 0) continue;
        known++;
        if (l > 0) sessions.add(l);
      }
      if (known >= cfg.trainingLoadMinHistory &&
          sessions.length >= cfg.trainingLoadMinSessions) {
        high = load >= cfg.trainingLoadRatio * median(sessions)!;
      }
    }
    if (high) out.add(KoerperCause.trainingLoad);
  }
  if (n.timeZoneChange) out.add(KoerperCause.timeZoneChange);
  if (n.lateBedtime) out.add(KoerperCause.lateBedtime);
  return out;
}

/// Verdict for one night: [date] if given, else the most recent night.
/// Returns null when that night is not in [nights].
///
/// [falseAlarms] is the same feedback as in [koerperCheckSeries]: dates the
/// user marked as false alarms, with the signals concerned.
KoerperCheckDay? koerperCheck(
  List<KoerperNight> nights, {
  String? date,
  KoerperCheckConfig config = const KoerperCheckConfig(),
  Map<String, Set<KoerperSignal>> falseAlarms = const {},
}) {
  final target = date == null ? null : DateTime.tryParse(date);
  if (date != null && target == null) return null;
  // Only the target and earlier nights influence the verdict.
  final relevant = target == null
      ? nights
      : [
          for (final n in nights)
            if (DateTime.tryParse(n.date) case final d?
                when _dayNumber(d) <= _dayNumber(target))
              n,
        ];
  final series =
      koerperCheckSeries(relevant, config: config, falseAlarms: falseAlarms);
  if (series.isEmpty) return null;
  final last = series.last;
  if (target != null &&
      _dayNumber(DateTime.parse(last.date)) != _dayNumber(target)) {
    return null;
  }
  return last;
}

/// Whole history: [koerperCheckSeries] plus, per signal, the trend over the
/// last [KoerperCheckConfig.trendNights] calendar nights for the detail view.
KoerperCheckHistory koerperCheckHistory(
  List<KoerperNight> nights, {
  KoerperCheckConfig config = const KoerperCheckConfig(),
  Map<String, Set<KoerperSignal>> falseAlarms = const {},
}) {
  final days = koerperCheckSeries(nights, config: config, falseAlarms: falseAlarms);
  final trends = <KoerperSignal, KoerperTrend>{};
  if (days.isEmpty) {
    for (final s in KoerperSignal.values) {
      trends[s] = KoerperTrend(
          signal: s,
          points: const [],
          slopePerNight: null,
          illnessSlopePerNight: null);
    }
    return KoerperCheckHistory(days: days, trends: trends);
  }
  final dayNums = [for (final d in days) _dayNumber(DateTime.parse(d.date))];
  final lastDay = dayNums.last;
  final firstDay = lastDay - config.trendNights + 1;
  for (final s in KoerperSignal.values) {
    final points = <KoerperTrendPoint>[];
    final xs = <double>[];
    final ys = <double>[];
    for (var i = 0; i < days.length; i++) {
      if (dayNums[i] < firstDay) continue;
      final r = days[i].reading(s);
      points.add(KoerperTrendPoint(
        date: days[i].date,
        value: r.value,
        baselineMedian: r.baselineMedian,
        rangeLow: r.rangeLow,
        rangeHigh: r.rangeHigh,
        z: r.z,
        outside: r.outside,
      ));
      if (r.value != null) {
        xs.add((dayNums[i] - firstDay).toDouble());
        ys.add(r.value!);
      }
    }
    final slope = _olsSlope(xs, ys);
    trends[s] = KoerperTrend(
      signal: s,
      points: points,
      slopePerNight: slope,
      illnessSlopePerNight: slope == null ? null : slope * koerperDirection(s),
    );
  }
  return KoerperCheckHistory(days: days, trends: trends);
}

double? _olsSlope(List<double> xs, List<double> ys) {
  if (xs.length < 3) return null;
  final mx = xs.reduce((a, b) => a + b) / xs.length;
  final my = ys.reduce((a, b) => a + b) / ys.length;
  var sxy = 0.0, sxx = 0.0;
  for (var i = 0; i < xs.length; i++) {
    sxy += (xs[i] - mx) * (ys[i] - my);
    sxx += (xs[i] - mx) * (xs[i] - mx);
  }
  return sxx > 0 ? sxy / sxx : null;
}
