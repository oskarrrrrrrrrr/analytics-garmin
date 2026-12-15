// Intraday Body Battery and stress curves from Garmin Connect's
// `/wellness-service/wellness/dailyStress/{yyyy-MM-dd}` payload.
//
// HONESTY: these are Garmin's own values, carried through for display. Nothing
// here is computed by OpenStrap except the storage downsampling (one point per
// bucket, see [downsampleGarminLevels]) and the convenience totals of
// [bodyBatterySummary]. No computed metric reads this data.

import 'details.dart';

/// Default storage resolution: one point per 15 minutes (Garmin sends 3-min
/// points, so a full day shrinks from ~480 to at most 96 points per curve).
const int kGarminIntradayBucketMs = 15 * 60 * 1000;

// Plausible epoch-ms window (2000-01-01 .. 2100-01-01). Anything outside is a
// placeholder or a unit mix-up (seconds instead of ms) and is dropped.
const int _minTsMs = 946684800000;
const int _maxTsMs = 4102444800000;

/// One curve point: epoch milliseconds (UTC, as Garmin sends them) and an
/// integer level 0..100.
class GarminLevelPoint {
  final int tMs;
  final int level;

  const GarminLevelPoint(this.tMs, this.level);

  /// Compact form `[tMs, level]`.
  List<int> toJson() => [tMs, level];

  @override
  bool operator ==(Object other) =>
      other is GarminLevelPoint && other.tMs == tMs && other.level == level;

  @override
  int get hashCode => Object.hash(tMs, level);

  @override
  String toString() => 'GarminLevelPoint($tMs, $level)';
}

/// Garmin's intraday Body Battery and stress curves for one day, downsampled
/// for storage.
///
/// Both lists are sorted by time, free of duplicate timestamps, and hold only
/// levels 0..100. Stress samples Garmin marks as unmeasured (`-1`) or activity
/// (`-2`) produce no point; their raw counts are kept in
/// [stressUnmeasuredCount] / [stressActivityCount]. A bucket without any
/// valid sample has no point, so missing buckets are the gaps: use
/// [bodyBatterySegments] / [stressSegments] to draw a curve with gaps.
class GarminIntraday {
  final List<GarminLevelPoint> bodyBattery;
  final List<GarminLevelPoint> stress;

  /// Raw (pre-downsampling) stress samples with level `-1` (not measured,
  /// e.g. off-wrist) and `-2` (activity, stress not computed).
  final int stressUnmeasuredCount;
  final int stressActivityCount;

  /// Bucket width the points were downsampled to.
  final int bucketMs;

  const GarminIntraday({
    this.bodyBattery = const [],
    this.stress = const [],
    this.stressUnmeasuredCount = 0,
    this.stressActivityCount = 0,
    this.bucketMs = kGarminIntradayBucketMs,
  });

  /// True when neither curve has a point (the `-1`/`-2` counts alone do not
  /// make a curve).
  bool get isEmpty => bodyBattery.isEmpty && stress.isEmpty;

