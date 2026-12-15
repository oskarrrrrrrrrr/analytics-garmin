// Pure-Dart Garmin data models and JSON parsers.
//
// Zero runtime dependencies, deterministic, no I/O. Designed to accept data
// from any Garmin ingestion route without coupling analytics to transport:
//   - Garmin Connect API (daily summaries, 2-min HR, 5-min overnight HRV,
//     sleep stage epochs, respiration, skin temp, FIT activity streams)
//   - Intervals.icu official Garmin bridge API (wellness + activities + streams)
//   - Garmin GDPR bulk export / Gadgetbridge local FIT extraction
//
// HONESTY: missing fields stay null. Nothing is defaulted or fabricated.

import '../onehz/types.dart' show RrSeries, Sex;
import '../onehz/workout/calories.dart' show WorkoutUserProfile;
import 'details.dart';
import 'intraday.dart';

export 'details.dart';
export 'intraday.dart';

/// Canonical `deviceFamily` stamp for Garmin watch data ingested into
/// `openstrap_analytics`.
const String kGarminDeviceFamily = 'garmin';

/// One timestamped scalar reading from a Garmin stream (HR, 5-min HRV,
/// respiration, skin temp, etc.).
class GarminTimedValue {
  /// Unix timestamp in milliseconds (UTC or consistent local epoch).
  final int tsMs;

  /// Measured value in its native unit (bpm, ms, breaths/min, °C, ...).
  final double value;

  const GarminTimedValue(this.tsMs, this.value);

  Map<String, dynamic> toJson() => {'ts_ms': tsMs, 'value': value};
}

/// One scored sleep stage span from Garmin (`wake`, `light`, `deep`, `rem`).
class GarminSleepStage {
  final int startMs;
  final int endMs;

  /// Canonical OpenStrap stage label: `'wake' | 'light' | 'deep' | 'rem'`.
  final String stage;

  const GarminSleepStage({
    required this.startMs,
    required this.endMs,
    required this.stage,
  });

  /// Map Garmin Connect's numeric `activityLevel` (`0=deep, 1=light, 2=rem,
  /// 3=awake`) or string label to OpenStrap's canonical stage name, or null if
  /// unmeasurable/unknown.
  static String? normalizeStage(Object? raw) {
    if (raw == null) return null;
    if (raw is num) {
      return switch (raw.toInt()) {
        0 => 'deep',
        1 => 'light',
        2 => 'rem',
        3 => 'wake',
        _ => null,
      };
    }
    final s = raw.toString().trim().toLowerCase();
    return switch (s) {
      '0' || 'deep' || 'deepsleep' || 'deep_sleep' => 'deep',
      '1' || 'light' || 'lightsleep' || 'light_sleep' => 'light',
      '2' || 'rem' || 'remsleep' || 'rem_sleep' => 'rem',
      '3' || 'wake' || 'awake' => 'wake',
      _ => null,
    };
  }

  Map<String, dynamic> toJson() => {
        'start_ms': startMs,
        'end_ms': endMs,
        'stage': stage,
      };
}

/// One sleep session as reported by Garmin (main nocturnal sleep or nap).
class GarminSleepInput {
  final int? startMs;
  final int? endMs;

  /// Scored stage spans, if available (Garmin Connect `sleepLevels`).
  final List<GarminSleepStage> stages;

  /// Optional precomputed total sleep duration in seconds (used only when
  /// [stages] is empty, e.g. from Intervals.icu wellness `sleepSecs`).
  final int? totalSleepSec;

  /// Optional precomputed stage durations in seconds (used when per-span
  /// [stages] are unavailable).
  final int? deepSec;
  final int? lightSec;
  final int? remSec;
  final int? awakeSec;

  /// Local UTC offset in minutes for circular midsleep / chronotype / SRI
  /// calculations (e.g. +60 for CET, +120 for CEST). Defaults to 0 (UTC) when
  /// timestamps are already local-wall-clock or offset is unknown.
  final int utcOffsetMinutes;

  /// Whether this night was an unconstrained / free night (no alarm / weekend)
  /// for `sleepDebt`, `socialJetlag`, and `chronotype`. Null lets the pipeline
  /// infer free days from weekend dates (Sat/Sun) only when explicitly enabled.
  final bool? isFreeNight;

  const GarminSleepInput({
    this.startMs,
    this.endMs,
    this.stages = const [],
    this.totalSleepSec,
    this.deepSec,
    this.lightSec,
    this.remSec,
    this.awakeSec,
    this.utcOffsetMinutes = 0,
    this.isFreeNight,
  });

