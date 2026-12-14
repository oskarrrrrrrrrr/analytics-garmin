// Everything the MCP tools do, independent of the MCP transport:
// sync, incremental evaluation, and compact read-only views.

import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart' show Sex, median;

import '../garmin/connect_client.dart';
import '../store/day_record.dart';
import '../store/gdpr_import.dart';
import '../store/health_store.dart';
import 'koerper_hook.dart';
import 'metrics.dart';

class HealthServiceException implements Exception {
  final String message;
  const HealthServiceException(this.message);
  @override
  String toString() => message;
}

/// Optional personal settings from ~/.config/health-mcp/profile.json:
/// `{"sex": "male", "age": 35, "max_hr": 190, "weight_kg": 75,
///   "height_cm": 180, "sleep_need_min": 480}`. Anything missing falls back
/// to what Garmin's profile reports.
class ProfileOverrides {
  final Map<String, Object?> values;
  const ProfileOverrides([this.values = const {}]);
  double? num_(String k) => (values[k] is num) ? (values[k] as num).toDouble() : null;
  String? str(String k) => values[k]?.toString();
}

class HealthService {
  final HealthStore store;
  final GarminSource? source;
  final KoerperCheckEngine? koerper;
  final ProfileOverrides overrides;
  final DateTime Function() _now;

  /// Days evaluated before the first changed day so baselines (28 d) and the
  /// training load (42 d) are warmed up.
  final int warmupDays;

  /// `get_today` syncs first when the last sync is older than this
  /// (null: never).
  final Duration? autoSyncAfter;

  /// Minimum time between two Garmin sync attempts unless forced.
  final Duration minSyncInterval;

  /// Hard floor between two sync attempts (successful or not) that even
  /// `force` cannot undercut: a full sync is hundreds of Garmin requests.
  final Duration minForcedSyncInterval;

  /// Most days one forced sync triggered over MCP may re-fetch.
  static const mcpForcedSyncMaxDays = 14;

  /// Run the analytics in a background isolate (off in tests for speed of
  /// debugging; results are identical).
  final bool useIsolate;

  HealthService({
    required this.store,
    this.source,
    this.koerper,
    this.overrides = const ProfileOverrides(),
    DateTime Function()? clock,
    this.warmupDays = 60,
    this.autoSyncAfter = const Duration(minutes: 60),
    this.minSyncInterval = const Duration(minutes: 30),
    this.minForcedSyncInterval = const Duration(minutes: 10),
    this.useIsolate = true,
  }) : _now = clock ?? DateTime.now;

  Future<Map<String, Object?>>? _syncInFlight;
  Future<void>? _evalInFlight;

  String today() => formatDate(_now());

  String _shift(String date, int days) => formatDate(
      DateTime.parse('${date}T00:00:00Z').add(Duration(days: days)));

  // =========================================================================
  // Profile

  GarminProfile profile() {
    final meta = (store.state()['profile'] as Map?) ?? const {};
    final sexStr = (overrides.str('sex') ?? meta['gender']?.toString() ?? '').toLowerCase();
    double? m(String k) => meta[k] is num ? (meta[k] as num).toDouble() : null;
    return GarminProfile(
      sex: sexStr == 'female' ? Sex.female : Sex.male,
      age: overrides.num_('age') ?? m('age_years'),
      maxHr: overrides.num_('max_hr'),
      weightKg: overrides.num_('weight_kg') ?? m('weight_kg'),
      heightCm: overrides.num_('height_cm') ?? m('height_cm'),
      baselineSleepNeedMin: overrides.num_('sleep_need_min'),
    );
  }

  // =========================================================================
  // Sync

  /// Pull recent days from Garmin Connect into the cache.
  ///
  /// Without [days]: from two days before the newest cached day (Garmin
  /// finalises sleep and HRV late), or the last 30 days on an empty cache.
  /// Capped at 90 days per call, and at [mcpForcedSyncMaxDays] for a forced
  /// sync requested over MCP ([fromMcp]). Attempts are spaced at least
  /// [minSyncInterval] apart, or [minForcedSyncInterval] with [force].
  Future<Map<String, Object?>> sync({int? days, bool force = false, bool fromMcp = false}) =>
      _syncInFlight ??= _doSync(days: days, force: force, fromMcp: fromMcp)
          .whenComplete(() => _syncInFlight = null);

