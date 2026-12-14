/// Coordinates in thousandths of the displayed image. Both outlines are
/// on the same image, so its aspect ratio cancels in the area ratio.
typedef PlatePoint = ({int x, int y});

const maxPlatePoints = 64;

int _turn(PlatePoint a, PlatePoint b, PlatePoint c) =>
    (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);

bool _intersects(PlatePoint a, PlatePoint b, PlatePoint c, PlatePoint d) {
  bool apart(int a, int b, int c, int d) =>
      (a < c && a < d && b < c && b < d) || (a > c && a > d && b > c && b > d);
  if (apart(a.x, b.x, c.x, d.x) || apart(a.y, b.y, c.y, d.y)) return false;
  return _turn(a, b, c) * _turn(a, b, d) <= 0 &&
      _turn(c, d, a) * _turn(c, d, b) <= 0;
}

/// Shoelace area. Reject crossed outlines and tiny slivers (< 0.5% of
/// the frame) where a tap's positioning error could dominate the result.
double? plateArea(List<PlatePoint> points) {
  final n = points.length;
  if (n < 3 || n > maxPlatePoints || points.toSet().length != n) return null;
  var twice = 0;
  for (var i = 0; i < n; i++) {
    final a = points[i], b = points[(i + 1) % n];
    if (a.x < 0 || a.x > 1000 || a.y < 0 || a.y > 1000) return null;
    twice += a.x * b.y - a.y * b.x;
    for (var j = i + 2; j < n; j++) {
      if (i == 0 && j == n - 1) continue;
      if (_intersects(a, b, points[j], points[(j + 1) % n])) return null;
    }
  }
  return twice.abs() < 10000 ? null : twice.abs() / 2;
}

/// Only for the same food at the same thickness in an overhead image.
/// This is a draft rounded to whole grams, never a nutrient calculation.
double? estimatePlateGrams({
  required double? knownGrams,
  required bool comparable,
  required List<PlatePoint> reference,
  required List<PlatePoint> eaten,
}) {
  if (!comparable ||
      knownGrams == null ||
      !knownGrams.isFinite ||
      knownGrams <= 0) {
    return null;
  }
  final a = plateArea(reference), b = plateArea(eaten);
  if (a == null || b == null) return null;
  final grams = knownGrams * (b / a);
  if (!grams.isFinite || grams < .5) return null;
  return grams.roundToDouble();
}

/// Scale a known amount from a labelled reference or a recipe yield.
/// The two quantities must use the same unit. Zero is a valid nutrient
/// amount, but neither a serving nor a reference may be zero.
double? scaleNutrient(double? value,
    {required double amount, required double reference}) {
  if (value == null ||
      !value.isFinite ||
      value < 0 ||
      !amount.isFinite ||
      amount <= 0 ||
      !reference.isFinite ||
      reference <= 0) return null;
  final fraction = amount / reference;
  final scaled = value * fraction;
  return fraction > 0 && scaled.isFinite ? scaled : null;
}
