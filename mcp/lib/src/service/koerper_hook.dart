// Hook for the Körper-Check illness early warning.
//
// The engine (`koerperCheck` / `koerperCheckHistory` in
// lib/src/garmin/koerper_check.dart) lives on branch `ps/koerper-check-engine`
// and is not merged yet. The server talks to it only through
// [KoerperCheckEngine]; until the engine exists, [defaultKoerperCheckEngine]
// returns null and `get_koerper_check` answers with `available: false` plus
// the illness signals analytics already has (RHR CUSUM, multivariate anomaly,
// temperature flag).
//
// Activating it once the engine is merged is a small adapter plus a one-line
// change here, kept as a ready patch in mcp/patches/koerper-check-engine.patch
// (see mcp/README.md, "Körper-Check").

import '../store/day_record.dart';

abstract class KoerperCheckEngine {
  /// Short engine id shown in the tool output.
  String get name;

  /// Verdict for [date] (default: the most recent night in [history]),
  /// as compact JSON, or null when that night is not in [history].
  /// [history] is ascending and should cover at least 30 nights before
  /// [date] so the robust baselines can form.
  Map<String, Object?>? check(List<DayRecord> history, {String? date});
}

/// The engine the server uses by default. Null until the Körper-Check engine
/// is merged into openstrap_analytics; the patch replaces this body.
KoerperCheckEngine? defaultKoerperCheckEngine() => null;