  /// Total sleep time in seconds from [stages] when present, else from
  /// [totalSleepSec] or the sum of stage durations. Null when absent.
  int? get effectiveSleepSec {
    if (stages.isNotEmpty) {
      var sumMs = 0;
      for (final s in stages) {
        if (s.stage == 'light' || s.stage == 'deep' || s.stage == 'rem') {
          final d = s.endMs - s.startMs;
          if (d > 0) sumMs += d;
        }
      }
      return sumMs > 0 ? (sumMs / 1000.0).round() : null;
    }
    if (totalSleepSec != null && totalSleepSec! > 0) return totalSleepSec;
    final parts = [deepSec, lightSec, remSec];
    if (parts.any((p) => p != null)) {
      final sum = (deepSec ?? 0) + (lightSec ?? 0) + (remSec ?? 0);
      return sum > 0 ? sum : null;
    }
    return null;
  }

  /// Parse Garmin Connect's `dailySleepDTO` + optional `sleepLevels` payload.
  factory GarminSleepInput.fromGarminConnectJson(
    Map<String, dynamic> json, {
    int utcOffsetMinutes = 0,
    bool? isFreeNight,
  }) {
    final dto = json['dailySleepDTO'] is Map<String, dynamic>
        ? json['dailySleepDTO'] as Map<String, dynamic>
        : json;

    // `*Local` timestamps are the local wall clock without a zone. They are
    // always read as wall-clock-as-UTC (never in the host zone), so the result
    // does not depend on the machine the code runs on.
    final gmtStart = _parseIsoOrMs(dto['sleepStartTimestampGMT'], assumeUtc: true);
    final gmtEnd = _parseIsoOrMs(dto['sleepEndTimestampGMT'], assumeUtc: true);
    final localStart =
        _parseIsoOrMs(dto['sleepStartTimestampLocal'], assumeUtc: true);
    final localEnd =
        _parseIsoOrMs(dto['sleepEndTimestampLocal'], assumeUtc: true);

    // Infer local offset if both GMT and Local timestamps are present.
    var offsetMin = utcOffsetMinutes;
    if (offsetMin == 0 && gmtStart != null && localStart != null) {
      final candidate = ((localStart - gmtStart) / 60000.0).round();
      if (candidate >= -720 && candidate <= 840) {
        offsetMin = candidate;
      }
    }
    offsetMin = offsetMin.clamp(-720, 840);

    // Without a GMT field, convert the wall clock with the known offset.
    final startMs = gmtStart ?? _wallClockToUtcMs(localStart, offsetMin);
    final endMs = gmtEnd ?? _wallClockToUtcMs(localEnd, offsetMin);

    final rawLevels = json['sleepLevels'] ?? dto['sleepLevels'];
    final stagesByStart = <int, GarminSleepStage>{};
    if (rawLevels is List) {
      for (final item in rawLevels) {
        if (item is! Map) continue;
        final s = _parseIsoOrMs(item['startGMT'], assumeUtc: true);
        final e = _parseIsoOrMs(item['endGMT'], assumeUtc: true);
        final label = GarminSleepStage.normalizeStage(
          item['activityLevel'] ?? item['stage'],
        );
        if (s != null && e != null && e > s && label != null) {
          stagesByStart[s] = GarminSleepStage(startMs: s, endMs: e, stage: label);
        }
      }
    }
    final stages = stagesByStart.values.toList()
      ..sort((a, b) => a.startMs.compareTo(b.startMs));

    return GarminSleepInput(
      startMs: startMs,
      endMs: (startMs != null && endMs != null && endMs > startMs) ? endMs : null,
      stages: stages,
      totalSleepSec: _nonNegInt(_asInt(dto['sleepTimeSeconds'])),
      deepSec: _nonNegInt(_asInt(dto['deepSleepSeconds'])),
      lightSec: _nonNegInt(_asInt(dto['lightSleepSeconds'])),
      remSec: _nonNegInt(_asInt(dto['remSleepSeconds'])),
      awakeSec: _nonNegInt(_asInt(dto['awakeSleepSeconds'])),
      utcOffsetMinutes: offsetMin,
      isFreeNight: isFreeNight,
    );
  }
}

/// One Garmin workout / activity (from Garmin Connect, `.FIT`, or Intervals.icu).
class GarminWorkoutInput {
  final String? id;
  final String sport;
  final int startMs;
  final int endMs;

  /// High-resolution HR samples during the workout (typically 1 Hz from `.FIT`).
  final List<GarminTimedValue> hrSeries;

  /// Optional post-workout HR tail samples (for `hrRecovery`). When omitted,
  /// callers can still compute HRR if [hrSeries] extends past the peak effort.
  final List<GarminTimedValue> recoveryHrTail;

  /// Optional beat-to-beat RR intervals (e.g. when recorded with a chest strap
  /// like HRM-Pro or Polar H10).
  final RrSeries? rrSeries;

  /// Optional Garmin-reported summary values (kept for transparency, never used
  /// to fabricate analytics inputs).
  final double? garminCaloriesKcal;
  final double? distanceMeters;
  final double? avgHr;
  final double? maxHr;

