# Körper-Check validation

Research-only validation of the illness early-warning rules (Körper-Check)
against public wearable data. This page holds **aggregated results only**. No
raw or per-participant data is in the repository.

- Harness: `tool/illness_validation/` (Dart CLI, plus Python for data preparation only)
- Tests: `test/illness_validation/illness_validation_test.dart`
- Data location (outside the repo): `~/data/illness-validation/`
  - `raw/COVID-19-Wearables.zip` (Stanford Phase 1, 378 MB, md5 `ab7ace0f744c2f190373e7ba03eb91fa`)
  - `stanford/COVID-19-Wearables/` (unpacked, 3.6 GB, 280 CSVs)
  - `labels/moesm3.xlsx`: the paper's Supplementary Tables, with `labels.csv` derived from it
  - `derived/nights.csv`: nightly resting HR per participant
  - `welltory/repo/`: Welltory hrv-covid19 (CC0)

## Data and terms of use

| Dataset | What it has | Terms |
|---|---|---|
| Stanford COVID-19 Wearables, Phase 1 (Mishra et al. 2020, *Nat. Biomed. Eng.* 4:1208) | Fitbit minute-level HR, steps and sleep stages; dates shifted to protect participants | Public research release from the Snyder lab bucket. The zip has no README or licence file, so we treat it as research use with citation of the paper. Dates are shifted, so the data must not be used to re-identify anyone. |
| Labels: Supplementary Table 3 (COVID-19 symptom, diagnosis and recovery dates) and Table 4 (other illnesses), from `41551_2020_640_MOESM3_ESM.xlsx` | Symptom onset and diagnosis dates, shifted by the same offset as the data | Supplementary material of the paper |
| Welltory hrv-covid19 | Self-measured HRV (mostly phone-camera PPG), wearable daily resting pulse, symptom onset | CC0 1.0 |

Phase 2 (5.5 GB) was not downloaded because of the time box. The download zip
contains no labels. They come from the paper's supplementary xlsx, parsed
with a stdlib-only XML reader (`xlsx_dump.py`), and nothing from the
downloads was executed.

## Method

**Night features (Stanford).** Nightly resting HR is the median HR over the
minutes the Fitbit sleep log marks as asleep (light, deep, rem, asleep or
restless), with at least 60 samples. Nights without a usable sleep log fall back
to 00:00–06:00, keeping only samples with no steps in that minute or the 10
minutes before. A night belongs to the day it ends on. Of 9,022 nights,
2,466 come from the sleep window and 6,556 from the low-step fallback.

**Labels.** A participant is *positive* if they have a symptom-onset or
diagnosis date. The onset is the symptom date, or the diagnosis date when
there is no symptom date within ±14 days. Dates within 14 days of each other
form one episode. Nights from onset to onset + 14 are flagged *sick*, as a user
would log them, so they never enter the baseline. *Healthy* participants are
those with no label at all.

**Reference detector** (`src/reference_detector.dart`, resting HR only). It
follows the engine rules:
- The baseline is the 28 calendar nights before the scored night, skipping the 2 most recent nights and any sick nights.
- At least 14 valid nights are needed, otherwise the baseline is not ready and the night is not scored.
- The robust z-score is z = (x − median) / max(1.4826·MAD, 1 bpm).
- On top runs a one-sided CUSUM, S = max(0, S + z − k), reset after more than 3 missing nights.
- The level is yellow if z ≥ zYellow or S ≥ h/2, and red if z ≥ zYellow + 1 or S ≥ h.

**Metrics** (`src/metrics.dart`):
- **Hit**: any alerting night with a ready baseline in [onset − 7, onset + 3]. Onsets with no scored night in that window are *not evaluable*.
- **Lead time**: onset minus the first alerting night in the window, so +7 to −3 days, where positive means before symptoms.
- **False alarm**: the start of an alert run outside every illness window [onset − 7, onset + 21], per person-month (30.44 scored nights). It is reported for healthy participants and for positives outside their illness windows.

## Cohort

| | count |
|---|---|
| Participants with at least one scored night | 118 |
| …positive (with onset date) | 43 (61 illness episodes: COVID-19 and other illnesses) |
| …healthy (no label) | 74 |
| …labelled ill without any date (excluded) | 1 |
| Nights | 9,022 |
| Onsets **evaluable** (baseline ready in [−7, +3]) | **41** |
| Healthy person-months scored | 118.6 |

Most participants' short-term Fitbit export covers only a few months. That is
why 20 of 61 episodes have no 14-night baseline before onset.

## Results: Stanford, reference RHR detector

Default parameters: zYellow 2.0, zRed 3.0, k 0.5, h 5.

