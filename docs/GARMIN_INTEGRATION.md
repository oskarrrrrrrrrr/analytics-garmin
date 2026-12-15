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

## Garmin detail fields (carried through, not computed)

Optional values Garmin reports and OpenStrap passes through unchanged. Both
`GarminDayInput.fromGarminConnectJson` and `parseGarminGdprExport` read them
with the same `fromGarminJson` factories (`lib/src/garmin/details.dart`), so
both routes deliver identical fields. Every field is nullable; a group is
`null` when Garmin sent none of its fields (old data), and implausible values
are dropped, not clamped. `GarminDayEvaluation` (from `evaluateGarminHistory`)
carries the de-duplicated groups and adds `garmin_hrv` / `garmin_sleep` /
`garmin_daily` to `toJson()` only when present. Each group has
`toJson()`/`fromJson()` for persistence and `mergedWith()` for duplicate days.

| Dart API | Garmin source (Connect · GDPR) | Coach `v_metric` key |
|---|---|---|
| `GarminDayInput.hrvDetails` → `GarminHrvDetails.status` (`balanced`/`unbalanced`/`low`/`poor`), `.statusCode` (poor 0 … balanced 3) | `hrvSummary.status` | `garmin_hrv_status` (code) |
| `.weeklyAvgMs`, `.lastNight5MinHighMs` | `hrvSummary.weeklyAvg`, `.lastNight5MinHigh` | `hrv_weekly_avg`, `hrv_last_night_5min_high` |
| `.baselineLowUpperMs`, `.baselineBalancedLowMs`, `.baselineBalancedUpperMs` | `hrvSummary.baseline.lowUpper/balancedLow/balancedUpper` | `hrv_baseline_low_upper`, `hrv_baseline_balanced_low`, `hrv_baseline_balanced_upper` |
| `GarminDayInput.sleepDetails` → `GarminSleepDetails.respRateLowest/respRateHighest` (average stays `GarminDayInput.respRate`) | `lowestRespirationValue`/`highestRespirationValue` · GDPR `lowestRespiration`/`highestRespiration` | `sleep_resp_min`, `sleep_resp_max` |
| `.spo2Lowest` (average stays `GarminDayInput.spo2Avg`) | `lowestSpO2Value` · GDPR `spo2SleepSummary.lowestSPO2` | `sleep_spo2_min` |
| `.avgSleepStress`, `.restlessMomentsCount` | `avgSleepStress`, `restlessMomentsCount` (DTO or wrapper) | `sleep_stress_avg`, `restless_moments` |
| `.bodyBatteryChange` (sleep window only, −100..100) | `bodyBatteryChange` (DTO or wrapper) | `sleep_body_battery_change` |
| `.subScores` → `GarminSleepSubScores.duration/quality/recovery/rem/deep/light/awakeningsCount/awakeTime/restfulness/interruptions/stress` (0..100) and `.qualifiers` (`{component: 'GOOD'}`) | GDPR `sleepScores.durationScore`, `qualityScore`, …; Connect `sleepScores.<component>.qualifierKey` (Connect has no numeric sub-scores) | `garmin_sleep_<name>_score` (snake_case name) |
| `GarminDayInput.dailyDetails` → `GarminDailyDetails.bodyBatteryCharged/bodyBatteryDrained/bodyBatteryAtWake` | `bodyBatteryChargedValue`/`DrainedValue`/`AtWakeTime` · GDPR `bodyBattery.chargedValue/drainedValue`, stat `WAKEUP`/`ATWAKE` (**unconfirmed** stat names, not seen in a real export yet) | `body_battery_charged`, `body_battery_drained`, `body_battery_at_wake` |
| `.stressRestSec/stressLowSec/stressMediumSec/stressHighSec` | `restStressDuration`, … · GDPR `allDayStress.aggregatorList[TOTAL].restDuration`, … | `stress_rest_sec`, `stress_low_sec`, `stress_medium_sec`, `stress_high_sec` |
| `.intensityMinutesModerate/intensityMinutesVigorous` | `moderateIntensityMinutes`, `vigorousIntensityMinutes` | `intensity_min_moderate`, `intensity_min_vigorous` |
| `.floorsClimbed` | `floorsAscended`, else `floorsAscendedInMeters / 3.048` | `floors_climbed` |
| `GarminWorkoutInput` / `GarminWorkoutSummary` `.activityName` (Dart only, never in `toJson` or the coach export: Garmin auto-names reveal the home city), `.elevationGainM`, `.averageSpeedMps`, `.aerobicTrainingEffect`, `.anaerobicTrainingEffect`, `.vo2MaxValue` | `activityName`, `elevationGain` (m), `averageSpeed` (m/s), `aerobicTrainingEffect`, `anaerobicTrainingEffect`, `vO2MaxValue` · GDPR `name`, `elevationGain` (cm), `avgSpeed` (cm/ms) | `v_sessions` extra columns `elevation_gain_m`, `average_speed_mps`, `aerobic_te`, `anaerobic_te`, `vo2max` (only when present) |

