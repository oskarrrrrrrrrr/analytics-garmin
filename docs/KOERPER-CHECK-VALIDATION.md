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
  - `derived/nights.csv`: nightly resting HR per participant (revision 2; `nights_v1_nodedupe.csv` is the superseded revision 1)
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

> **Revision 2 (after independent review).** These changes alter the numbers
> compared with revision 1:
> - overlapping HR files are deduplicated by timestamp;
> - the night minimum is now 60 distinct minutes;
> - alert runs bridge up to 2 missing nights;
> - a run that touches an illness window is never a false alarm;
> - sick nights are flagged through onset + 21;
> - duplicate night rows are rejected.
>
> Revision 1 numbers are superseded.

**Night features (Stanford).** Each participant can have several HR files
that overlap in time: `<ID>_hr.csv`, `<ID>_hr_longterm.csv` and
`<ID>_1/_2/_3_hr.csv`. The extractor treats them as follows:
- Samples are deduplicated by timestamp (epoch second, first file wins).
- The remaining samples are averaged per minute, so 15-s and 1-min data weigh the same.
- A night's resting HR is the **median of the per-minute means** over the minutes the Fitbit sleep log marks as asleep (light, deep, rem, asleep or restless).
- It needs **at least 60 distinct minutes** (about one hour).

Nights without enough sleep-log minutes fall back to 00:00–06:00. That
fallback keeps only minutes with no steps in that minute or the 10 minutes
before, and needs the same 60-minute minimum. A night belongs to the day it
ends on. Of 8,935 nights, 2,432 come from the sleep window and 6,503 (73 %)
from the low-step fallback. `readNights` rejects duplicate (participant, night)
rows.

**Labels.** A participant is *positive* if they have a symptom-onset or
diagnosis date. The onset is the symptom date, or the diagnosis date when no
symptom date lies within ±14 days. Dates within 14 days of each other form one
episode. *Healthy* participants are those with no label at all.

Nights from onset to **onset + 21** are flagged *sick*, so they never enter a
baseline. That matches the end of the false-alarm exclusion window. The
pre-onset part of that window (−7 to −1) is deliberately *not* flagged: a user
cannot know yet, and flagging it would leak the label into the baselines of the
very nights scored for early detection.

**Reference detector** (`src/reference_detector.dart`, resting HR only):
- The baseline is the 28 calendar nights before the scored night, skipping the 2 most recent nights and any sick nights.
- At least 14 valid nights are needed, otherwise the night is not scored.
- The robust z-score is z = (x − median) / max(1.4826·MAD, 1 bpm).
- On top runs a one-sided CUSUM, S = max(0, S + z − k), reset after more than 3 missing nights.
- The level is yellow if z ≥ zYellow or S ≥ h/2, and red if z ≥ zYellow + 1 or S ≥ h.

**Metrics** (`src/metrics.dart`; day 0 = onset):
- **Evaluable**: at least one *scored* night (baseline ready) in the detection window [−7, +3].
- **Alert run**: consecutive alerting nights. A gap of up to 2 *missing or unscored* nights is bridged, but a scored green night ends the run.
- **Hit (any)**: any alerting night in the window. The lead is onset − first alerting night in the window, censored at +7.
- **Fresh hit**: an alert run *starts* inside the window, so alerts already running when the window opened do not count.
- **Early warning**: a run starts in [−7, −1], i.e. at least 1 day before symptoms. This is the lead-time claim.
- **False alarm**: an alert run that overlaps no illness window [−7, +21], counted per person-month (30.44 scored nights outside illness windows). A run that starts at −8 and reaches into the window is a hit, not also a false alarm.
- **Chance**: for every evaluable episode, the anchors are all days *a* of the same participant whose window [a − 7, a + 3] lies entirely outside every illness window and contains a scored night. The episode's chance c_e is the share of anchors that would count as a hit in the same mode (any, fresh or early).
- **Lift** is mean(hit_e − c_e). Its 95 % CI is a percentile bootstrap over episodes (2,000 resamples, seed 42), and p is a permutation test with one random anchor per episode, 1,000 permutations.
- **Hit rates** carry **Wilson 95 % intervals**.