  /// Garmin activity title (`activityName`; GDPR `name`).
  final String? activityName;

  /// Total ascent in metres (`elevationGain`; GDPR stores cm).
  final double? elevationGainM;

  /// Average speed in m/s (`averageSpeed`; GDPR `avgSpeed` in cm/ms).
  final double? averageSpeedMps;

  /// Garmin Training Effect, 0.0..5.0 (`aerobicTrainingEffect`,
  /// `anaerobicTrainingEffect`).
  final double? aerobicTrainingEffect;
  final double? anaerobicTrainingEffect;

  /// Garmin's VO2max estimate recorded with this activity (`vO2MaxValue`,
  /// ml/kg/min). Informational.
  final double? vo2MaxValue;

  const GarminWorkoutInput({
    this.id,
    required this.sport,
    required this.startMs,
    required this.endMs,
    this.hrSeries = const [],
    this.recoveryHrTail = const [],
    this.rrSeries,
    this.garminCaloriesKcal,
    this.distanceMeters,
    this.avgHr,
    this.maxHr,
    this.activityName,
    this.elevationGainM,
    this.averageSpeedMps,
    this.aerobicTrainingEffect,
    this.anaerobicTrainingEffect,
    this.vo2MaxValue,
  });

  /// Parse one Garmin Connect activity object (`/activitylist-service/
  /// activities/search/activities` item or `/activity-service/activity/{id}`
  /// summary). HR streams are not part of that payload; pass them in
  /// [hrSeries] when fetched separately.
  ///
  /// Throws [FormatException] when the activity has no usable start time;
  /// use [tryFromGarminConnectJson] to skip such activities instead.
  factory GarminWorkoutInput.fromGarminConnectJson(
    Map<String, dynamic> json, {
    List<GarminTimedValue> hrSeries = const [],
    int utcOffsetMinutes = 0,
  }) =>
      tryFromGarminConnectJson(
        json,
        hrSeries: hrSeries,
        utcOffsetMinutes: utcOffsetMinutes,
      ) ??
      (throw const FormatException('Garmin activity without start time'));

  /// Like [fromGarminConnectJson] but returns null when the activity has no
  /// usable start time (never fabricates a 1970 workout).
  ///
  /// [utcOffsetMinutes] is only used when the payload has no GMT start and
  /// the zone-less `startTimeLocal` wall clock has to be converted to UTC.
  static GarminWorkoutInput? tryFromGarminConnectJson(
    Map<String, dynamic> json, {
    List<GarminTimedValue> hrSeries = const [],
    int utcOffsetMinutes = 0,
  }) {
    final summary = json['summaryDTO'] is Map
        ? <String, dynamic>{...json, ...(json['summaryDTO'] as Map).cast<String, dynamic>()}
        : json;
    final startMs = _parseIsoOrMs(summary['startTimeGMT'], assumeUtc: true) ??
        _parseIsoOrMs(summary['beginTimestamp'], assumeUtc: true) ??
        _wallClockToUtcMs(
          _parseIsoOrMs(summary['startTimeLocal'], assumeUtc: true),
          utcOffsetMinutes,
        );
    if (startMs == null || startMs <= 0) return null;
    final durSec = _asDouble(summary['elapsedDuration']) ??
        _asDouble(summary['duration']) ??
        0.0;
    final endMs = startMs + (durSec > 0 ? (durSec * 1000.0).round() : 0);
    final type = summary['activityType'] ?? summary['activityTypeDTO'];
    final rawSport =
        (type is Map ? type['typeKey'] : type)?.toString().trim() ?? 'other';
    final x = parseGarminActivityExtras(summary);
    return GarminWorkoutInput(
      id: (summary['activityId'] ?? json['activityId'])?.toString(),
      sport: rawSport.isEmpty ? 'other' : rawSport,
      startMs: startMs,
      endMs: endMs,
      hrSeries: hrSeries,
      garminCaloriesKcal: _inRange(_asDouble(summary['calories']), 0.0, 20000.0),
      distanceMeters: _inRange(_asDouble(summary['distance']), 0.0, 500000.0),
      avgHr: _inRange(_asDouble(summary['averageHR']), 25.0, 240.0),
      maxHr: _inRange(_asDouble(summary['maxHR']), 25.0, 240.0),
      activityName: x.activityName,
      elevationGainM: x.elevationGainM,
      averageSpeedMps: x.averageSpeedMps,
      aerobicTrainingEffect: x.aerobicTrainingEffect,
      anaerobicTrainingEffect: x.anaerobicTrainingEffect,
      vo2MaxValue: x.vo2MaxValue,
    );
  }