  Future<Map<String, Object?>> _doSync(
      {int? days, required bool force, required bool fromMcp}) async {
    final src = source;
    if (src == null || !src.signedIn) {
      throw const HealthServiceException(
          'No Garmin login. Run `health_mcp import-tokens <file>` or '
          '`health_mcp login` on the machine running the server, or import a '
          'GDPR export with `health_mcp import-gdpr <zip>`.');
    }
    final st = store.state();
    // Failed attempts count too, so a failing sync is not retried in a loop.
    final last = (st['last_sync_attempt_ms'] as num?)?.toInt() ??
        (st['last_sync_ms'] as num?)?.toInt();
    final nowMs = _now().millisecondsSinceEpoch;
    final guard = force ? minForcedSyncInterval : minSyncInterval;
    if (last != null && nowMs - last < guard.inMilliseconds) {
      final ago = ((nowMs - last) / 1000).round();
      final wait = ((guard.inMilliseconds - (nowMs - last)) / 1000).ceil();
      return {
        'skipped': true,
        'reason': force
            ? 'last sync attempt ${ago}s ago; Garmin is not asked more than once '
                'every ${minForcedSyncInterval.inMinutes} min, even with force. '
                'Try again in ${wait}s.'
            : 'last sync attempt ${ago}s ago; pass force=true to sync again after '
                '${minForcedSyncInterval.inMinutes} min.',
        'last_sync': _iso(last),
      };
    }
    store.updateState((s) => s['last_sync_attempt_ms'] = nowMs);

    final end = today();
    final maxDays = force && fromMcp ? mcpForcedSyncMaxDays : 90;
    String start;
    if (days != null) {
      start = _shift(end, -(days.clamp(1, maxDays) - 1));
    } else {
      final cached = store.dates();
      final newest = cached.isEmpty ? null : cached.last;
      start = newest == null ? _shift(end, -29) : _shift(newest, -2);
      final floor = _shift(end, -(maxDays - 1));
      if (start.compareTo(floor) < 0) start = floor;
      if (start.compareTo(end) > 0) start = _shift(end, -2);
    }

    // Workouts that already have their HR stream cached are not re-downloaded.
    final cachedRange = store.range(from: start, to: end);
    final cachedWorkouts = <String, GarminWorkoutInput>{
      for (final r in cachedRange)
        for (final w in r.input.workouts)
          if (w.id != null && w.hrSeries.isNotEmpty) w.id!: w,
    };

    final GarminFetchResult res;
    try {
      res = await src.fetchRange(start, end, skipActivityIds: cachedWorkouts.keys.toSet());
    } catch (e) {
      store.updateState((s) => s['last_sync_error'] = {
            'at': _iso(nowMs),
            'message': GarminConnectClient.redactSensitive(e.toString()),
          });
      rethrow;
    }

    final merged = [
      for (final r in res.days) _keepCachedWorkoutHr(r, cachedWorkouts),
    ];
    store.putDays(merged);
    store.updateState((s) {
      s['last_sync_ms'] = nowMs;
      s.remove('last_sync_error');
      s['last_sync_diagnostics'] = res.diagnostics.toJson();
      s['profile'] = {
        if (res.meta.gender != null) 'gender': res.meta.gender,
        if (res.meta.ageYears != null) 'age_years': res.meta.ageYears,
        if (res.meta.weightKg != null) 'weight_kg': res.meta.weightKg,
        if (res.meta.heightCm != null) 'height_cm': res.meta.heightCm,
        if (res.meta.watchModel != null) 'watch_model': res.meta.watchModel,
      };
    });
    await ensureEvaluated();
    return compact({
      'synced': true,
      'from': start,
      'to': end,
      'days_written': merged.length,
      'sleep_days': res.diagnostics.sleepDays,
      'hrv_days': res.diagnostics.hrvDays,
      'workouts': res.diagnostics.workoutsFetched,
      'partial_errors': res.diagnostics.partialErrors.length,
      'watch': res.meta.watchModel,
    });
  }

  DayRecord _keepCachedWorkoutHr(DayRecord r, Map<String, GarminWorkoutInput> cached) {
    if (!r.input.workouts.any((w) => w.hrSeries.isEmpty && cached.containsKey(w.id))) {
      return r;
    }
    final i = r.input;
    final workouts = [
      for (final w in i.workouts)
        if (w.hrSeries.isEmpty && cached.containsKey(w.id)) cached[w.id]! else w,
    ];
    final j = dayInputToJson(i)..['workouts'] = [for (final w in workouts) workoutToJson(w)];
    return DayRecord(
      input: dayInputFromJson(j),
      extras: r.extras,
      source: r.source,
      fetchedAtMs: r.fetchedAtMs,
    );
  }

