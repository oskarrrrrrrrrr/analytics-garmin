import 'dart:math' as math;

/// Each value retains the unit in which the laboratory reported it.
typedef PhenoReading = ({double value, String unit});

/// First unit = model unit. Bounds are deliberately broad input safeguards
/// against transcription/unit errors, NOT reference or diagnostic intervals
/// and not part of Levine's fitted coefficients. Age uses the individually
/// known ages of Liu et al., doi:10.1371/journal.pmed.1002718 (85+ top-coded).
enum PhenoInput {
  age(['years'], 20, 84),
  albumin(['g/L', 'g/dL'], 5, 80),
  creatinine(['µmol/L', 'mg/dL'], 5, 3000),
  fastingGlucose(['mmol/L', 'mg/dL'], 1, 60),
  crp(['mg/dL', 'mg/L'], 0.0001, 100),
  lymphocytes(['%'], 0.01, 100),
  mcv(['fL'], 30, 180),
  rdwCv(['%'], 5, 50),
  alkalinePhosphatase(['U/L'], 1, 5000),
  whiteCells(['10⁹/L', '10³/µL'], 0.01, 500);

  const PhenoInput(this.units, this.min, this.max);
  final List<String> units;
  final double min, max;

  String? supportedUnit(String raw) {
    final unit = raw.trim().replaceAll('μ', 'µ');
    if (units.contains(unit)) return unit;
    if (this == creatinine && unit == 'umol/L') return units.first;
    if (this == whiteCells) {
      if (unit == '10^9/L') return units.first;
      if (const {'10^3/µL', '10^3/uL', 'K/µL', 'K/uL'}.contains(unit)) {
        return units.last;
      }
    }
    return null;
  }

  /// In model units, BEFORE applying the natural log to CRP.
  double? normalize(PhenoReading? reading) {
    if (reading == null || !reading.value.isFinite) return null;
    final unit = supportedUnit(reading.unit);
    if (unit == null) return null;
    final v = reading.value;
    if (this == age && v != v.truncateToDouble()) return null;
    final n = switch ((this, unit)) {
      (albumin, 'g/dL') => v * 10,
      (creatinine, 'mg/dL') => v * 88.4,
      (fastingGlucose, 'mg/dL') => v / 18.0182,
      (crp, 'mg/L') => v / 10,
      _ => v,
    };
    return n.isFinite && n >= min && n <= max ? n : null;
  }
}

/// Clinical phenotypic age in years. Supply ONLY one confirmed fasting draw
/// and chronological age in completed years at collection. No imputation.
/// Levine et al., Aging 2018, doi:10.18632/aging.101414, Supplement 1,
/// Supplementary Methods and Table S1 (clinical step only, not DNAm).
double? phenotypicAge(Map<PhenoInput, PhenoReading> draw) {
  final values = <PhenoInput, double>{};
  for (final input in PhenoInput.values) {
    final n = input.normalize(draw[input]);
    if (n == null) return null;
    values[input] = n;
  }
  final xb = -19.9067 -
      0.0336 * values[PhenoInput.albumin]! +
      0.0095 * values[PhenoInput.creatinine]! +
      0.1953 * values[PhenoInput.fastingGlucose]! +
      0.0954 * math.log(values[PhenoInput.crp]!) -
      0.0120 * values[PhenoInput.lymphocytes]! +
      0.0268 * values[PhenoInput.mcv]! +
      0.3306 * values[PhenoInput.rdwCv]! +
      0.0019 * values[PhenoInput.alkalinePhosphatase]! +
      0.0554 * values[PhenoInput.whiteCells]! +
      0.0804 * values[PhenoInput.age]!;
  // -ln(1-CDF) = exp(xb) * (exp(120*gamma)-1)/gamma. Cancel
  // log(exp(xb)) directly to avoid catastrophic cancellation at CDF ~ 1.
  const gamma = 0.0076927;
  final scale = (math.exp(120 * gamma) - 1) / gamma;
  final years = 141.50225 + (xb + math.log(0.00553 * scale)) / 0.090165;
  // Suppress implausible extrapolations instead of clamping the model.
  return years.isFinite && years > 0 && years <= 120 ? years : null;
}

/// Check two ages in completed years without constructing a birth date.
/// Inputs are local calendar dates. Leap years and DST need no durations.
bool compatibleDrawAges(
    DateTime earlier, double ageThen, DateTime later, double ageNow) {
  if (PhenoInput.age.normalize((value: ageThen, unit: 'years')) == null ||
      PhenoInput.age.normalize((value: ageNow, unit: 'years')) == null) {
    return false;
  }
  final from = earlier.month * 100 + earlier.day;
  final to = later.month * 100 + later.day;
  final years = later.year - earlier.year;
  if (years < 0 || (years == 0 && to <= from)) return false;
  final step = ageNow - ageThen;
  return step == years ||
      (to < from && step == years - 1) ||
      (to > from && step == years + 1);
}
