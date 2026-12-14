# Garmin Integration (`package:openstrap_analytics/garmin.dart`)

Pure-Dart, zero-dependency adapter layer that feeds Garmin watch data into
OpenStrap's published physiological algorithms — plus monthly (`YYYY-MM`) and
yearly (`YYYY`) rollups for multi-year personal tracking.

## Quick start

```dart
import 'package:openstrap_analytics/garmin.dart';
import 'package:openstrap_analytics/onehz.dart' show Sex;

final profile = GarminProfile(
  sex: Sex.male,
  maxHr: 190,
  age: 30,
  weightKg: 75,
  heightCm: 180,
);

// Build days from Garmin Connect JSON, Intervals.icu wellness/activity JSON,
// or parsed .FIT monitoring/activity files:
final days = <GarminDayInput>[
  GarminDayInput.fromGarminConnectJson(
    date: '2026-01-15',
    summary: summaryJson,
    heartRates: dailyHrJson,
    hrv: hrvJson,
    sleep: sleepJson,
    respiration: respJson,
  ),
];

final report = evaluateGarminHistory(days, profile: profile);

print(report.latestDay?.readiness.toJson((r) => r.toJson()));
print(report.latestDay?.strainScore.toJson());
print(report.monthlySummaries.map((m) => m.toJson()).toList());
print(report.yearlySummaries.map((y) => y.toJson()).toList());
```

## Supported Garmin ingestion paths

| Source | Parser | What works |
|---|---|---|
| **Garmin Connect API** (mobile WebView / HTTP client or `python-garminconnect`) | `GarminDayInput.fromGarminConnectJson` | Full suite: Readiness, lnRMSSD, 0–21 Strain (from 2-min HR + 1-Hz workouts), CTL/ATL/TSB, Nocturnal RHR, HR Dip, Sleep Hypnogram/SRI/Jetlag/Chronotype, Illness CUSUM, Mahalanobis Anomaly, Skin-Temp flag, Journal Correlations, Monthly/Yearly Rollups |
| **Intervals.icu API** (official Garmin Connect sync bridge) | `GarminDayInput.fromIntervalsIcuJson` & `GarminWorkoutInput.fromIntervalsIcuJson` | Readiness, lnRMSSD, Workout TRIMP/Zones/Calories, CTL/ATL/TSB, Illness CUSUM, Anomaly, Sleep Debt, Percentiles, Journal Correlations, Monthly/Yearly Rollups *(daily 0–21 waking strain abstains unless 2-min HR stream is also supplied)* |
| **Garmin GDPR Bulk Export / Gadgetbridge `.FIT`** | `parseGarminGdprExport(...)` + direct `GarminDayInput` / `GarminWorkoutInput` constructors | Full historical backfill across months & years (`UDSFile`, `sleepData` incl. Sleep Score & naps, `hrv`, `summarizedActivities` with local date & UTC offset inference), plus chest-strap `hrvTime` whenever `.FIT` contains RR intervals |

## Hardening & performance

- **Physiological bounds & outlier rejection:** All parsers and adapters reject non-finite values, BLE sentinels (`255` bpm), negative durations, and out-of-range spikes (`HR 25..240`, `RHR 25..160`, `HRV 1..350 ms`, `Resp 4..60 /min`, `SpO2 50..100 %`, `SkinTemp Δ -5..+5 °C`) while coercing stringified numbers (`"54.0"`) cleanly.
- **Calendar-gap & DST parity:** CTL/ATL/TSB decay across multi-day wear gaps, `baselinesBeforeLastDay` matches `priorReport.baselinesForNextDay` across gaps and DST shifts, and Phillips 2017 SRI aligns each night by its local `utcOffsetMinutes`.
- **Replay & benchmark CLI:** Run `dart run tool/garmin_replay.dart --bench 365` or `--bench 1095` to verify multi-year isolate latency and RSS memory footprint (~0.27 s for 1 year, ~1.0 s for 3 years on Apple Silicon).

## Honesty contract

- **Device family stamp:** Garmin wrist skin-temperature calibration is
  registered as `deviceFamily: 'garmin'` (`kGarminDeviceFamily`) in
  `lib/src/onehz/wellness/temp_circadian.dart` with `provisional: true` (half
  confidence until calibrated on real Garmin nights).
- **No gap fabrication:** `buildGarminWakingHr` expands Garmin's regular
  2-minute monitoring slot across its single intermediate minute, and never
  interpolates across off-wrist gaps.
- **No cold-start guessing:** Early days without enough trailing history return
  absent `Metric`s with `need_baseline:have=H,need=N`, matching `onehz.dart`.
- **No cause attribution:** Ambiguous nocturnal stress signatures are surfaced
  via state detectors (`illnessCusum`, `multivariateAnomaly`, `tempIllnessFlag`)
  and FDR-gated `journalCorrelations`, never guessed as a cause.

## Local verification and replay

Run from the analytics checkout. The benchmark uses synthetic data and reports
elapsed time plus process RSS before and after the calculation. RSS is neither
peak memory nor an estimate of memory use on an iPhone.

```sh
dart analyze
dart test
dart run tool/garmin_replay.dart --bench 365
dart run tool/garmin_replay.dart --bench 1095
dart run tool/garmin_replay.dart --gdpr /path/to/extracted/export
```

The CLI takes an extracted folder. The mobile app accepts a ZIP and passes
recognized JSON records to `parseGarminGdprExport`. Binary FIT decoding happens
outside this package. The app supplies decoded samples to the analytics layer.
No real export belongs in the repository. Replay output may contain health data.

Daily and historical load use civil date labels. A gap decays CTL and ATL
without adding measured workouts to the missing dates. After five years the
remaining contribution from a prior load is negligible, so the gap expansion
is bounded. A partial day's energy depends on the caller's elapsed minutes.
Garmin Sleep Score is a vendor score on a 0–100 scale. Sleep efficiency is
a ratio, stored in the application's metric series as a percentage.