  /// Import a Garmin GDPR export. Days already in the cache are kept unless
  /// [overwrite] (Connect data is richer than the export).
  Future<Map<String, Object?>> importGdpr(String zipPath, {bool overwrite = false}) async {
    final GdprImportResult res;
    try {
      res = useIsolate
          ? await Isolate.run(() => importGdprZip(zipPath))
          : importGdprZip(zipPath);
    } on GdprImportLimitException catch (e) {
      throw HealthServiceException(e.message);
    }
    final existing = store.dates().toSet();
    final fresh = [
      for (final d in res.days)
        if (overwrite || !existing.contains(d.date)) d,
    ];
    store.putDays(fresh);
    await ensureEvaluated();
    return compact({
      'days_in_export': res.days.length,
      'days_written': fresh.length,
      'days_kept_from_cache': res.days.length - fresh.length,
      'from': res.days.isEmpty ? null : res.days.first.date,
      'to': res.days.isEmpty ? null : res.days.last.date,
      'files_parsed': res.filesParsed,
      'files_skipped': res.filesSkipped,
    });
  }

  // =========================================================================
  // Evaluation

  /// Bring the stored evaluations up to date with the stored days.
  Future<void> ensureEvaluated() =>
      _evalInFlight ??= _doEvaluate().whenComplete(() => _evalInFlight = null);

  Future<void> _doEvaluate() async {
    final dates = store.dates();
    if (dates.isEmpty) return;
    var dirty = store.dirtyFrom;
    // Days without a stored evaluation (e.g. a cache written by an older
    // version) are dirty too.
    for (final d in dates) {
      if (dirty != null && d.compareTo(dirty) >= 0) break;
      if (store.evaluation(d) == null) {
        dirty = d;
        break;
      }
    }
    if (dirty == null) return;
    final from = _shift(dirty, -warmupDays);
    final inputs = [for (final r in store.range(from: from)) r.input];
    final prof = profile();
    final firstDirty = dirty;
    final out = useIsolate
        ? await Isolate.run(() => _evaluate(inputs, prof, firstDirty))
        : _evaluate(inputs, prof, firstDirty);
    store.putEvaluations(out.days);
    store.updateState((s) {
      s['long_term'] = out.longTerm;
      s['evaluated_at_ms'] = _now().millisecondsSinceEpoch;
      // Only clear when nothing older became dirty meanwhile.
      if (s['dirty_from'] == firstDirty) s.remove('dirty_from');
    });
  }

  // =========================================================================
  // Views

  Map<String, Object?> status() {
    final st = store.state();
    final dates = store.dates();
    final last = (st['last_sync_ms'] as num?)?.toInt();
    return compact({
      'garmin_signed_in': source?.signedIn ?? false,
      'days_cached': dates.length,
      'first_day': dates.isEmpty ? null : dates.first,
      'last_day': dates.isEmpty ? null : dates.last,
      'last_sync': last == null ? null : _iso(last),
      'last_sync_error': st['last_sync_error'],
      'evaluation_pending_from': st['dirty_from'],
      'watch': (st['profile'] as Map?)?['watch_model'],
      'koerper_check_engine': koerper?.name ?? 'not available',
    });
  }

  /// Newest cached date on or before [onOrBefore] (default today).
  String? _latestDate([String? onOrBefore]) {
    final limit = onOrBefore ?? today();
    final dates = store.dates();
    for (var i = dates.length - 1; i >= 0; i--) {
      if (dates[i].compareTo(limit) <= 0) return dates[i];
    }
    return null;
  }

  Future<Map<String, Object?>> getToday() async {
    Object? syncNote;
    final st = store.state();
    final last = (st['last_sync_ms'] as num?)?.toInt();
    final after = autoSyncAfter;
    if (after != null &&
        (source?.signedIn ?? false) &&
        (last == null || _now().millisecondsSinceEpoch - last > after.inMilliseconds)) {
      try {
        final r = await sync();
        syncNote = r['synced'] == true ? 'auto-synced' : null;
      } catch (e) {
        syncNote = {'auto_sync_failed': e.toString()};
      }
    }
    await ensureEvaluated();
    final date = _latestDate();
    if (date == null) {
      return compact({
        'error': 'No data cached yet.',
        'hint': 'Call sync_now or import a GDPR export.',
        'sync': syncNote,
        ...status(),
      });
    }
    final rec = store.day(date);
    final ev = store.evaluation(date);
    final t = today();
    final lastSync = (store.state()['last_sync_ms'] as num?)?.toInt();
    return compact({
      'date': date,
      if (date != t) 'note': 'No data for $t yet; showing the newest day.',
      'last_sync': lastSync == null ? null : _iso(lastSync),
      'sync': syncNote,
      ..._dayCore(rec, ev),
      'koerper_check': _koerperLight(date),
    });
  }