  /// Parses Garmin Connect's `dailyStress` payload.
  ///
  /// Columns are located through `stressValueDescriptorsDTOList` /
  /// `bodyBatteryValueDescriptorsDTOList` when present (`key`/`index`, or
  /// Garmin's `bodyBatteryValueDescriptorKey`/`...Index`); otherwise the
  /// positional layout is used: stress `[tsMs, level]`, Body Battery
  /// `[tsMs, status, level, version]`. Malformed rows (null, short, non-numeric,
  /// out of range) are skipped, rows are sorted, and a duplicate timestamp
  /// keeps the row that comes last in the payload. Returns null when no
  /// curve has a valid point.
  static GarminIntraday? fromGarminDailyStressJson(
    Map? json, {
    int bucketMs = kGarminIntradayBucketMs,
    String? expectedDate,
  }) {
    if (json == null || bucketMs <= 0) return null;
    // A payload for another day (cache-key or midnight off-by-one) must not
    // be attached to this one.
    final cal = json['calendarDate'];
    if (expectedDate != null &&
        cal is String &&
        cal.trim().isNotEmpty &&
        cal.trim() != expectedDate) {
      return null;
    }

    const stressFallback = (ts: 0, level: 1);
    const bbFallback = (ts: 0, level: 2);
    final stressCols = _columns(
      json['stressValueDescriptorsDTOList'],
      levelKey: 'stresslevel',
      fallbackTs: stressFallback.ts,
      fallbackLevel: stressFallback.level,
    );
    final bbCols = _columns(
      json['bodyBatteryValueDescriptorsDTOList'],
      levelKey: 'bodybatterylevel',
      fallbackTs: bbFallback.ts,
      fallbackLevel: bbFallback.level,
    );

    ({Map<int, int> byTs, int unmeasured, int activity}) readStress(
        _Cols cols) {
      var unmeasured = 0;
      var activity = 0;
      final byTs = <int, int>{};
      final raw = json['stressValuesArray'];
      if (raw is List) {
        for (final row in raw) {
          final cell = _cell(row, cols);
          if (cell == null) continue;
          final (ts, level) = cell;
          if (level == -1) {
            unmeasured++;
          } else if (level == -2) {
            activity++;
          } else if (level >= 0 && level <= 100) {
            byTs[ts] = level;
          }
        }
      }
      return (byTs: byTs, unmeasured: unmeasured, activity: activity);
    }

    Map<int, int> readBb(_Cols cols) {
      final byTs = <int, int>{};
      final raw = json['bodyBatteryValuesArray'];
      if (raw is List) {
        for (final row in raw) {
          final cell = _cell(row, cols);
          if (cell == null) continue;
          final (ts, level) = cell;
          if (level >= 0 && level <= 100) byTs[ts] = level;
        }
      }
      return byTs;
    }

    // Descriptors that name columns the rows do not have yield nothing; the
    // positional layout is the next best guess rather than a silent blank.
    var stressRead = readStress(stressCols);
    if (stressRead.byTs.isEmpty && stressCols != stressFallback) {
      final retry = readStress(stressFallback);
      if (retry.byTs.isNotEmpty) stressRead = retry;
    }
    var bbByTs = readBb(bbCols);
    if (bbByTs.isEmpty && bbCols != bbFallback) bbByTs = readBb(bbFallback);

    final out = GarminIntraday(
      bodyBattery: downsampleGarminLevels(_sorted(bbByTs), bucketMs: bucketMs),
      stress: downsampleGarminLevels(
        _sorted(stressRead.byTs),
        bucketMs: bucketMs,
      ),
      stressUnmeasuredCount: stressRead.unmeasured,
      stressActivityCount: stressRead.activity,
      bucketMs: bucketMs,
    );
    return out.isEmpty ? null : out;
  }

  /// Body Battery curve split at missing buckets (each segment is one
  /// continuous line).
  List<List<GarminLevelPoint>> get bodyBatterySegments =>
      garminCurveSegments(bodyBattery, bucketMs: bucketMs);

  /// Stress curve split at missing buckets (unmeasured, activity, no data).
  List<List<GarminLevelPoint>> get stressSegments =>
      garminCurveSegments(stress, bucketMs: bucketMs);