  /// Parse an Intervals.icu activity JSON (with optional `streams` map holding
  /// `time` in seconds and `heartrate` in bpm).
  ///
  /// Throws [FormatException] when the activity has no usable start time;
  /// use [tryFromIntervalsIcuJson] to skip such activities instead.
  factory GarminWorkoutInput.fromIntervalsIcuJson(
    Map<String, dynamic> json, {
    List<int>? timeSecStream,
    List<num?>? hrStream,
    int utcOffsetMinutes = 0,
  }) =>
      tryFromIntervalsIcuJson(
        json,
        timeSecStream: timeSecStream,
        hrStream: hrStream,
        utcOffsetMinutes: utcOffsetMinutes,
      ) ??
      (throw const FormatException(
        'Intervals.icu activity without start time',
      ));

  /// Like [fromIntervalsIcuJson] but returns null when the activity has no
  /// usable start time (never fabricates a 1970 workout).
  ///
  /// `start_date` is UTC. [utcOffsetMinutes] is only used for the zone-less
  /// `start_date_local` fallback.
  static GarminWorkoutInput? tryFromIntervalsIcuJson(
    Map<String, dynamic> json, {
    List<int>? timeSecStream,
    List<num?>? hrStream,
    int utcOffsetMinutes = 0,
  }) {
    final startMs = _parseIsoOrMs(json['start_date'], assumeUtc: true) ??
        _wallClockToUtcMs(
          _parseIsoOrMs(json['start_date_local'], assumeUtc: true),
          utcOffsetMinutes,
        );
    if (startMs == null || startMs <= 0) return null;
    final rawElapsed =
        _asInt(json['elapsed_time']) ?? _asInt(json['moving_time']) ?? 0;
    final elapsedSec = rawElapsed > 0 ? rawElapsed : 0;
    final endMs = startMs + elapsedSec * 1000;

    final hrByTs = <int, double>{};
    if (timeSecStream != null &&
        hrStream != null &&
        timeSecStream.length == hrStream.length) {
      for (var i = 0; i < timeSecStream.length; i++) {
        final v = hrStream[i];
        if (v != null && v.isFinite) {
          final bpm = v.toDouble();
          if (_validHr(bpm)) {
            hrByTs[startMs + timeSecStream[i] * 1000] = bpm;
          }
        }
      }
    }
    final hrSeries = <GarminTimedValue>[
      for (final e in hrByTs.entries) GarminTimedValue(e.key, e.value),
    ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));

    final rawSport = (json['type'] ?? json['sport_type'] ?? 'other').toString().trim();
    return GarminWorkoutInput(
      id: json['id']?.toString(),
      sport: rawSport.isEmpty ? 'other' : rawSport,
      startMs: startMs,
      endMs: endMs,
      hrSeries: hrSeries,
      garminCaloriesKcal: _inRange(_asDouble(json['calories']), 0.0, 20000.0),
      distanceMeters: _inRange(_asDouble(json['distance']), 0.0, 500000.0),
      avgHr: _inRange(_asDouble(json['average_heartrate']), 25.0, 240.0),
      maxHr: _inRange(_asDouble(json['max_heartrate']), 25.0, 240.0),
    );
  }
}

/// Complete Garmin data bundle for one calendar / wake-to-wake day.
///
/// Every measurement field is nullable: partial days, older Garmin watches
/// without skin temperature, or Intervals.icu days without 2-min HR streams all
/// flow through cleanly while preserving OpenStrap's abstention contract.
class GarminDayInput {
  /// Wake-day label in `YYYY-MM-DD` format.
  final String date;

  /// Nocturnal or daily resting heart rate (bpm).
  final double? restingHr;

  /// Nocturnal HRV summary (RMSSD in ms, e.g. Garmin `hrvSummary.lastNightAvg`
  /// or Intervals.icu `hrv`).
  final double? hrvNightlyMs;

  /// Optional 5-minute overnight HRV readings from Garmin (`hrvReadings`).
  /// When [hrvNightlyMs] is absent, the adapter computes the median RMSSD over
  /// valid readings.
  final List<GarminTimedValue> hrv5MinSeries;

  /// Optional all-day heart rate samples (typically 2-min cadence from Garmin
  /// Connect `heartRateValues` or 1-min/1-Hz from `.FIT`).
  final List<GarminTimedValue> hrSeries;

  /// Nocturnal average respiration rate (breaths/min).
  final double? respRate;

  /// Nocturnal average skin temperature deviation in °C (Garmin Elevate Gen 5,
  /// e.g. `+0.3` °C vs personal watch baseline). Stored as relative signal,
  /// never presented as absolute core body temperature.
  final double? skinTempDeltaC;

  /// Optional overnight wrist skin temperature samples in °C (if available
  /// from raw monitoring `.FIT` files). Converted to centi-°C for
  /// `nightlySkinTemp(..., deviceFamily: 'garmin')`.
  final List<GarminTimedValue> skinTempSeriesC;

  /// Average nocturnal/daily SpO2 (%) as reported by Garmin (relative trend).
  final double? spo2Avg;

