// Hook for the Körper-Check illness early warning.
//
// The server talks to the engine (`koerperCheck` in openstrap_analytics,
// lib/src/garmin/koerper_check.dart) only through [KoerperCheckEngine]. The
// default is [GarminKoerperCheckEngine] (koerper_engine_garmin.dart). With no
// engine (null, e.g. in tests), `get_koerper_check` answers with
// `available: false` plus the illness signals analytics has anyway (RHR
// CUSUM, multivariate anomaly, temperature flag).

import '../store/day_record.dart';
import 'koerper_engine_garmin.dart';

abstract class KoerperCheckEngine {
  /// Short engine id shown in the tool output.
  String get name;

  /// Verdict for [date] (default: the most recent night in [history]),
  /// as compact JSON, or null when that night is not in [history].
  /// [history] is ascending and should cover at least 30 nights before
  /// [date] so the robust baselines can form.
  Map<String, Object?>? check(List<DayRecord> history, {String? date});
}

/// The engine the server uses by default.
KoerperCheckEngine? defaultKoerperCheckEngine() => const GarminKoerperCheckEngine();