  Future<Map<String, Object?>> getDay(String date) async {
    if (!isIsoDate(date)) throw HealthServiceException('date must be YYYY-MM-DD, got "$date"');
    await ensureEvaluated();
    final rec = store.day(date);
    if (rec == null) {
      return {'date': date, 'error': 'No data for this day in the cache.'};
    }
    final ev = store.evaluation(date);
    return compact({
      'date': date,
      'source': rec.source,
      ..._dayCore(rec, ev),
      'heart': compact({
        'nocturnal_rhr_bpm': rnd(field(ev, 'nocturnal_rhr', 'low30_mean_bpm')),
        'hr_dip_pct': rnd(field(ev, 'hr_dip', 'dip_pct')),
        'hr_dip_band': text(ev, 'hr_dip', 'band'),
        'hr_min': rnd(extra(rec, 'hr_min'), 0),
        'hr_max': rnd(extra(rec, 'hr_max'), 0),
        'waking_hr_coverage_pct': rnd(((ev?['waking_hr_coverage'] as num?) ?? 0) * 100, 0),
      }),
      'hrv_readiness': compact({
        'ln_rmssd': rnd(field(ev, 'readiness_ln_rmssd', 'ln_rmssd_today'), 2),
        'band': text(ev, 'readiness_ln_rmssd', 'band'),
        'z': rnd(field(ev, 'readiness_ln_rmssd', 'z'), 2),
      }),
      'percentiles_of_you': _percentiles(ev),
      'activity': compact({
        'steps': rec.input.steps,
        'kcal_total': rnd(extra(rec, 'kcal_total'), 0),
        'kcal_active': rnd(extra(rec, 'kcal_active'), 0),
        'distance_km': rnd((extra(rec, 'distance_m') ?? double.nan) / 1000, 1),
        'intensity_min_moderate': rnd(extra(rec, 'intensity_min_moderate'), 0),
        'intensity_min_vigorous': rnd(extra(rec, 'intensity_min_vigorous'), 0),
      }),
      'workouts': [for (final w in _workoutsOf(rec, ev)) w],
      'koerper_check': _koerperLight(date),
    });
  }

  Map<String, Object?> _dayCore(DayRecord? rec, Map<String, dynamic>? ev) {
    final i = rec?.input;
    final drivers = (ev?['readiness'] is Map ? (ev!['readiness'] as Map)['drivers'] : null);
    return compact({
      'recovery': compact({
        'score': rnd(field(ev, 'readiness', 'score'), 0),
        'confidence': rnd(confidence(ev, 'readiness'), 2),
        'drivers': drivers is List
            ? [
                for (final d in drivers.take(4))
                  if (d is Map) '${d['label']} ${(d['contribution'] as num) >= 0 ? '+' : ''}${(d['contribution'] as num).toStringAsFixed(1)}',
              ]
            : null,
        'calibration': _readinessCalibration(ev),
        'garmin_training_readiness': rnd(i?.garminTrainingReadiness, 0),
        'garmin_training_readiness_level': extraText(rec, 'training_readiness_level'),
      }),
      'sleep': _sleepCore(rec, ev),
      'strain': compact({
        'score': rnd(scalar(ev, 'strain_score'), 1),
        'trimp': rnd(scalar(ev, 'daily_trimp'), 0),
        'target': ev?['strain_target'] is Map && (ev!['strain_target'] as Map)['value'] is Map
            ? compact({
                'band': text(ev, 'strain_target', 'band'),
                'min': rnd(field(ev, 'strain_target', 'target_min'), 1),
                'max': rnd(field(ev, 'strain_target', 'target_max'), 1),
              })
            : null,
        'load_ctl': rnd(field(ev, 'training_load', 'ctl'), 0),
        'load_atl': rnd(field(ev, 'training_load', 'atl'), 0),
        'form_tsb': rnd(field(ev, 'training_load', 'tsb'), 0),
      }),
      'body_battery': compact({
        'now': rnd(extra(rec, 'body_battery_now'), 0),
        'at_wake': rnd(extra(rec, 'body_battery_at_wake'), 0),
        'high': rnd(i?.bodyBatteryMax, 0),
        'low': rnd(i?.bodyBatteryMin, 0),
        'charged': rnd(extra(rec, 'body_battery_charged'), 0),
        'drained': rnd(extra(rec, 'body_battery_drained'), 0),
        'sleep_charge': rnd(extra(rec, 'sleep_body_battery_change'), 0),
      }),
      'stress': compact({
        'avg': rnd(i?.stressAvg, 0),
        'max': rnd(extra(rec, 'stress_max'), 0),
        'qualifier': extraText(rec, 'stress_qualifier'),
        'sleep_avg': rnd(extra(rec, 'sleep_stress_avg'), 0),
      }),
      'hrv': compact({
        'last_night_ms': rnd(i?.hrvNightlyMs ?? (ev?['rmssd'] as num?), 0),
        'status': extraText(rec, 'hrv_status'),
        'weekly_avg_ms': rnd(extra(rec, 'hrv_weekly_avg_ms'), 0),
        'garmin_baseline_ms': extra(rec, 'hrv_baseline_low_ms') == null
            ? null
            : '${rnd(extra(rec, 'hrv_baseline_low_ms'), 0)}-${rnd(extra(rec, 'hrv_baseline_high_ms'), 0)}',
      }),
      'vitals': compact({
        'rhr_bpm': rnd((ev?['rhr'] as num?) ?? i?.restingHr, 0),
        'resp_rate': rnd(i?.respRate, 1),
        'spo2_pct': rnd(i?.spo2Avg, 0),
        'skin_temp_delta_c': rnd(i?.skinTempDeltaC, 2),
      }),
      'flags': _flags(ev),
    });
  }