  /// Garmin native Sleep Score (0..100, from `dailySleepDTO.sleepScores.overall.value`),
  /// preserved transparently alongside OpenStrap's published hypnogram metrics.
  final double? garminSleepScore;

  /// Garmin's own sleep need for the night ending on this day, in minutes
  /// (`dailySleepDTO.sleepNeed.actual`, baseline adjusted for training, HRV
  /// and sleep history). Informational: OpenStrap's sleep coach computes its
  /// own need; the app shows this one when Garmin is the source.
  final double? garminSleepNeedMin;

  /// Garmin native Morning Training Readiness score (0..100, from
  /// `/metrics-service/metrics/trainingreadiness/...`), preserved alongside
  /// OpenStrap's transparent autonomic `readinessComposite`.
  final double? garminTrainingReadiness;

  /// Garmin all-day stress average (0..100, informational).
  final double? stressAvg;

  /// Garmin Body Battery min/max (0..100, informational).
  final double? bodyBatteryMin;
  final double? bodyBatteryMax;

  /// Daily step count.
  final int? steps;

  /// Garmin HRV status block (status, weekly average, baseline band,
  /// 5-min high). Null when Garmin sent none.
  final GarminHrvDetails? hrvDetails;

  /// Overnight vitals and sleep extras (respiration avg/low/high, SpO2
  /// avg/low, skin-temp deviation, sleep stress, restless moments, sleep
  /// sub-scores). Null when Garmin sent none.
  final GarminSleepDetails? sleepDetails;

  /// Daily-summary extras (Body Battery charged/drained/at wake, stress
  /// buckets, intensity minutes, floors). Null when Garmin sent none.
  final GarminDailyDetails? dailyDetails;

  /// Garmin's intraday Body Battery and stress curves (`dailyStress`),
  /// downsampled for storage. Display only: no computed metric reads it.
  /// Null when Garmin sent none.
  final GarminIntraday? intraday;

  /// Optional main sleep session for this wake day.
  final GarminSleepInput? sleep;

  /// Optional daytime naps (durations in seconds or full sessions).
  final List<GarminSleepInput> naps;

  /// Workouts completed on this day.
  final List<GarminWorkoutInput> workouts;

  /// Optional luteal-phase flag for cycle-aware `tempIllnessFlag`.
  final bool? lutealPhase;

  /// Optional user journal tags logged on this day (e.g. `{'caffeine', 'sauna'}`).
  final Set<String> journalTags;

  /// Used by sync diagnostics and persistence to count the same real days.
  bool get hasObservations =>
      restingHr != null || hrvNightlyMs != null || hrv5MinSeries.isNotEmpty ||
      hrSeries.isNotEmpty || respRate != null || skinTempDeltaC != null ||
      skinTempSeriesC.isNotEmpty || spo2Avg != null || stressAvg != null ||
      bodyBatteryMin != null || bodyBatteryMax != null ||
      garminSleepScore != null || garminTrainingReadiness != null ||
      (sleep?.effectiveSleepSec ?? 0) > 0 || naps.isNotEmpty ||
      workouts.isNotEmpty || (steps ?? 0) > 0;

  const GarminDayInput({
    required this.date,
    this.restingHr,
    this.hrvNightlyMs,
    this.hrv5MinSeries = const [],
    this.hrSeries = const [],
    this.respRate,
    this.skinTempDeltaC,
    this.skinTempSeriesC = const [],
    this.spo2Avg,
    this.garminSleepScore,
    this.garminSleepNeedMin,
    this.garminTrainingReadiness,
    this.stressAvg,
    this.bodyBatteryMin,
    this.bodyBatteryMax,
    this.steps,
    this.hrvDetails,
    this.sleepDetails,
    this.dailyDetails,
    this.intraday,
    this.sleep,
    this.naps = const [],
    this.workouts = const [],
    this.lutealPhase,
    this.journalTags = const {},
  });