  /// Per curve, keeps whichever copy reaches later in the day (a midday
  /// fetch must not cut off an evening one); ties keep this day's copy, and
  /// an empty curve is filled from [o].
  GarminIntraday mergedWith(GarminIntraday? o) {
    if (o == null) return this;
    bool keepOwn(List<GarminLevelPoint> own, List<GarminLevelPoint> other) =>
        other.isEmpty || (own.isNotEmpty && own.last.tMs >= other.last.tMs);
    final useOwnStress = keepOwn(stress, o.stress);
    final useOwnBb = keepOwn(bodyBattery, o.bodyBattery);
    List<GarminLevelPoint> borrowed(List<GarminLevelPoint> pts) =>
        o.bucketMs == bucketMs
            ? pts
            : downsampleGarminLevels(pts, bucketMs: bucketMs);
    return GarminIntraday(
      bodyBattery: useOwnBb ? bodyBattery : borrowed(o.bodyBattery),
      stress: useOwnStress ? stress : borrowed(o.stress),
      stressUnmeasuredCount:
          useOwnStress ? stressUnmeasuredCount : o.stressUnmeasuredCount,
      stressActivityCount:
          useOwnStress ? stressActivityCount : o.stressActivityCount,
      bucketMs: bucketMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'bucket_ms': bucketMs,
        'body_battery': [for (final p in bodyBattery) p.toJson()],
        'stress': [for (final p in stress) p.toJson()],
        if (stressUnmeasuredCount > 0)
          'stress_unmeasured': stressUnmeasuredCount,
        if (stressActivityCount > 0) 'stress_activity': stressActivityCount,
      };

  /// Inverse of [toJson]. Applies the same validation as the Garmin parser
  /// (range, sort, de-duplication) and caps each curve at one point per
  /// bucket, so a tampered or legacy cache entry cannot grow unbounded.
  static GarminIntraday? fromJson(Map? json) {
    if (json == null) return null;
    final b = _int(json['bucket_ms']);
    final bucketMs = (b != null && b > 0) ? b : kGarminIntradayBucketMs;
    List<GarminLevelPoint> read(Object? raw) {
      final byTs = <int, int>{};
      if (raw is List) {
        for (final row in raw) {
          final cell = _cell(row, const (ts: 0, level: 1));
          if (cell == null) continue;
          final (ts, level) = cell;
          if (level >= 0 && level <= 100) byTs[ts] = level;
        }
      }
      return downsampleGarminLevels(_sorted(byTs), bucketMs: bucketMs);
    }

    int count(Object? v) {
      final i = _int(v);
      return (i != null && i > 0) ? i : 0;
    }

    final out = GarminIntraday(
      bodyBattery: read(json['body_battery']),
      stress: read(json['stress']),
      stressUnmeasuredCount: count(json['stress_unmeasured']),
      stressActivityCount: count(json['stress_activity']),
      bucketMs: bucketMs,
    );
    return out.isEmpty ? null : out;
  }
}

/// Downsamples a time-sorted, de-duplicated curve to at most one point per
/// [bucketMs] bucket (buckets aligned to the epoch, `floor(tMs / bucketMs)`).
///
/// Choice: **median bucket**. Each bucket becomes one point at the bucket's
/// start time whose level is the lower median of the bucket's samples. The
/// median ignores single-sample spikes and never invents a level Garmin did
/// not send. Exception: the last bucket keeps the last raw sample (its time
/// and level), so the curve ends at Garmin's current value. Deterministic:
/// the same input always yields the same output, and applying it to its own
/// output changes nothing.
List<GarminLevelPoint> downsampleGarminLevels(
  List<GarminLevelPoint> points, {
  int bucketMs = kGarminIntradayBucketMs,
}) {
  if (points.isEmpty || bucketMs <= 0) return const [];
  final out = <GarminLevelPoint>[];
  var i = 0;
  while (i < points.length) {
    final bucket = points[i].tMs ~/ bucketMs;
    var j = i;
    while (j < points.length && points[j].tMs ~/ bucketMs == bucket) {
      j++;
    }
    if (j == points.length) {
      out.add(points[j - 1]);
    } else {
      final levels = [for (var k = i; k < j; k++) points[k].level]..sort();
      out.add(
        GarminLevelPoint(bucket * bucketMs, levels[(levels.length - 1) ~/ 2]),
      );
    }
    i = j;
  }
  return List.unmodifiable(out);
}

/// Splits a downsampled curve into continuous segments: a new segment starts
/// whenever at least one bucket between two points has no point.
List<List<GarminLevelPoint>> garminCurveSegments(
  List<GarminLevelPoint> points, {
  int bucketMs = kGarminIntradayBucketMs,
}) {
  if (points.isEmpty || bucketMs <= 0) return const [];
  final segments = <List<GarminLevelPoint>>[];
  var current = <GarminLevelPoint>[points.first];
  for (var k = 1; k < points.length; k++) {
    if (points[k].tMs ~/ bucketMs - points[k - 1].tMs ~/ bucketMs > 1) {
      segments.add(current);
      current = <GarminLevelPoint>[];
    }
    current.add(points[k]);
  }
  segments.add(current);
  return segments;
}

/// What the Today screen shows next to the Body Battery curve.
class GarminBodyBatterySummary {
  /// Level of the last point (Garmin's latest value).
  final int currentLevel;