  Object? _readinessCalibration(Map<String, dynamic>? ev) {
    final r = ev?['readiness'];
    final v = r is Map ? r['value'] : null;
    final c = v is Map ? v['calibration'] : null;
    return c is Map ? c['status'] : null;
  }

  Map<String, Object?> _sleepCore(DayRecord? rec, Map<String, dynamic>? ev) {
    final s = rec?.input.sleep;
    return compact({
      'hours': rnd(trendMetrics['sleep_hours']!.read(rec, ev), 2),
      'start': _clock(s?.startMs, s?.utcOffsetMinutes),
      'end': _clock(s?.endMs, s?.utcOffsetMinutes),
      'efficiency_pct': rnd(trendMetrics['sleep_efficiency']!.read(rec, ev), 0),
      'deep_min': rnd(field(ev, 'sleep', 'deep_min'), 0),
      'rem_min': rnd(field(ev, 'sleep', 'rem_min'), 0),
      'light_min': rnd(field(ev, 'sleep', 'light_min'), 0),
      'awake_min': rnd((field(ev, 'sleep', 'waso_s') ?? double.nan) / 60, 0),
      'need_h': rnd((field(ev, 'sleep_need', 'need_sec') ?? double.nan) / 3600, 1),
      'performance_pct': rnd(field(ev, 'sleep_performance', 'pct'), 0),
      'garmin_score': rnd(rec?.input.garminSleepScore, 0),
      'garmin_quality': extraText(rec, 'sleep_score_qualifier'),
      'nap_min': rec == null || rec.input.naps.isEmpty
          ? null
          : rnd(rec.input.naps.fold<int>(0, (a, n) => a + (n.effectiveSleepSec ?? 0)) / 60, 0),
    });
  }

  Map<String, Object?> _flags(Map<String, dynamic>? ev) {
    final ill = ev?['illness'] as Map?;
    final an = ev?['anomaly'] as Map?;
    final tmp = ev?['temp_illness'] as Map?;
    return compact({
      'illness_rhr_cusum': ill?['state'],
      'anomaly': an?['flagged'] == true ? 'flagged' : null,
      'anomaly_drivers': an?['flagged'] == true && an?['drivers'] is List
          ? [for (final d in (an!['drivers'] as List).take(3)) (d as Map)['label']]
          : null,
      'skin_temp': tmp?['flag'] != null && tmp!['flag'] != 'normal' && tmp['flag'] != 'none'
          ? tmp['flag']
          : null,
    });
  }

  Map<String, Object?> _percentiles(Map<String, dynamic>? ev) {
    final p = ev?['percentiles'] as Map?;
    if (p == null) return const {};
    return compact({
      for (final k in const ['hrv', 'rhr', 'sleep_hours', 'strain'])
        if (p[k] is Map && (p[k] as Map)['value'] is Map)
          k: (((p[k] as Map)['value'] as Map)['label']),
    });
  }

  List<Map<String, Object?>> _workoutsOf(DayRecord? rec, Map<String, dynamic>? ev) {
    final evals = (ev?['workouts'] as List?) ?? const [];
    final byId = {for (final w in evals) if (w is Map && w['id'] != null) w['id']: w};
    return [
      for (final w in rec?.input.workouts ?? const <GarminWorkoutInput>[])
        _workoutView(w, byId[w.id]),
    ];
  }