  /// Parse a combined Garmin Connect JSON bundle for one day.
  ///
  /// Accepts optional sub-payloads directly as returned by Garmin Connect
  /// endpoints (e.g. via `python-garminconnect` or direct mobile HTTP):
  ///   - [summary]: `/usersummary-service/usersummary/daily/...`
  ///   - [heartRates]: `/wellness-service/wellness/dailyHeartRate/...`
  ///   - [hrv]: `/hrv-service/hrv/...`
  ///   - [sleep]: `/wellness-service/wellness/dailySleepData/...`
  ///   - [respiration]: `/wellness-service/wellness/daily/respiration/...`
  ///   - [dailyStress]: `/wellness-service/wellness/dailyStress/...`
  ///     (intraday Body Battery and stress curves, see [GarminIntraday])
  ///   - [workouts]: pre-parsed list of [GarminWorkoutInput]
  factory GarminDayInput.fromGarminConnectJson({
    required String date,
    Map<String, dynamic>? summary,
    Map<String, dynamic>? heartRates,
    Map<String, dynamic>? hrv,
    Map<String, dynamic>? sleep,
    Map<String, dynamic>? respiration,
    Map<String, dynamic>? trainingReadiness,
    Map<String, dynamic>? dailyStress,
    List<GarminWorkoutInput> workouts = const [],
    Set<String> journalTags = const {},
    bool? lutealPhase,
    bool strictNocturnalOnly = true,
  }) {
    // 1. Sleep & optional naps (`napTimeSeconds`). Parse sleep first so we
    // know whether this day actually has an overnight measurement (crucial for
    // Garmin Connect: on days without overnight wear, or at 01:00 AM before
    // bedtime, Garmin populates `restingHeartRate` and `avgWakingRespiration`
    // from daytime/awake readings that are ~5–15 bpm and ~2–6 br/min higher
    // than true nocturnal values).
    final parsedSleep =
        sleep != null ? GarminSleepInput.fromGarminConnectJson(sleep) : null;
    final sleepDto = sleep?['dailySleepDTO'] is Map<String, dynamic>
        ? sleep!['dailySleepDTO'] as Map<String, dynamic>
        : sleep;
    final hasOvernightSleep = (parsedSleep?.effectiveSleepSec ?? 0) >= 1800;
    final napSec = _asInt(sleepDto?['napTimeSeconds']);
    final naps = <GarminSleepInput>[
      if (napSec != null && napSec > 0 && napSec <= 43200)
        GarminSleepInput(totalSleepSec: napSec),
    ];

    // 2. Nocturnal resting HR: when [strictNocturnalOnly] is true (default),
    // only trust Garmin's daily `restingHeartRate` when overnight sleep was
    // actually recorded (prevents daytime/pre-sleep HR from polluting nocturnal
    // baselines).
    final rawRhr = _inRange(
      _asDouble(summary?['restingHeartRate']) ??
          _asDouble(heartRates?['restingHeartRate']),
      25.0,
      160.0,
    );
    final rhr = (!strictNocturnalOnly || hasOvernightSleep) ? rawRhr : null;

    // 3. All-day HR series (`heartRateValues`: [[tsMs, bpm], ...]), plus
    // Garmin's dedicated `sleepHeartRate` list (`[{startGMT, value}, ...]`) so
    // nights starting before midnight keep full overnight HR coverage.
    final hrByTs = <int, double>{};
    final rawSleepHr = sleep?['sleepHeartRate'];
    if (rawSleepHr is List) {
      for (final item in rawSleepHr) {
        if (item is! Map) continue;
        final ts = _parseIsoOrMs(item['startGMT'], assumeUtc: true);
        final bpm = _asDouble(item['value']);
        if (ts != null && bpm != null && _validHr(bpm)) {
          hrByTs[ts] = bpm;
        }
      }
    }
    final rawHrValues = heartRates?['heartRateValues'];
    if (rawHrValues is List) {
      for (final row in rawHrValues) {
        if (row is List && row.length >= 2) {
          final ts = _asInt(row[0]);
          final bpm = _asDouble(row[1]);
          if (ts != null && bpm != null && _validHr(bpm)) {
            hrByTs[ts] = bpm;
          }
        }
      }
    }
    final hrSeries = <GarminTimedValue>[
      for (final e in hrByTs.entries) GarminTimedValue(e.key, e.value),
    ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));

    // 4. Overnight HRV summary & 5-minute readings (deduplicated by timestamp).
    final hrvSummary = hrv?['hrvSummary'] is Map<String, dynamic>
        ? hrv!['hrvSummary'] as Map<String, dynamic>
        : hrv;
    final hrvNightly = _inRange(
      _asDouble(hrvSummary?['lastNightAvg']) ??
          _asDouble(hrvSummary?['lastNight']),
      1.0,
      350.0,
    );
    final hrvByTs = <int, double>{};
    final rawHrvReadings = hrv?['hrvReadings'];
    if (rawHrvReadings is List) {
      for (final item in rawHrvReadings) {
        if (item is! Map) continue;
        final ts = _parseIsoOrMs(item['readingTimeGMT'], assumeUtc: true) ??
            _wallClockToUtcMs(
              _parseIsoOrMs(item['readingTimeLocal'], assumeUtc: true),
              parsedSleep?.utcOffsetMinutes ?? 0,
            );
        final val = _inRange(_asDouble(item['hrvValue']), 1.0, 350.0);
        if (ts != null && val != null) {
          hrvByTs[ts] = val;
        }
      }
    }
    final hrvSeries = <GarminTimedValue>[
      for (final e in hrvByTs.entries) GarminTimedValue(e.key, e.value),
    ]..sort((a, b) => a.tsMs.compareTo(b.tsMs));