| Alert at | Hit rate | Median lead | Lead ≥ 1 day | FA / person-month (healthy) | FA / person-month (positives, outside illness) |
|---|---|---|---|---|---|
| yellow | 80 % (33/41) | 7.0 d | 68 % | 1.70 | 2.16 |
| red | 63 % (26/41) | 3.5 d | 39 % | 1.12 | 1.26 |

Lead-time distribution, alert at red (days before onset: hits):
`+7:10 +6:2 +5:0 +4:1 +3:3 +2:0 +1:0 0:3 −1:3 −2:3 −3:1`

The pile-up at +7 is censoring. Those alerts were already running when the
window opened, so the true lead could be longer. Or the alert belongs to
something unrelated, such as exposure stress, travel or the start of a
pre-symptomatic rise. Treat +7 as "alerted at or before day −7", not as a
measured lead.

### Chance baseline and cleaned lead time

The question here is how often an alert would land in a random 11-day window
anyway. For every evaluable episode, the harness draws 1,000 random windows
[a − 7, a + 3] on the **same participant**. Each window lies entirely outside
every illness window [onset − 7, onset + 21] and has at least one scored night
(fixed seed 42, `chanceBaseline` in `src/metrics.dart`). From these:
- c_e is the share of random windows that contain an alert;
- **lift** is the mean of (hit_e − c_e), with a 95 % percentile bootstrap CI over episodes (2,000 resamples);
- p is the permutation p-value of the observed hit rate against the per-permutation chance rates.

There are 40 episodes, because one had no clean window on its participant.

The **fresh run** metric counts an alert only if its run *starts* inside the
window, i.e. the night before was not alerting. This removes alerts that were
already running when the window opened, which is where the +7 pile-up comes
from.

| Detector (reference RHR) | Alert at | Lead metric | Hit rate | Chance | **Lift [95 % CI]** | p | Median lead | Lead ≥ 1 day |
|---|---|---|---|---|---|---|---|---|
| default z 2.0 / k 0.5 / h 5 | yellow | any alert | 83 % | 59 % | +24 pp [9, 39] | 0.001 | 7.0 | 70 % |
| default | yellow | fresh run | 60 % | 47 % | +13 pp [−4, 30] | 0.041 | 2.5 | 40 % |
| default | red | any alert | 65 % | 34 % | +31 pp [12, 49] | 0.001 | 3.5 | 40 % |
| default | red | fresh run | 50 % | 25 % | +25 pp [7, 42] | 0.001 | 0.0 | 20 % |
| **recommended z 2.5 / k 0.25 / h 5** | yellow | any alert | 83 % | 58 % | +25 pp [9, 40] | 0.001 | 7.0 | 78 % |
| recommended | yellow | fresh run | 48 % | 40 % | +7 pp [−10, 26] | 0.188 | 3.0 | 35 % |
| **recommended** | **red** | **any alert** | **78 %** | **38 %** | **+40 pp [23, 56]** | 0.001 | 7.0 | 55 % |
| **recommended** | **red** | **fresh run** | **50 %** | **24 %** | **+26 pp [8, 43]** | 0.001 | **0.0** | **23 %** |

What this means:
- **The detector beats chance.** At the recommended red level, lift is +40 pp (CI 23–56) counting any alert and +26 pp (CI 8–43) counting fresh runs only. But about half of the raw hit rate is chance: an alert lands in a random window 38 % of the time.
- **The median lead of 7 days is mostly censoring.** With fresh runs only, the median lead at red falls from 7.0 to **0.0 days**, and lead ≥ 1 day falls from 55 % to **23 %** of evaluable episodes. In other words, 11 of the 31 red hits (31 → 20 hits of 40 episodes) came only from alert runs that had started before day −7. The honest lead claim for heart rate alone is "same day as symptoms, with at least 1 day of warning in about a quarter of cases".
- **Yellow fresh runs are barely above chance** (+7 pp, CI crosses 0). Yellow is too noisy to notify on, which supports the red-only recommendation.

### Threshold sweep (excerpt)

The full table is in the CLI output (`run --sweep`), and each row is one
parameter combination. FA means false alarms per person-month.