  Map<String, Object?> _workoutView(GarminWorkoutInput w, Map? e) {
    final trimp = e?['trimp'] is Map ? (e!['trimp'] as Map)['value'] : null;
    final hrr = e?['hr_recovery'] is Map ? (e!['hr_recovery'] as Map)['value'] : null;
    return compact({
      'id': w.id,
      'sport': w.sport,
      'start': _localStamp(w.startMs),
      'duration_min': rnd((w.endMs - w.startMs) / 60000, 0),
      'distance_km': rnd((w.distanceMeters ?? double.nan) / 1000, 2),
      'avg_hr': rnd(w.avgHr, 0),
      'max_hr': rnd(w.maxHr, 0),
      'kcal_garmin': rnd(w.garminCaloriesKcal, 0),
      'trimp': trimp is num ? rnd(trimp, 0) : null,
      'zone_min': e?['zone_minutes'],
      'hr_recovery_60s_drop_bpm': hrr is Map && hrr['drop_bpm'] is num ? rnd(hrr['drop_bpm'] as num, 0) : null,
    });
  }

  Future<Map<String, Object?>> getSleep(int days) async {
    days = days.clamp(1, 90);
    await ensureEvaluated();
    final end = _latestDate();
    if (end == null) return {'error': 'No data cached yet.'};
    final from = _shift(end, -(days - 1));
    final nights = <Map<String, Object?>>[];
    final hours = <double>[];
    final perf = <double>[];
    for (final r in store.range(from: from, to: end)) {
      final ev = store.evaluation(r.date);
      final core = _sleepCore(r, ev);
      if (core.isEmpty) continue;
      final h = trendMetrics['sleep_hours']!.read(r, ev);
      if (h != null) hours.add(h);
      final p = field(ev, 'sleep_performance', 'pct');
      if (p != null) perf.add(p);
      nights.add({
        'date': r.date,
        ...core,
        if (r.input.respRate != null) 'resp_rate': rnd(r.input.respRate, 1),
        if (r.input.hrvNightlyMs != null) 'hrv_ms': rnd(r.input.hrvNightlyMs, 0),
      });
    }
    final lt = store.state()['long_term'] as Map?;
    return compact({
      'from': from,
      'to': end,
      'nights': nights.length,
      'avg_hours': hours.isEmpty ? null : rnd(hours.reduce((a, b) => a + b) / hours.length, 2),
      'avg_performance_pct': perf.isEmpty ? null : rnd(perf.reduce((a, b) => a + b) / perf.length, 0),
      'long_term': lt,
      'by_night': nights,
    });
  }

  Future<Map<String, Object?>> getWorkouts(int days) async {
    days = days.clamp(1, 365);
    await ensureEvaluated();
    final end = _latestDate() ?? today();
    final from = _shift(end, -(days - 1));
    final list = <Map<String, Object?>>[];
    final bySport = <String, int>{};
    var totalMin = 0.0;
    var totalTrimp = 0.0;
    for (final r in store.range(from: from, to: end)) {
      final ws = _workoutsOf(r, store.evaluation(r.date));
      for (final w in ws) {
        list.add({'date': r.date, ...w});
        bySport.update(w['sport'] as String, (n) => n + 1, ifAbsent: () => 1);
        totalMin += (w['duration_min'] as num?)?.toDouble() ?? 0;
        totalTrimp += (w['trimp'] as num?)?.toDouble() ?? 0;
      }
    }
    return compact({
      'from': from,
      'to': end,
      'count': list.length,
      'total_hours': rnd(totalMin / 60, 1),
      'total_trimp': rnd(totalTrimp, 0),
      'by_sport': bySport,
      'workouts': list.reversed.toList(),
    });
  }