**Selection rule and in-sample bias.** The thresholds come from a 72-cell grid:
alert level yellow or red × zYellow {1.5, 2, 2.5, 3} × k {0.25, 0.5, 1} ×
h {3, 5, 8}. The cells are scored on the *same* 41 onsets that the results
below report. Any figure for a chosen cell is therefore **in-sample** and
optimistic. To measure that bias, the selection is formalised as a rule and
re-run **leave-one-participant-out** (LOPO). The rule is: maximise the hit rate
subject to pooled false alarms ≤ 1.0 per person-month, with ties going to fewer
false alarms. For each of the 117 participants, the rule picks a cell on the
other 116, and that participant is scored with the picked cell. The pooled
held-out results are the out-of-sample figures.

## Cohort

| | count |
|---|---|
| Participants with at least one night | 118 |
| …with at least one *scored* night (baseline ready) | 103 |
| …positive (with onset date) | 43 (61 illness episodes: COVID-19 and other illnesses) |
| …healthy (no label) | 74 |
| …labelled ill without any date (excluded) | 1 |
| Nights | 8,935 |
| Onsets **evaluable** (≥ 1 scored night in [−7, +3]) | **41** |
| …of which with a clean chance window on the same participant | 38 |
| Healthy person-months scored | 117.9 |

20 of the 61 episodes are not evaluable, for three different reasons:
- 14 have **no recorded night before the window**, because the participant's export starts later.
- 2 have no night in the window.
- 4 have nights but fewer than 14 clean baseline nights.

So the 14-night minimum costs only 4 episodes. Most losses come from the
Fitbit export coverage.

## Results: Stanford, reference RHR detector

### Default parameters (zYellow 2.0, zRed 3.0, k 0.5, h 5): not tuned

| Alert at | Hit rate [Wilson 95 %] | Chance | Lift any [95 % CI] | Fresh lift | Early warning [−7, −1] vs chance | FA / person-month (healthy, pooled) |
|---|---|---|---|---|---|---|
| yellow | 78 % [63, 88] (32/41) | 58 % | +24 pp [8, 39] | +15 pp [−6, 34] | 34 % vs 29 %: +5 pp [−11, 22], p 0.24 | 1.40, 1.50 |
| red | 59 % [43, 72] (24/41) | 39 % | +25 pp [6, 43] | +15 pp [−4, 35] | 16 % vs 17 %: −2 pp [−14, 12], p 0.70 | 0.99, 1.00 |

The chance, lift and early columns are over the 38 episodes that have a chance
window. The hit-rate column uses all 41.

### Selected thresholds: in-sample against out-of-sample (LOPO)

The rule picks **red, zYellow 2.5 / zRed 3.5, k 0.25, h 3** on the full data.
It picks the same cell in **116 of 117** LOPO folds; the other fold picks
yellow, z 3.0, k 0.25, h 8.

| | Hit rate [Wilson 95 %] | Chance | **Lift any [95 % CI]** | Fresh hit / lift | Early warning [−7, −1] vs chance | FA / person-month (healthy, pooled) |
|---|---|---|---|---|---|---|
| **In-sample** (rule on all 41) | 78 % [63, 88] (32/41) | 53 % | +29 pp [12, 45], p 0.001 | 42 %, +5 pp [−15, 27] | 32 % vs 23 %: +8 pp [−9, 27], p 0.12 | 0.95, 0.93 |
| **Out-of-sample (LOPO)** | **76 % [61, 86]** (31/41) | 53 % | **+26 pp [9, 44]**, p 0.001 | 39 %, +3 pp [−18, 24] | 32 % vs 23 %: **+8 pp [−9, 27]**, p 0.12 | **0.95, 0.94** |