  /// Time of the last point (epoch ms, UTC).
  final int lastPointMs;

  /// Charged / drained since midnight. Garmin's own daily totals
  /// ([GarminDailyDetails.bodyBatteryCharged] / `...Drained`) when passed,
  /// otherwise the sum of rises / falls between consecutive curve points
  /// (a lower bound, because the stored curve is downsampled).
  final int charged;
  final int drained;

  /// True when [charged] / [drained] are Garmin's daily totals.
  final bool totalsFromGarmin;

  const GarminBodyBatterySummary({
    required this.currentLevel,
    required this.lastPointMs,
    required this.charged,
    required this.drained,
    required this.totalsFromGarmin,
  });
}

/// Summary of the Body Battery curve; null without any Body Battery point.
///
/// Pass [daily] to prefer Garmin's own charged/drained totals over the
/// curve-derived ones (both must be present to be used).
GarminBodyBatterySummary? bodyBatterySummary(
  GarminIntraday? intraday, {
  GarminDailyDetails? daily,
}) {
  final pts = intraday?.bodyBattery ?? const <GarminLevelPoint>[];
  if (pts.isEmpty) return null;
  final gCharged = daily?.bodyBatteryCharged;
  final gDrained = daily?.bodyBatteryDrained;
  final fromGarmin = gCharged != null && gDrained != null;
  var up = 0;
  var down = 0;
  if (!fromGarmin) {
    for (var k = 1; k < pts.length; k++) {
      final d = pts[k].level - pts[k - 1].level;
      if (d > 0) up += d;
      if (d < 0) down -= d;
    }
  }
  return GarminBodyBatterySummary(
    currentLevel: pts.last.level,
    lastPointMs: pts.last.tMs,
    charged: fromGarmin ? gCharged.round() : up,
    drained: fromGarmin ? gDrained.round() : down,
    totalsFromGarmin: fromGarmin,
  );
}

typedef _Cols = ({int ts, int level});

/// Column indices from a Garmin descriptor list, or the positional fallback
/// when descriptors are missing or do not name both columns.
_Cols _columns(
  Object? descriptors, {
  required String levelKey,
  required int fallbackTs,
  required int fallbackLevel,
}) {
  int? ts;
  int? level;
  if (descriptors is List) {
    for (final d in descriptors) {
      if (d is! Map) continue;
      String? key;
      int? index;
      for (final e in d.entries) {
        final name = e.key.toString().toLowerCase();
        if (name == 'key' || name.endsWith('descriptorkey')) {
          key = e.value?.toString().trim().toLowerCase();
        } else if (name == 'index' || name.endsWith('descriptorindex')) {
          index = _int(e.value);
        }
      }
      if (key == null || index == null || index < 0) continue;
      if (key == 'timestamp') ts ??= index;
      if (key == levelKey) level ??= index;
    }
  }
  if (ts == null || level == null || ts == level) {
    return (ts: fallbackTs, level: fallbackLevel);
  }
  return (ts: ts, level: level);
}

(int, int)? _cell(Object? row, _Cols cols) {
  if (row is! List) return null;
  if (cols.ts >= row.length || cols.level >= row.length) return null;
  final ts = _int(row[cols.ts]);
  final level = _int(row[cols.level]);
  if (ts == null || level == null) return null;
  if (ts < _minTsMs || ts > _maxTsMs) return null;
  return (ts, level);
}

List<GarminLevelPoint> _sorted(Map<int, int> byTs) {
  final keys = byTs.keys.toList()..sort();
  return [for (final k in keys) GarminLevelPoint(k, byTs[k]!)];
}

int? _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  if (v is String) {
    final s = v.trim();
    final direct = int.tryParse(s);
    if (direct != null) return direct;
    final d = double.tryParse(s);
    return (d != null && d.isFinite) ? d.round() : null;
  }
  return null;
}
