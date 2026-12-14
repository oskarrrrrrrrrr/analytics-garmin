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
| **Garmin GDPR Bulk Export / Gadgetbridge `.FIT`** | Direct `GarminDayInput` / `GarminWorkoutInput` constructors | Full historical backfill across months & years, plus chest-strap `hrvTime` whenever `.FIT` contains RR intervals |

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