Because the rule is this stable, the in-sample optimism of the *rule* is small
(about 1 hit and +0.01 false alarms per person-month). That does **not** cover
the earlier hand-picked revision 1 recommendation (h 5), which was chosen by
eye on the same data. It also does not cover the choice of the grid itself.

### What the evidence supports

- **The detector beats chance at flagging an illness window** (any alert in [−7, +3]): out of sample +26 pp [9, 44].
- **It does not show a lead time that is distinguishable from chance.** Early warning (a run starting 1–7 days before symptoms) occurs in 32 % of episodes against 23 % chance (+8 pp, CI −9 to 27, p 0.12). Fresh runs inside the window are also at chance level (+3 pp).
- **The median lead of 7 days from revision 1 was an artefact.** Those alerts were already running when the window opened, and on this data such alerts are about as common at random times as before an illness.
- **We therefore make no lead-time claim for heart rate alone.** What we can say is that an alert in the days around symptom onset is about 1.4× as likely as at a random time (76 % against 53 %).

### Threshold sweep (excerpt, in-sample)

The full table is in the CLI output (`run --sweep`). FA is false alarms per
person-month, and early is the share of evaluable onsets with a run start in
[−7, −1].

| Alert at | zYellow / zRed | k | h | Hit rate [Wilson] | Fresh | Early | FA healthy | FA pooled |
|---|---|---|---|---|---|---|---|---|
| yellow | 2.0 / 3.0 | 0.5 | 5 | 78 % [63, 88] | 59 % | 32 % | 1.40 | 1.50 |
| yellow | 3.0 / 4.0 | 0.25 | 8 | 76 % [61, 86] | 44 % | 20 % | 0.98 | 0.93 |
| red | 2.0 / 3.0 | 0.25 | 3 | 78 % [63, 88] | 41 % | 32 % | 0.98 | 0.97 |
| **red** | **2.5 / 3.5** | **0.25** | **3** | **78 % [63, 88]** | 41 % | 32 % | **0.95** | **0.93** |
| red | 2.5 / 3.5 | 0.25 | 5 | 73 % [58, 84] | 46 % | 12 % | 0.83 | 0.79 |
| red | 3.0 / 4.0 | 0.25 | 5 | 73 % [58, 84] | 46 % | 12 % | 0.79 | 0.75 |
| red | 2.0 / 3.0 | 0.5 | 5 | 59 % [43, 72] | 41 % | 15 % | 0.99 | 1.00 |
| red | 2.5 / 3.5 | 1.0 | 5 | 44 % [30, 59] | 37 % | 15 % | 0.68 | 0.67 |
| red | 3.0 / 4.0 | 1.0 | 8 | 27 % [16, 42] | 24 % | 10 % | 0.43 | 0.45 |

What the sweep shows:
- **Only one cell meets the false-alarm target** of at most 0.5 per person-month: red, 3.0, k 1.0, h 8, which catches 27 % of illnesses.
- **The CUSUM allowance k matters most.** At the same z and h (red, 2.5, h 5), raising k from 0.25 to 1.0 cuts false alarms from 0.79 to 0.67 per person-month and the hit rate from 73 % to 44 %.
- **Red against yellow at the default parameters** lowers healthy false alarms from 1.40 to 0.99, about −29 %, and costs 19 points of hit rate.
- Neighbouring cells overlap within their Wilson intervals, so the grid cannot separate them.

### Synthetic cohort (sanity check)

The harness also runs without real data (`synthetic`). There are 40 healthy
and 40 ill participants over 180 nights. The ill ones get a resting-HR rise of
4–10 bpm that starts 3 days before onset.

| Setting, alert at red | Hit rate [Wilson] | Early warning | FA / person-month (healthy) |
|---|---|---|---|
| default | 85 % [71, 93] | 25 % | 0.59 |
| selected (2.5 / 0.25 / 3) | 100 % [91, 100] | 45 % | 1.45 |

The synthetic noise model is harsher than real nights, with 2 % outlier nights
and no smoothing. It only checks that the pipeline and metrics behave. It does
not support conclusions about thresholds.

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