  Future<Map<String, Object?>> getTrend(String metric, int days) async {
    final def = trendMetrics[metric];
    if (def == null) {
      throw HealthServiceException(
          'Unknown metric "$metric". Known: ${trendMetrics.keys.join(', ')}');
    }
    days = days.clamp(2, 730);
    await ensureEvaluated();
    final end = _latestDate();
    if (end == null) return {'metric': metric, 'error': 'No data cached yet.'};
    final from = _shift(end, -(days - 1));
    final points = <(String, double)>[];
    for (final r in store.range(from: from, to: end)) {
      final v = def.read(r, store.evaluation(r.date));
      if (v != null && v.isFinite) points.add((r.date, v));
    }
    final vals = [for (final p in points) p.$2];
    final digits = vals.isNotEmpty && vals.every((v) => v.abs() >= 100) ? 0 : 1;
    Map<String, Object?>? stats;
    if (vals.isNotEmpty) {
      final start = DateTime.parse('${from}T00:00:00Z');
      final xs = [
        for (final p in points)
          DateTime.parse('${p.$1}T00:00:00Z').difference(start).inDays.toDouble(),
      ];
      final slope = _olsSlope(xs, vals);
      final last7 = [for (final p in points) if (p.$1.compareTo(_shift(end, -6)) >= 0) p.$2];
      final before = [for (final p in points) if (p.$1.compareTo(_shift(end, -6)) < 0) p.$2];
      stats = compact({
        'n': vals.length,
        'mean': rnd(vals.reduce((a, b) => a + b) / vals.length, digits + 1),
        'median': rnd(median(vals), digits + 1),
        'min': rnd(vals.reduce(math.min), digits),
        'max': rnd(vals.reduce(math.max), digits),
        'latest': rnd(vals.last, digits),
        'latest_date': points.last.$1,
        'last7_mean': last7.isEmpty ? null : rnd(last7.reduce((a, b) => a + b) / last7.length, digits + 1),
        'before_last7_mean': before.isEmpty ? null : rnd(before.reduce((a, b) => a + b) / before.length, digits + 1),
        'slope_per_week': slope == null ? null : rnd(slope * 7, digits + 2),
      });
    }
    // Daily points up to ~2 months, weekly means beyond that.
    Object series;
    if (days <= 62) {
      series = [for (final p in points) [p.$1, rnd(p.$2, digits)]];
    } else {
      final weeks = <String, List<double>>{};
      for (final p in points) {
        final d = DateTime.parse('${p.$1}T00:00:00Z');
        final monday = formatDate(d.subtract(Duration(days: d.weekday - 1)));
        (weeks[monday] ??= []).add(p.$2);
      }
      series = [
        for (final e in weeks.entries)
          [e.key, rnd(e.value.reduce((a, b) => a + b) / e.value.length, digits), e.value.length],
      ];
    }
    return compact({
      'metric': metric,
      'unit': def.unit,
      'description': def.description,
      'from': from,
      'to': end,
      'stats': stats,
      'series_format': days <= 62 ? '[date, value]' : '[week_monday, mean, n_days]',
      'series': series,
    });
  }

  Future<Map<String, Object?>> coachContext({int days = 14, bool includeSeries = false}) async {
    days = days.clamp(1, 90);
    final end = _latestDate();
    if (end == null) return {'error': 'No data cached yet.'};
    final from = _shift(end, -(days - 1));
    final inputs = [for (final r in store.range(from: _shift(from, -warmupDays), to: end)) r.input];
    final prof = profile();
    final exp = useIsolate
        ? await Isolate.run(() => _coachRows(inputs, prof, from, includeSeries))
        : _coachRows(inputs, prof, from, includeSeries);
    return {
      'schema': 'OpenStrap Coach views: v_metric(date,key,value) pivoted by date, '
          'v_sessions, v_baselines${includeSeries ? ', v_hypnogram, v_series (last day only)' : ''}. '
          'Absent values are omitted, never 0. Timestamps are epoch seconds.',
      'from': from,
      'to': end,
      ...exp,
    };
  }

  /// Körper-Check verdict, or the analytics' own illness signals when the
  /// engine is not available yet.
  Future<Map<String, Object?>> getKoerperCheck({String? date}) async {
    if (date != null && !isIsoDate(date)) {
      throw HealthServiceException('date must be YYYY-MM-DD, got "$date"');
    }
    await ensureEvaluated();
    final target = date ?? _latestDate();
    if (target == null) return {'error': 'No data cached yet.'};
    final engine = koerper;
    if (engine != null) {
      final history = store.range(from: _shift(target, -45), to: target);
      final res = engine.check(history, date: target);
      if (res != null) {
        return {'available': true, 'engine': engine.name, ...res};
      }
      return {'available': true, 'engine': engine.name, 'date': target, 'error': 'No night for this date.'};
    }
    final ev = store.evaluation(target);
    final recent = <Map<String, Object?>>[];
    for (var i = 6; i >= 0; i--) {
      final d = _shift(target, -i);
      final e = store.evaluation(d);
      if (e == null) continue;
      recent.add({'date': d, ..._flags(e)});
    }
    return compact({
      'available': false,
      'reason': 'The Körper-Check engine is not merged into openstrap_analytics yet '
          '(branch ps/koerper-check-engine). Showing the existing illness signals instead.',
      'date': target,
      'fallback': compact({
        'flags': _flags(ev),
        'illness_rhr_cusum_z': rnd(((ev?['illness'] as Map?)?['z'] as num?), 2),
        'skin_temp_z': rnd(((ev?['temp_illness'] as Map?)?['z'] as num?), 2),
        'anomaly_mahalanobis': rnd(((ev?['anomaly'] as Map?)?['mahalanobis'] as num?), 1),
        'last_7_days': recent,
      }),
      'note': 'A state, not a diagnosis.',
    });
  }

  String? _koerperLight(String date) {
    final engine = koerper;
    if (engine == null) return null;
    try {
      final res = engine.check(store.range(from: _shift(date, -45), to: date), date: date);
      return res?['light']?.toString();
    } catch (_) {
      return null;
    }
  }

