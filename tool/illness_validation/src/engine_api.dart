// Minimal stand-in for the Körper-Check engine API
// (`lib/src/garmin/koerper_check.dart`, branch `ps/koerper-check-engine`).
//
// It mirrors exactly the subset that engine_detector.dart uses, with the same
// names and types, so the adapter compiles on this branch. After the engine
// branch is merged, apply the one-line patch described in engine_detector.dart
// and delete this file.
//
// koerperCheckSeries here throws: running the adapter needs the real engine.

enum KoerperLight { learning, noData, green, yellow, red }

class KoerperNight {
  final String date;
  final double? respRate;
  final double? restingHr;
  final double? skinTempDev;
  final double? hrvMs;
  final double? spo2;
  final bool markedSick;
  const KoerperNight({
    required this.date,
    this.respRate,
    this.restingHr,
    this.skinTempDev,
    this.hrvMs,
    this.spo2,
    this.markedSick = false,
  });
}

class KoerperCheckConfig {
  final int minReadySignals;
  const KoerperCheckConfig({this.minReadySignals = 2});
}

class KoerperCheckDay {
  final String date;
  final KoerperLight light;
  const KoerperCheckDay({required this.date, required this.light});
}

List<KoerperCheckDay> koerperCheckSeries(
  List<KoerperNight> nights, {
  KoerperCheckConfig config = const KoerperCheckConfig(),
}) =>
    throw UnsupportedError(
        'Körper-Check engine not on this branch: merge ps/koerper-check-engine '
        'and switch the import in engine_detector.dart');