New parser: `GarminWorkoutInput.tryFromGarminConnectJson` reads one Connect
activity object (`activityType.typeKey`, `startTimeGMT`, `duration` in s) and
returns null without a start time; `fromGarminConnectJson` throws instead.
Garmin's `-1` "no data" placeholder counts as missing. `fromJson` applies the
same plausibility ranges as the parsers. In the GDPR export, sleep details
come only from the longest session of a date.
`GarminDayInput.hasObservations` is unchanged: detail fields alone do not make
a day count as observed.

### Intraday Body Battery and stress curves

`GarminIntraday` (`lib/src/garmin/intraday.dart`) carries Garmin's own
intraday curves from `/wellness-service/wellness/dailyStress/{date}` for the
Today screen. They are Garmin's values, carried through; no computed metric
reads them, and `hasObservations` ignores them.

- Input: `GarminDayInput.fromGarminConnectJson(dailyStress: ...)` or
  `GarminIntraday.fromGarminDailyStressJson(json)`. Columns come from
  `stressValueDescriptorsDTOList` / `bodyBatteryValueDescriptorsDTOList`
  (`key`/`index` or Garmin's `bodyBatteryValueDescriptorKey`/`...Index`);
  without usable descriptors the positional layout is used (stress
  `[tsMs, level]`, Body Battery `[tsMs, status, level, version]`). Rows that
  are null, short, non-numeric, out of 0..100 or outside 2000..2100 are
  skipped; rows are sorted, and a duplicate timestamp keeps the last row.
- Stress `-1` (unmeasured) and `-2` (activity) give no point; their raw sample
  counts are `stressUnmeasuredCount` / `stressActivityCount`.
- Storage: at most one point per 15-min bucket (`kGarminIntradayBucketMs`,
  epoch-aligned). Each bucket keeps the lower median of its samples at the
  bucket start; the last bucket keeps Garmin's last raw sample, so the curve
  ends at the current value. Deterministic and idempotent. A bucket with no
  valid sample has no point; `bodyBatterySegments` / `stressSegments`
  (`garminCurveSegments`) split the curve there for drawing gaps.
- Persistence: `toJson()`/`fromJson()` (`[tMs, level]` pairs);
  `GarminDayEvaluation.toJson()` adds `garmin_intraday` only when present.
  Duplicate days keep the newer curve and fill an empty one from the older.
- `bodyBatterySummary(intraday, daily: dailyDetails)` returns the current
  level, the last point's time, and charged/drained since midnight. Garmin's
  daily totals (`GarminDailyDetails.bodyBatteryCharged/Drained`) are used when
  both are passed (`totalsFromGarmin`); otherwise the sum of rises and falls
  along the stored curve, which is a lower bound because of the downsampling.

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

## Local Körper-Check feedback

The optional `falseAlarms` argument of `koerperCheckSeries` and
`koerperCheckHistory` maps civil date labels to sets of KoerperSignal.
A marked night widens the ordinary range for those signals from the next
observation by 0.1 standardised units, up to 0.3 in total. This engineering
heuristic has no clinical validation. It leaves the severe single-signal
thresholds and CUSUM settings unchanged. Sick nights are excluded from the
baseline and cannot widen the range. Clients must supply feedback when
replaying the series. The library stores no feedback itself.