    // 5. Nocturnal respiration: when [strictNocturnalOnly] is true (default),
    // never fall back to daytime `avgWakingRespirationValue`.
    final resp = _inRange(
      _asDouble(sleepDto?['averageRespirationValue']) ??
          _asDouble(respiration?['avgSleepRespirationValue']) ??
          (!strictNocturnalOnly
              ? _asDouble(summary?['avgWakingRespirationValue'])
              : null),
      4.0,
      60.0,
    );

    // 6. Skin temperature deviation (Elevate Gen 5, in °C).
    final skinTempDeltaC = _inRange(
      _asDouble(sleepDto?['avgSkinTempDeviationC']) ??
          _asDouble(summary?['avgSkinTempDeviationC']),
      -5.0,
      5.0,
    );

    // 7. SpO2, Garmin native Sleep Score & Training Readiness, Stress, Body Battery, Steps.
    // With [strictNocturnalOnly] (default) only the sleep value counts: the
    // daily summary's `averageSpo2` may include daytime readings and would mix
    // day and night values in the Körper-Check SpO2 baseline.
    final spo2 = _inRange(
      _asDouble(sleepDto?['averageSpO2Value']) ??
          (!strictNocturnalOnly ? _asDouble(summary?['averageSpo2']) : null),
      50.0,
      100.0,
    );
    final sleepScoresMap = sleepDto?['sleepScores'] is Map
        ? sleepDto!['sleepScores'] as Map
        : null;
    final overallSleepMap = sleepScoresMap?['overall'] is Map
        ? sleepScoresMap!['overall'] as Map
        : null;
    final garminSleepScore =
        _inRange(_asDouble(overallSleepMap?['value']), 0.0, 100.0);
    final sleepNeedMap = sleepDto?['sleepNeed'] is Map
        ? sleepDto!['sleepNeed'] as Map
        : null;
    // 4 h…14 h: anything outside is a placeholder, not a recommendation.
    final garminSleepNeed =
        _inRange(_asDouble(sleepNeedMap?['actual']), 240.0, 840.0);
    final garminTr = _inRange(_asDouble(trainingReadiness?['score']), 0.0, 100.0);
    final stress = _inRange(_asDouble(summary?['averageStressLevel']), 0.0, 100.0);
    final bbMin =
        _inRange(_asDouble(summary?['bodyBatteryLowestValue']), 0.0, 100.0);
    final bbMax =
        _inRange(_asDouble(summary?['bodyBatteryHighestValue']), 0.0, 100.0);
    final rawSteps = _asInt(summary?['totalSteps']);
    final steps =
        (rawSteps != null && rawSteps >= 0 && rawSteps <= 250000) ? rawSteps : null;

    return GarminDayInput(
      date: date,
      restingHr: rhr,
      hrvNightlyMs: hrvNightly,
      hrv5MinSeries: hrvSeries,
      hrSeries: hrSeries,
      respRate: resp,
      skinTempDeltaC: skinTempDeltaC,
      spo2Avg: spo2,
      garminSleepScore: garminSleepScore,
      garminSleepNeedMin: garminSleepNeed,
      garminTrainingReadiness: garminTr,
      stressAvg: stress,
      bodyBatteryMin: bbMin,
      bodyBatteryMax: bbMax,
      steps: steps,
      hrvDetails: GarminHrvDetails.fromGarminJson(hrv),
      sleepDetails: GarminSleepDetails.fromGarminJson(sleep),
      dailyDetails: GarminDailyDetails.fromGarminJson(summary),
      intraday: GarminIntraday.fromGarminDailyStressJson(
        dailyStress,
        expectedDate: date,
      ),
      sleep: parsedSleep,
      naps: naps,
      workouts: workouts,
      lutealPhase: lutealPhase,
      journalTags: journalTags,
    );
  }

  /// Parse a daily wellness object from the Intervals.icu API
  /// (`GET /api/v1/athlete/{id}/wellness/{date}`), which receives official
  /// Garmin Connect Health + Activity syncs.
  factory GarminDayInput.fromIntervalsIcuJson(
    Map<String, dynamic> json, {
    List<GarminWorkoutInput> workouts = const [],
    Set<String> journalTags = const {},
    bool? lutealPhase,
    bool strictNocturnalOnly = true,
  }) {
    final date = (json['id'] ?? json['date'] ?? '').toString();
    final sleepSecs = _asInt(json['sleepSecs']);
    final hasOvernightSleep = sleepSecs != null && sleepSecs >= 1800;
    final sleep = (sleepSecs != null && sleepSecs > 0)
        ? GarminSleepInput(totalSleepSec: sleepSecs)
        : null;

    final rawRhr = _inRange(_asDouble(json['restingHR']), 25.0, 160.0);
    final rhr = (!strictNocturnalOnly || hasOvernightSleep) ? rawRhr : null;
    final hrv = _inRange(_asDouble(json['hrv']), 1.0, 350.0);
    final rawResp = _inRange(_asDouble(json['respiration']), 4.0, 60.0);
    final resp = (!strictNocturnalOnly || hasOvernightSleep) ? rawResp : null;
    final spo2 = _inRange(_asDouble(json['spO2']), 50.0, 100.0);
    final rawSteps = _asInt(json['steps']);
    final steps =
        (rawSteps != null && rawSteps >= 0 && rawSteps <= 250000) ? rawSteps : null;
    final stress = _inRange(_asDouble(json['stress']), 0.0, 100.0);

    return GarminDayInput(
      date: date,
      restingHr: rhr,
      hrvNightlyMs: hrv,
      respRate: resp,
      spo2Avg: spo2,
      stressAvg: stress,
      steps: steps,
      sleep: sleep,
      workouts: workouts,
      lutealPhase: lutealPhase,
      journalTags: journalTags,
    );
  }
}