| Alert at | zYellow / zRed | k | h | Hit rate | Median lead | Lead ≥ 1 day | FA healthy | FA pooled |
|---|---|---|---|---|---|---|---|---|
| yellow | 2.0 / 3.0 | 0.5 | 5 | 80 % | 7.0 | 68 % | 1.70 | 1.88 |
| yellow | 3.0 / 4.0 | 0.25 | 8 | 78 % | 6.5 | 63 % | 1.10 | 1.15 |
| red | 2.0 / 3.0 | 0.25 | 5 | 76 % | 7.0 | 54 % | 1.05 | 1.09 |
| **red** | **2.5 / 3.5** | **0.25** | **5** | **76 %** | **7.0** | **54 %** | **0.95** | **1.00** |
| red | 3.0 / 4.0 | 0.5 | 5 | 63 % | 3.5 | 37 % | 0.92 | 0.99 |
| red | 2.5 / 3.5 | 1.0 | 5 | 49 % | 4.0 | 32 % | 0.69 | 0.75 |
| red | 3.0 / 4.0 | 1.0 | 8 | 32 % | 3.0 | 20 % | 0.58 | 0.62 |

What the sweep shows:
- **No setting meets the false-alarm target** of at most 1 per 2 months (0.5 per person-month) on heart rate alone. The lowest rate in the grid, 0.58, keeps only a 32 % hit rate.
- A **small CUSUM allowance (k = 0.25)** gives the best trade-off. It holds the hit rate while raising z only trims false alarms. A large k (1.0) cuts false alarms but loses the slow pre-symptomatic rise, which is what we want the CUSUM for.
- **Gating the notification on red** roughly halves false alarms compared with yellow, at a cost of 4–17 points of hit rate.

### Synthetic cohort (sanity check)

The harness also runs without real data (`synthetic`). There are 40 healthy
and 40 ill participants over 180 nights. The ill ones get a resting-HR rise of
4–10 bpm that starts 3 days before onset. With default parameters, alert at
red: 85 % hit rate, median lead −0.5 d, 0.67 false alarms per healthy
person-month. With zYellow 2.5, k 0.25, h 5 at red: 100 % hit rate and 1.18
false alarms per person-month. The synthetic noise model is harsher than real
nights, with 2 % outlier nights and no smoothing. It only checks that the
pipeline and metrics behave. It does not support conclusions about thresholds.

## Welltory (HRV around onset)

`welltory_hrv.py` runs over 185 participants, 147 of them with a symptom onset.
Only **7** have at least 5 HRV measurement days in the baseline window
(onset − 35 to − 8), because most started measuring about 12 days *after*
onset. Over days −7 to −1, ln RMSSD sits slightly below the personal baseline
(median z −0.6 to −0.7). But "any day with z < −1.5" fires about as often in
the healthy reference window (40 %) as around onset (60 %, 3 of 5). Resting
pulse from the connected wearables (10 users with a baseline) rises after
onset (median z +0.6 to +0.7, days 0 to +7). **Conclusion:** the direction is
plausible (HRV down, resting HR up), but at n ≤ 10 this is not evidence. Phone
PPG spot checks are not comparable to Garmin overnight HRV.

## Recommended default thresholds

For the heart-rate signal, based on the Stanford sweep:

| Parameter | Value | Reasoning |
|---|---|---|
| Baseline | 28 nights, 2 most recent and sick nights excluded, ≥ 14 nights | As specified for the engine. 20 of 61 episodes are lost to the 14-night minimum, so do not raise it. |
| zYellow / zRed | **2.5 / 3.5** | zYellow 2.0 gives a similar hit rate with about 10 % more false alarms. 3.0 loses hits without a clear FA gain. |
| CUSUM k | **0.25** | Keeps slow rises detectable. In this data it is the main lever for lead time. |
| CUSUM h | **5** (yellow at h/2 = 2.5) | h 3 adds false alarms and h 8 loses hits. |
| Notify at | **red only**, yellow shown passively in the app | Yellow-level notifications run about 1.5–1.8 false alarms per person-month. |

Expected performance with HR alone: hit rate about 76–78 % against 38 % chance
(lift +40 pp, CI 23–56), about 1.0 false alarm per person-month. Counting only
alert runs that start inside the window, the hit rate is 50 % against 24 %
chance (lift +26 pp, CI 8–43), with a median lead of 0 days and ≥ 1 day of lead
in 23 % of episodes. So the lead-time target ("≥ 1 day in a relevant share") is
only **partly met** once censoring is removed, and **the false-alarm target is
missed by about 2×.** Reaching ≤ 0.5 per person-month
very likely needs the multi-signal engine: red only when two or more signals
agree (RHR together with respiratory rate or skin temperature, as in
Mishra/Alavi and in the WHOOP/Oura literature). Always quote hit rates together with
the chance baseline above.

## Limitations