  /// Compact summary used by the `health://today` resource.
  Future<String> todayMarkdown() async {
    final t = await getToday();
    String g(String path) {
      Object? cur = t;
      for (final p in path.split('.')) {
        cur = cur is Map ? cur[p] : null;
      }
      return cur?.toString() ?? '—';
    }

    return '# Health summary ${g('date')}\n'
        '- Recovery: ${g('recovery.score')} (Garmin Training Readiness ${g('recovery.garmin_training_readiness')})\n'
        '- Sleep: ${g('sleep.hours')} h, performance ${g('sleep.performance_pct')} %, Garmin score ${g('sleep.garmin_score')}\n'
        '- Strain: ${g('strain.score')} / 21, target ${g('strain.target.band')}\n'
        '- Body Battery: now ${g('body_battery.now')}, high ${g('body_battery.high')}, low ${g('body_battery.low')}\n'
        '- Stress avg: ${g('stress.avg')}\n'
        '- HRV: ${g('hrv.last_night_ms')} ms (${g('hrv.status')}), RHR ${g('vitals.rhr_bpm')} bpm\n'
        '- Flags: ${t['flags'] ?? 'none'}\n'
        '- Last sync: ${g('last_sync')}\n';
  }

  String _iso(int ms) => DateTime.fromMillisecondsSinceEpoch(ms).toIso8601String().substring(0, 16);

  String? _clock(int? ms, int? offsetMin) {
    if (ms == null) return null;
    final t = DateTime.fromMillisecondsSinceEpoch(ms + (offsetMin ?? 0) * 60000, isUtc: true);
    // Offset 0 usually means "unknown": fall back to this machine's zone.
    final l = (offsetMin ?? 0) == 0 ? DateTime.fromMillisecondsSinceEpoch(ms) : t;
    return '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
  }

  String _localStamp(int ms) {
    final l = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${formatDate(l)} ${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
  }
}

// ===========================================================================
// Isolate entry points (top level so they capture nothing).

class _EvalOut {
  final Map<String, Map<String, dynamic>> days;
  final Map<String, Object?> longTerm;
  const _EvalOut(this.days, this.longTerm);
}

_EvalOut _evaluate(List<GarminDayInput> inputs, GarminProfile profile, String keepFrom) {
  final report = evaluateGarminHistory(inputs, profile: profile);
  return _EvalOut(
    {
      for (final d in report.days)
        if (d.date.compareTo(keepFrom) >= 0) d.date: d.toJson(),
    },
    _strip(report.sleepLongTerm.toJson()) as Map<String, Object?>,
  );
}

/// Drop long per-day arrays (SRI pairs etc.) from the long-term summary.
Object? _strip(Object? v) {
  if (v is Map) {
    return <String, Object?>{
      for (final e in v.entries)
        if (!(e.value is List && (e.value as List).length > 8)) e.key.toString(): _strip(e.value),
    };
  }
  if (v is List) return [for (final x in v) _strip(x)];
  return v;
}

Map<String, Object?> _coachRows(
    List<GarminDayInput> inputs, GarminProfile profile, String from, bool includeSeries) {
  final report = evaluateGarminHistory(inputs, profile: profile);
  final exp = exportGarminHistoryForCoach(rawDays: inputs, report: report);
  final byDate = <String, Map<String, Object?>>{};
  for (final m in exp.metrics) {
    if (m.date.compareTo(from) < 0) continue;
    (byDate[m.date] ??= {})[m.key] = m.toMap()['value'];
  }
  final lastDate = inputs.isEmpty ? null : inputs.last.date;
  return {
    'metrics_by_date': byDate,
    'sessions': [
      for (final s in exp.sessions)
        if (s.date.compareTo(from) >= 0) s.toMap(),
    ],
    'baselines': [for (final b in exp.baselines) b.toMap()],
    if (includeSeries) ...{
      'hypnogram': [
        for (final h in exp.hypnogram)
          if (h.date.compareTo(from) >= 0) h.toMap(),
      ],
      'series_last_day': [
        for (final s in exp.series)
          if (s.date == lastDate) [s.series, s.t, s.toMap()['v']],
      ],
    },
  };
}

double? _olsSlope(List<double> xs, List<double> ys) {
  final n = xs.length;
  if (n < 3) return null;
  final mx = xs.reduce((a, b) => a + b) / n;
  final my = ys.reduce((a, b) => a + b) / n;
  var sxy = 0.0, sxx = 0.0;
  for (var i = 0; i < n; i++) {
    sxy += (xs[i] - mx) * (ys[i] - my);
    sxx += (xs[i] - mx) * (xs[i] - mx);
  }
  return sxx == 0 ? null : sxy / sxx;
}