/// User physiological profile used for TRIMP, HR zones, and calorie estimation.
class GarminProfile {
  final Sex sex;

  /// Explicit max HR (bpm). When null, Tanaka (208 − 0.7 × age) is used if
  /// [age] is provided; otherwise max-HR-dependent metrics honestly abstain.
  final double? maxHr;
  final double? age;
  final double? weightKg;
  final double? heightCm;

  /// Optional explicit baseline sleep need in minutes (used for coaching when
  /// unconstrained free-night baseline is not yet established).
  final double? baselineSleepNeedMin;

  const GarminProfile({
    required this.sex,
    this.maxHr,
    this.age,
    this.weightKg,
    this.heightCm,
    this.baselineSleepNeedMin,
  });

  /// Effective HRmax: explicit [maxHr], or Tanaka(age) when [age] is set.
  double? get effectiveMaxHr {
    if (maxHr != null && maxHr!.isFinite && maxHr! > 0) return maxHr;
    if (age != null && age!.isFinite && age! > 0) {
      return 208.0 - 0.7 * age!;
    }
    return null;
  }

  /// Build a [WorkoutUserProfile] for OpenStrap's Keytel calorie estimator when
  /// weight, height, and age are available.
  WorkoutUserProfile? toWorkoutUserProfile() {
    if (weightKg == null || heightCm == null || age == null) return null;
    if (weightKg! <= 0 || heightCm! <= 0 || age! <= 0) return null;
    return WorkoutUserProfile(
      weightKg: weightKg!,
      heightCm: heightCm!,
      age: age!,
      sex: sex == Sex.female ? 'female' : 'male',
    );
  }
}

bool _validHr(double bpm) => bpm.isFinite && bpm >= 25.0 && bpm <= 240.0;

double? _inRange(double? v, double min, double max) =>
    (v != null && v.isFinite && v >= min && v <= max) ? v : null;

int? _nonNegInt(int? v) => (v != null && v >= 0) ? v : null;

double? _asDouble(Object? v) {
  if (v is num) {
    final d = v.toDouble();
    return d.isFinite ? d : null;
  }
  if (v is String) {
    final d = double.tryParse(v.trim());
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.isFinite ? v.round() : null;
  if (v is String) {
    final s = v.trim();
    final direct = int.tryParse(s);
    if (direct != null) return direct;
    final asDouble = double.tryParse(s);
    return (asDouble != null && asDouble.isFinite) ? asDouble.round() : null;
  }
  return null;
}

/// Converts a local wall-clock instant (parsed as if it were UTC) to real UTC
/// epoch ms with a known offset. Host-independent by construction.
int? _wallClockToUtcMs(int? wallClockMs, int utcOffsetMinutes) =>
    wallClockMs == null ? null : wallClockMs - utcOffsetMinutes * 60000;

int? _parseIsoOrMs(Object? v, {bool assumeUtc = false}) {
  if (v == null) return null;
  if (v is num) {
    if (!v.isFinite) return null;
    final n = v.round();
    // Heuristic: values < 10^11 are Unix seconds, otherwise milliseconds.
    return n < 100000000000 ? n * 1000 : n;
  }
  if (v is String) {
    final s = v.trim();
    final asInt = int.tryParse(s);
    if (asInt != null) {
      return asInt < 100000000000 ? asInt * 1000 : asInt;
    }
    // Garmin GMT fields omit the 'Z' suffix (e.g. "2026-11-22T00:22:11.0").
    // Without appending 'Z' first, Dart parses timezone-less ISO strings in
    // the host's local timezone and shifts GMT timestamps by the local offset.
    final hasTz = RegExp(r'(Z|[+-]\d{2}:?\d{2})$', caseSensitive: false)
        .hasMatch(s);
    final candidate = (assumeUtc && !hasTz) ? '${s}Z' : s;
    final dt = DateTime.tryParse(candidate) ?? DateTime.tryParse('${s}Z');
    return dt?.millisecondsSinceEpoch;
  }
  return null;
}