- **Fitbit, not Garmin.** The resting HR here is the median of sleep-window HR from the Fitbit export. Garmin's nightly values (and its sleep detection) differ. 73 % of nights come from the low-step fallback, not a sleep log.
- **COVID-19 and a few logged other illnesses, not colds.** Colds give a smaller RHR rise, so expect lower hit rates for the Körper-Check's main use case.
- **Heart rate only.** The dataset has no respiratory rate, skin temperature, HRV or SpO₂, so this measures one of the engine's five signals.
- **Small labelled cohort.** 41 evaluable onsets, so each onset is about 2.4 points of hit rate. The sweep differences between neighbouring settings are within noise.
- **Labels are self-reported** symptom and diagnosis dates (shifted). "Healthy" means no illness was reported, not that the participant was verified healthy.
- **Lead time is censored at +7** because of the detection window, so a long-running alert counts as +7.
- **Reference detector ≠ engine.** The level rules (yellow at h/2, red at zYellow + 1) are this harness's reading of the spec.

## Plugging in the real engine

The adapter already exists: `tool/illness_validation/src/engine_detector.dart`
(`EngineDetector implements IllnessDetector`). On this branch it compiles
against `src/engine_api.dart`, a stub that mirrors exactly the engine API
subset it uses (`KoerperNight`, `KoerperLight`, `KoerperCheckDay`,
`KoerperCheckConfig`, `koerperCheckSeries`). The stub's `koerperCheckSeries`
throws.

**Patch after merging `ps/koerper-check-engine`.** In `engine_detector.dart`,
replace

```dart
import 'engine_api.dart';
```

with

```dart
import 'package:openstrap_analytics/garmin.dart'
    show KoerperCheckConfig, KoerperCheckDay, KoerperLight, KoerperNight,
        koerperCheckSeries;
```

then delete `src/engine_api.dart`. Then register `EngineDetector` in
`illness_validation.dart`, for example behind `--detector engine`.

**Mapping:**
- `NightlyFeatures` maps to `KoerperNight`: the date, the five signals and `markedSick`.
- The engine's damped `light` maps back to verdicts: `learning` and `noData` become "not scored", and green, yellow and red keep their level.

**Verified against the real engine** (commit 66e5af8, file copied into a
scratch checkout, not committed). The adapter compiles with the patched
import. On the Stanford heart-rate data:

| Engine config | Alert at | Evaluable | Hit rate | Chance | Lift [95 % CI] | Fresh-run hit / lift | Fresh median lead, ≥ 1 day | FA / person-month (healthy) |
|---|---|---|---|---|---|---|---|---|
| default (`minReadySignals` 2) | any | 0 | — | — | — | — | — | — (always `learning`: HR is the only signal) |
| `minReadySignals: 1` | yellow | 41 | 54 % | 24 % | +31 pp [13, 47] | 53 % / +33 pp [17, 48] | 0.0 d, 23 % | **1.00** |
| `minReadySignals: 1` | red | 41 | 0 % | 0 % | 0 | 0 | — | 0.00 (red needs two strong signals, by design) |

This lines up with the reference detector: on HR alone the engine's yellow
performs like the reference red, at about 1 false alarm per person-month. The
engine's two-strong-signal red gate cannot be validated on this dataset. That
needs data with respiratory rate or skin temperature, i.e. Garmin, Oura or
WHOOP nights with illness labels.

## Reproduce

```sh
# Labels (Python is only used for data preparation; run isolated)
python3 -I tool/illness_validation/xlsx_dump.py ~/data/illness-validation/labels/moesm3.xlsx \
  SuppTable3_Fig2a_COVID-19 --csv ~/data/illness-validation/labels/supp3.csv
python3 -I tool/illness_validation/xlsx_dump.py ~/data/illness-validation/labels/moesm3.xlsx \
  SuppTable4_Fig2a_Illnesses --csv ~/data/illness-validation/labels/supp4.csv
python3 -I tool/illness_validation/prepare_labels.py ~/data/illness-validation/labels/supp3.csv \
  ~/data/illness-validation/labels/supp4.csv ~/data/illness-validation/labels/labels.csv

# Nightly features (about 4 minutes), then metrics and sweep
dart run tool/illness_validation/illness_validation.dart extract \
  --raw ~/data/illness-validation/stanford/COVID-19-Wearables \
  --out ~/data/illness-validation/derived/nights.csv
dart run tool/illness_validation/illness_validation.dart run \
  --nights ~/data/illness-validation/derived/nights.csv \
  --labels ~/data/illness-validation/labels/labels.csv --sweep

# Without data
dart run tool/illness_validation/illness_validation.dart synthetic --sweep

# Welltory
python3 -I tool/illness_validation/welltory_hrv.py --data-dir ~/data/illness-validation/welltory/repo/data
```