For the heart-rate signal. All figures come from the Stanford data. The
second pass below adds one change to this table: a strong signal alone is
yellow from z 4.5, not from red z. The
**in-sample** figures come from choosing on the same 41 onsets; LOPO figures
are out of sample.

| Parameter | Value | Reasoning |
|---|---|---|
| Baseline | 28 nights, 2 most recent and sick nights excluded, ≥ 14 nights | As specified for the engine. The 14-night minimum costs 4 of 61 episodes here. |
| zYellow / zRed | **2.5 / 3.5** | Selected by the rule (in-sample). LOPO picks the same in 116 of 117 folds. |
| CUSUM k | **0.25** | The largest effect in the grid: k 1.0 roughly halves the hit rate. |
| CUSUM h | **3** (the rule's choice) or 5 | h 5 gives 0.79 instead of 0.93 false alarms per person-month for −5 points of hit rate (in-sample, Wilson intervals overlap). Choose h 5 if false alarms matter more. |
| Notify at | **red only**; show yellow passively | Yellow runs at 1.1–1.5 false alarms per person-month. |

Expected out-of-sample performance with HR alone (LOPO):
- **Hit rate: 76 % [61, 86]** against 53 % chance, a lift of **+26 pp [9, 44]**.
- **False alarms: 0.94 per person-month.**
- **Lead time:** none demonstrated. Early warning is +8 pp [−9, 27] over chance, which is not significant.

Against our targets:
- **False alarms: missed by about 2×.** The target is 0.5 per person-month.
- **Lead time: not demonstrated.** We cannot show ≥ 1 day of lead time in a relevant share of cases beyond chance.

Both very likely need the multi-signal engine, where red requires two
independent strong signals (RHR plus respiratory rate or skin temperature).
Always quote hit rates together with the chance column.

## Limitations

- **Selection bias.** The thresholds were chosen on the same 41 onsets the results report. LOPO shows the formal rule is stable, with about 1 hit of optimism, but the grid itself and revision 1's hand-picked h 5 were also shaped by this data. No independent test cohort exists. Phase 2 of the Stanford study (5.5 GB, not downloaded) would be the natural one.
- **Fitbit, not Garmin.** Resting HR here is the median per-minute HR over the Fitbit sleep window, or the low-step night hours for 73 % of nights. Garmin's nightly values and its sleep detection differ.
- **COVID-19 and a few logged other illnesses, not colds.** Colds give a smaller RHR rise, so expect lower hit rates for the Körper-Check's main use case.
- **Heart rate only.** The dataset has no respiratory rate, skin temperature, HRV or SpO₂. The engine's red gate cannot be tested.
- **Small labelled cohort.** 41 evaluable onsets: one onset is about 2.4 points of hit rate, and the Wilson intervals are ±12–15 points wide.
- **Labels are self-reported** symptom and diagnosis dates (shifted). "Healthy" means no illness was reported, not verified.
- **The any-alert lead is censored at +7.** Use the early-warning metric for lead-time questions.
- **The chance model** draws windows on the same participant outside illness windows. Unlabelled illnesses in those windows would inflate chance, so lift is conservative there. Participants with short records have few anchors, and 3 evaluable episodes have none.
- **Reference detector ≠ engine.** The level rules (yellow at h/2, red at zYellow + 1) are this harness's reading of the spec.

## Plugging in the real engine

The adapter is `tool/illness_validation/src/engine_detector.dart`
(`EngineDetector implements IllnessDetector`). Since the engine is merged it
imports `package:openstrap_analytics/garmin.dart` directly; the stub is gone.
`illness_validation.dart run` reports the engine next to the reference
detector (heart rate only, `minReadySignals: 1`).

**Mapping:**
- `NightlyFeatures` maps to `KoerperNight`: the date, the five signals and `markedSick`.
- The engine's damped `light` maps back to verdicts: `learning` and `noData` become "not scored", and green, yellow and red keep their level.

**Verified against the real engine at `ps/koerper-check-engine` HEAD
9282e1c.** The file was copied into a scratch checkout and not committed. The
adapter compiles with the patched import, and `dart analyze` is clean. On the
Stanford heart-rate data (revision 2 features, 38 episodes with a chance
window):

| Engine config | Alert at | Scored participants | Hit rate [Wilson] | Chance | Lift any [95 % CI] | Fresh lift | Early warning vs chance | FA / person-month (healthy, pooled) |
|---|---|---|---|---|---|---|---|---|
| default (`minReadySignals` 2) | any | 0 | — | — | — | — | — | — (always `learning`: HR is the only signal) |
| `minReadySignals: 1` | yellow | 103 | 56 % [41, 70] (23/41) | 24 % | +34 pp [16, 51] | +34 pp [16, 52] | 24 % vs 12 %: +12 pp [−1, 26], p 0.018 | **0.94, 0.98** |
| `minReadySignals: 1` | red | 103 | 0 % [0, 9] | 0 % | 0 | 0 | 0 | 0.00 (red needs two strong signals, by design) |

On HR alone the engine's yellow has a lower raw hit rate than the reference
detector but much lower chance (24 % against 53 %). It therefore shows a
larger lift, and it is the only configuration with a fresh-run lift clearly
above zero. Its early-warning lift is borderline: the CI touches 0.

**Rerun after the engine review fixes (engine merged at 5da4b6b, HEAD of the
engine lane 03b2724).** Those fixes abstain on quantized or constant baselines
and turn a single strong signal at z ≥ redZ yellow instead of green:

| Engine config | Alert at | Hit rate [Wilson] | Chance | Lift any [95 % CI] | Fresh lift | Early warning vs chance | FA / person-month (healthy, pooled) |
|---|---|---|---|---|---|---|---|
| `minReadySignals: 1` | yellow | 66 % [50, 79] (25/38) | 29 % | +37 pp [19, 55], p 0.001 | +37 pp [18, 57] | 26 % vs 15 %: +11 pp [−3, 26], p 0.036 | **1.21, 1.26** |
| `minReadySignals: 1` | red | 0 % | 0 % | 0 | 0 | 0 | 0.00 (by design) |

The lift over chance holds. Yellow now fires more often on healthy nights
(1.21 instead of 0.94 per person-month), because one strong signal far out is
yellow by itself. That is above the target of 0.5 per person-month. It is
acceptable only because yellow never pushes and is worded as "observe". Red,
the only pushed state, cannot be measured on heart rate alone.

The engine defaults were themselves informed by revision 1 of this report,
which used the same data. These numbers are therefore **not independent
out-of-sample evidence** either.

The engine's two-strong-signal red gate cannot be validated here. That needs
data with respiratory rate or skin temperature, i.e. Garmin, Oura or WHOOP
nights with illness labels.

## Second pass: cross-validated thresholds and whole-number sources

This pass asked whether any setting is measurably better than the engine
defaults without fitting the 41 onsets. Selection was always repeated
leave-one-participant-out (LOPO) with the rule "most onsets caught at a pooled
false-alarm cap, ties to fewer false alarms". Differences against the default
carry a paired bootstrap over participants (95 %).

Two engine states appear. The baseline and threshold grids ran on a replica of
the heart-rate path of the engine as it was before whole-unit baselines were
scored in steps; the replica matched that engine on all 17,870 compared night
verdicts. The lone-signal table, its LOPO, the CUSUM h table and the
training-load table were run on the current engine itself
(`minReadySignals: 1`). The whole-unit change moved the Stanford result by one
early warning (10 to 11) and one false-alarm run, so the grids were not
repeated.

### What did not improve

- **Baseline window.** 2,660 combinations of window (14–56 nights), skipped
  nights (0–5), minimum nights (7–21), scale estimator (MAD, SD, mean absolute
  deviation, IQR and three blends) and scale floor. In-sample the best cell
  looks better (28/41 at 1.12 false alarms per person-month). Chosen by LOPO it
  is **worse** than the default: 22/41 at 1.28 (hit rate −20 to −2 pp). The
  28 / 2 / 14 baseline with the MAD stays.
- **Scale estimator at equal false alarms.** With thresholds rescaled so every
  estimator runs at 1.26 false alarms per person-month, all seven catch 25–27
  of 41 onsets. No difference.
- **CUSUM run length and cap.** Dropping the three-rising-nights rule to 2 or 1
  raises false alarms to 1.65 and 2.56 per person-month for 2–3 more onsets.
  The cap (2, 3, 4, none) moves nothing by more than one onset.
- **A separate two-night rule** (z above 1.5–2.5 on two nights in a row) adds
  nothing the CUSUM does not already catch.
- **The target of 0.5 yellow false alarms per person-month.** LOPO at that cap
  holds out 10 of 41 onsets (0.47 false alarms); at 0.75 it is 20 of 41, at
  1.0 it is 25 of 41. Resting HR alone cannot reach the target with a useful
  hit rate.

### What did: the lone strong signal

A strong signal alone used to turn yellow at red z (3.5). For resting HR that
single-night rule is a poor use of the false-alarm budget: alone it catches 12
of 41 onsets at 0.54 false alarms per person-month, while the slow-rise rule
alone catches 23 at 0.98.

| Lone strong z | Onsets caught | Early (run starts −7..−1) | FA / person-month (pooled) |
|---|---|---|---|
| 3.0 | 26/41 | 11 | 1.45 |
| 3.5 (before) | 26/41 | 11 | 1.26 |
| 4.0 | 26/41 | 11 | 1.16 |
| **4.5 (now)** | **26/41** | **11** | **1.08** |
| 5.0 | 24/41 | 10 | 1.06 |
| off | 23/41 | 10 | 0.98 |

From 3.5 to 4.5 the false alarms fall by 0.13 to 0.24 per person-month (healthy
participants: 144 runs to 124 in 117.9 person-months). The alerts at 4.5 are a
subset of those at 3.5, so no onset can be gained and none was lost; the 95 %
upper bound on a loss with 0 of 26 observed is about 11 % of caught onsets.
LOPO over 3.0–7.0 and "off" picks 4.5 in 116 of 117 folds at a cap of 1.1 and
in all 117 from 1.2 upward (held out: 26/41 at 1.08). On the 38 episodes with a
chance window (25 caught, 66 %, as in the rerun table above) chance falls from
29 % to 26 %, so the lift rises from +37 pp [19, 55] to +40 pp [23, 57]. The
engine default is now `loneStrongZ: 4.5`; `redZ` and the red rules are
untouched.

The cost shows in the synthetic cohort below: the first alert of a strong
illness comes about 0.1 nights later with a resting-HR spread of 2 bpm, and up
to half a night later for a person whose resting HR barely moves (there z 4 is
+4 bpm, and that first night is now green).

### A trade-off left as an option: CUSUM h 3

| Setting | Onsets caught | Early | Early vs chance | Median lead of a fresh run | FA / person-month |
|---|---|---|---|---|---|
| lone 4.5, h 5 (default) | 26/41 | 11 (27 %) | +16 pp [2, 31] | 0 d | 1.08 |
| lone 4.5, h 4 | 27/41 | 12 (29 %) | | 0 d | 1.23 |
| lone 4.5, **h 3** | 27/41 | **17 (41 %)** | **+26 pp [9, 44]** | **2 d** | **1.34** |

Counts are out of all 41 evaluable onsets; "vs chance" is on the 38 episodes
with a chance window. h 3 is the only setting here with a lead time clearly
above chance: 6 more onsets warned at least a day ahead (+5 to +26 pp against
lone 3.5 with h 5) for 0.00 to +0.16 false alarms per person-month against
that old default, or +0.26 against the new one. LOPO with h free and ties
broken by early warnings picks h 3 in 113 of 117 folds once the cap allows
1.35 (held out: 27/41, 17 early, 1.33). h 4 does not hold up: chosen for its
extra onset, it holds out 26/41 at 1.23.

h 3 stays an option (`cusumH: 3`) rather than the default: yellow is already
at twice the 0.5 target, and whole-number resting HR (Garmin) is not the
Fitbit minute median used here.

### Training-load confounder, with steps as the load

Stanford has no workouts, so the previous day's step total stood in as the
load (8,658 of 8,858 nights have one; every day then counts as a training
day). A day at 1.5× the personal 28-day median (13 % of nights) raises the
next night's resting-HR z by 0.18 ± 0.12, at 2× (4 % of nights) by
0.33 ± 0.20, and nights above z 2.5 go from 5.1 % to 8.1 % and 12.0 %. The
premise holds, but the effect is small next to a whole light level:

| Load ratio | Onsets caught | FA / person-month (pooled) |
|---|---|---|
| no load | 26/41 | 1.08 |
| 1.25 | 21/41 | 0.92 |
| 1.5 (default) | 23/41 | 1.07 |
| 2.0 | 25/41 | 1.04 |
| 3.0 | 26/41 | 1.09 |

With a load on every day, damping at 1.5 cost 3 onsets for 0.01 false alarms.
Steps are not training load, and a caller that passes workout energy on
workout days only feeds a different distribution, so this does not test the
real input; the default ratio is unchanged. It does say that a load known for
every day should use a ratio of 2 or more.

### Whole-number sources: a check of the one-step scale

Garmin reports respiratory rate, resting HR, HRV and SpO₂ as whole numbers. A
steady sleeper's respiratory rate reads 13, 13, 14, 13, ...: MAD 0, SD about
half a step. The engine used to abstain on such a baseline. Respiratory rate
is one of three strong signals and red needs two, so a watch without skin
temperature could not reach red at all. The engine now scores such a baseline
with a scale of at least one step, centred on the grouped-data median.

Synthetic check (400 people × 150 nights, independent AR(1) Gaussian noise,
whole-number reporting, no skin temperature; illness = 5 nights of respiratory
rate, resting HR and HRV shifted together; moderate = +2.5 br/min, +5 bpm,
HRV −20 %; strong = +4 br/min, +8 bpm, HRV −30 %):

| True resp SD | True RHR SD | Engine | Resp evaluated | Healthy alert runs / month | Healthy red runs / month | Red, moderate illness | Red, strong illness |
|---|---|---|---|---|---|---|---|
| 0.25–0.6 | 2.0 | abstaining (before) | 0 % | 0.97 | 0.000 | 0 % | 0 % |
| 0.25 | 2.0 | one-step scale | 100 % | 0.91 | 0.000 | 26 % | 94 % |
| 0.4 | 2.0 | one-step scale | 100 % | 0.91 | 0.000 | 26 % | 94 % |
| 0.6 | 2.0 | one-step scale | 100 % | 0.91 | 0.000 | 24 % | 91 % |
| 0.4 | 0.8 | one-step scale | 100 % | 0.17 | 0.000 | 45 % | 100 % |
| 0.4 | 0.4 | one-step scale | 100 % | 0.01 | 0.000 | 47 % | 100 % |

(The healthy alert runs are 0.96 with the lone rule at 3.5 and 0.91 at 4.5;
the red columns do not depend on it.) A mild illness (+1.5 br/min, +3 bpm,
HRV −10 %) reaches red in 0 % and some alert in about 70 %. Two things this
shows: red is reachable from whole numbers without firing on noise, and a
resting HR that barely moves (SD 0.4 bpm, almost every night the same value)
does not drift the CUSUM into false slow rises. Rounding still costs
sensitivity: the same moderate illness reported without rounding reaches red
in 53–59 %.

The noise is Gaussian with no late or alcohol nights, so the false-alarm
figures are a lower bound, and the illness shapes are assumptions, not data.
**Red remains unvalidated against labelled illness.**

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
