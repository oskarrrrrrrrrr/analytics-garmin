/// Garmin adapter library for `openstrap_analytics`.
///
/// Pure Dart, zero runtime dependencies, deterministic. Maps Garmin Connect,
/// Intervals.icu (official Garmin bridge), and parsed `.FIT` monitoring/workout
/// data onto OpenStrap's published physiological algorithms, plus multi-month
/// and multi-year summary rollups.
library garmin;

export 'src/garmin/models.dart';
export 'src/garmin/hr_adapter.dart';
export 'src/garmin/sleep_adapter.dart';
export 'src/garmin/daily_live.dart';
export 'src/garmin/pipeline.dart' hide deduplicateAndSortGarminDays;
export 'src/garmin/coach_export.dart';
export 'src/garmin/gdpr_parser.dart';
export 'src/garmin/koerper_check.dart';
export 'src/garmin/intraday.dart';
