// Measurement tool, not a test: the synthetic corpora behind the low-heart-rate
// RSA respiratory-rate change. Seeded, no I/O except print. Run it on main and
// on the branch and diff the output:
//
//   cp tool/rsa_alias_corpus.dart tool/rsa_alias_corpus_run.dart   # untracked copy
//   dart run tool/rsa_alias_corpus_run.dart > /tmp/rsa_branch.txt
//   git switch main   # this file is new here, the untracked copy stays
//   dart run tool/rsa_alias_corpus_run.dart > /tmp/rsa_main.txt
//   diff /tmp/rsa_main.txt /tmp/rsa_branch.txt
//
// It only calls `correctRr` and `rsaRespRate`, so it runs on both revisions.
// One line per night: corpus, parameters, the night's median true rate, then
// the published rate or ABSENT and, when published and off by more than
// 2 br/min, WRONG. A summary per corpus closes the output.
//
// flat    : constant heart rate 36–75 bpm × true 8–30 br/min, rate wandering
//           ±1 br/min, RSA amplitude falling with rate (Hirsch & Bishop 1981),
//           LF wave, beat noise; 90 min, 4 seeds (784 nights)
// drift   : 3 h, heart rate drifting ±3 bpm with +6 bpm REM surges, HR 40–55 ×
//           true 8–30, breathing independent of HR or rising 0.3 br/min per
//           bpm, 2 seeds (392 nights). The slow-heart-half check was found on
//           this corpus.
// heldout : a different night model written after the design was settled —
//           6 h, slower drift, a deep-sleep dip, +8 bpm REM, breathing/HR
//           coupling −0.1/0.15/0.4, irregular breathing, HR 37–52 × true
//           9–29, unseen seeds (504 nights)
// nobreath: the drift model with no RSA, HR 40–55, 4 seeds (16 nights) — must
//           publish nothing
// coupled : the drift model with breathing rising 0.5–1.5 br/min per bpm of
//           heart rate, HR 40–55 × true 10–28, 2 seeds (140 nights per
//           coupling). Past 0.5 a fold (slope 1 − k) looks more like breathing
//           than breathing does (slope k); this corpus measures what the
//           heart-rate tracking test then publishes. One summary per coupling.
// under39 : the drift model at HR 31–36.5 × true 10–18, 2 seeds (40 nights):
//           below ~39 bpm nothing in the band is free of aliasing and the
//           night is withheld before the tracking test runs
// blocks  : heart rate switching between two levels every 150 s, so every
//           5-min sub-window mixes both; 42/56, 44/58, 46/62 bpm × true
//           12–28, 2 seeds (54 nights). The sub-window's median beat interval
//           then describes only one of the two levels.
//
// The corpora below check the beat-level phase test (`rsaPhaseTracking`): its
// constants were fixed on the ones above before these were run. The choice to
// require it IN ADDITION to the heart-rate slope, not instead of it, was made
// on the jitter corpora. `hrv*` use a second night model (`hrvNight`): 4 h,
// an LF band of three beating sinusoids near 0.1 Hz, two VLF waves, Gaussian
// beat noise, ramped REM surges; HR 40–52 × true 11–27.
//
// heldout-coupled : the heldout model with breathing rising 0.6–1.3 br/min
//           per bpm, seed 20 (84 nights per coupling)
// hrv     : breathing independent of HR or rising 0.3, 2 seeds (180 nights)
// hrv-arousal : hrv plus arousals every 7–15 min (+10 bpm and +3 br/min,
//           decaying over 15 s), 1 seed (90 nights)
// hrv-coupled : breathing rising 0.6–1.3 br/min per bpm with the SLOW heart
//           rate, 2 seeds (90 nights per coupling)
// hrv-quiet : almost no fast heart-rate variability (LF 3 ms, VLF 3 ms, noise
//           2 ms), coupling 0 or 1 (45 nights each): the phase test's lever
//           arm nearly gone
// hrv-fastk : breathing follows the FAST heart rate too (LF and VLF), 1 br/min
//           per bpm (45 nights). The stated limit of the phase test: here the
//           fold is again the reading that does not follow the heart.
// hrv-jitter : beat-DETECTION error of 10 or 25 ms on every beat time,
//           coupling 0 or 1 (45 nights each)
// hrv-lowhrv-jitter15 : LF 8 ms, VLF 6 ms, noise 3 ms with 15 ms detection
//           error, coupling 0 or 1 (45 nights each): error as large as the
//           variability the phase test reads
//
// "In claim" below means a true rate under 29.5 br/min: the module states it
// cannot see a true rate at or above 30 (`respHiHz`).
//
// The full run is ~3,800 nights and takes tens of minutes on one core
// (compile it: `dart compile exe tool/rsa_alias_corpus.dart -o
// /tmp/rsa_corpus`). Arguments select corpora by name, each a regular
// expression matched against the whole name, so several processes can share
// the work: `/tmp/rsa_corpus 'hrv-coupled-.*' 'hrv-quiet-.*'`. The lines of a
// corpus do not depend on which others ran.
import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart';

typedef Night = ({List<double> nn, List<double> t, double trueMed});

double _median(List<double> v) => (v..sort())[v.length ~/ 2];

Night flatNight(int hr, int br, int seed) {
  final r = math.Random(hr * 1000 + br * 10 + seed);
  final meanRr = 60000.0 / hr;
  final nn = <double>[], t = <double>[], brs = <double>[];
  var clock = 0.0, phase = r.nextDouble() * 6.28, prevS = 0.0;
  while (clock < 90 * 60 * 1000) {
    final s = clock / 1000;
    final b = br + 1.0 * math.sin(2 * math.pi * s / 1200 + seed);
    brs.add(b);
    phase += 2 * math.pi * (b / 60) * (s - prevS);
    prevS = s;
    final v = meanRr +
        (50 * 12 / br) * math.sin(phase) +
        20 * math.sin(2 * math.pi * 0.08 * s + seed) +
        (r.nextDouble() - .5) * 16;
    clock += v;
    nn.add(v);
    t.add(clock);
  }
  return (nn: nn, t: t, trueMed: _median(brs));
}

Night driftNight(double hr0, double br0, double k, int seed,
    {bool rsa = true}) {
  final r =
      math.Random(seed * 7919 + (hr0 * 100).round() + (br0 * 10).round());
  final phi = r.nextDouble() * 6.28;
  final nn = <double>[], t = <double>[], brs = <double>[];
  var clock = 0.0, phase = 0.0, prev = 0.0;
  while (clock < 3 * 3600 * 1000) {
    final s = clock / 1000;
    final rem = (s % 5400) > 3600 && (s % 5400) < 4800 ? 6.0 : 0.0;
    final hr = hr0 + 3 * math.sin(2 * math.pi * s / 5400 + phi) + rem;
    final br =
        br0 + k * (hr - hr0) + 0.7 * math.sin(2 * math.pi * s / 1300 + phi);
    brs.add(br);
    phase += 2 * math.pi * (br / 60) * (s - prev);
    prev = s;
    final v = 60000 / hr +
        (rsa ? (600 / br) * math.sin(phase) : 0) +
        20 * math.sin(2 * math.pi * 0.08 * s + phi) +
        (r.nextDouble() - .5) * 16;
    clock += v;
    nn.add(v);
    t.add(clock);
  }
  return (nn: nn, t: t, trueMed: _median(brs));
}

Night blockNight(double hrA, double hrB, double br0, int seed) {
  final r =
      math.Random(seed * 31 + (hrA * 10).round() + 150 + (br0 * 3).round());
  final phi = r.nextDouble() * 6.28;
  final nn = <double>[], t = <double>[], brs = <double>[];
  var clock = 0.0, phase = 0.0, prev = 0.0;
  while (clock < 3 * 3600 * 1000) {
    final s = clock / 1000;
    final hr = ((s ~/ 150) % 2 == 0) ? hrA : hrB;
    final br = br0 + 0.5 * math.sin(2 * math.pi * s / 1300);
    brs.add(br);
    phase += 2 * math.pi * (br / 60) * (s - prev);
    prev = s;
    final v = 60000 / hr +
        (600 / br) * math.sin(phase) +
        20 * math.sin(2 * math.pi * 0.08 * s + phi) +
        (r.nextDouble() - .5) * 16;
    clock += v;
    nn.add(v);
    t.add(clock);
  }
  return (nn: nn, t: t, trueMed: _median(brs));
}

Night heldOutNight(double hr0, double br0, double k, int seed) {
  final r = math.Random(seed * 104729 +
      (hr0 * 1000).round() +
      (br0 * 37).round() +
      (k * 1e4).round());
  final phi = r.nextDouble() * 6.28;
  final nn = <double>[], t = <double>[], brs = <double>[];
  var clock = 0.0, phase = 0.0, prev = 0.0, brNoise = 0.0;
  while (clock < 6 * 3600 * 1000) {
    final s = clock / 1000;
    final cyc = s % 5400;
    final rem = (cyc > 4200 && cyc < 5300 && s > 5400) ? 8.0 : 0.0;
    final deep = (cyc > 1200 && cyc < 2800) ? -2.5 : 0.0;
    final hr = hr0 + 2 * math.sin(2 * math.pi * s / 9000 + phi) + rem + deep;
    brNoise = 0.995 * brNoise + 0.08 * (r.nextDouble() - .5);
    final br = math.max(6.0, br0 + k * (hr - hr0) + brNoise * 6);
    brs.add(br);
    phase += 2 * math.pi * (br / 60) * (s - prev);
    prev = s;
    final amp = (700 / br) * (0.7 + 0.3 * math.sin(2 * math.pi * s / 2000));
    final v = 60000 / hr +
        amp * math.sin(phase) +
        25 * math.sin(2 * math.pi * 0.07 * s + phi) +
        (r.nextDouble() - .5) * 20;
    clock += v;
    nn.add(v);
    t.add(clock);
  }
  return (nn: nn, t: t, trueMed: _median(brs));
}

double _gauss(math.Random r) {
  final u = math.max(r.nextDouble(), 1e-12), v = r.nextDouble();
  return math.sqrt(-2 * math.log(u)) * math.cos(2 * math.pi * v);
}

/// The second night model. [k] couples breathing to the SLOW heart rate
/// (drift and REM), [fastK] to the fast (LF + VLF) deviation as well.
/// [jitterMs] is a beat-detection error: each beat time is read off by an
/// independent error, so adjacent intervals share it with opposite sign.
Night hrvNight(double hr0, double br0, double k, int seed,
    {double lfMs = 30,
    double vlfMs = 20,
    double noiseMs = 8,
    double fastK = 0,
    bool arousals = false,
    double jitterMs = 0,
    double hours = 4}) {
  final r = math.Random(seed * 15485863 +
      (hr0 * 100).round() * 31 +
      (br0 * 10).round() * 7 +
      (k * 100).round() * 3 +
      (fastK * 10).round());
  double ph() => r.nextDouble() * 2 * math.pi;
  final p1 = ph(), p2 = ph(), pl = [ph(), ph(), ph()], pv = [ph(), ph()];
  final pa = ph();
  final ar = <double>[];
  if (arousals) {
    var at = 300 + r.nextDouble() * 400;
    while (at < hours * 3600) {
      ar.add(at);
      at += 400 + r.nextDouble() * 500;
    }
  }
  final nn = <double>[], t = <double>[], brs = <double>[];
  var clock = 0.0, phase = 0.0, prev = 0.0, brNoise = 0.0;
  while (clock < hours * 3600 * 1000) {
    final s = clock / 1000;
    final cyc = s % 5400;
    var rem = 0.0;
    if (cyc > 3900 && cyc < 5000) {
      rem = 7.0 * math.min(1.0, math.min((cyc - 3900) / 60, (5000 - cyc) / 60));
    }
    final hrSlow = hr0 + 2.5 * math.sin(2 * math.pi * s / 6300 + p1) + rem;
    var arBpm = 0.0;
    for (final a in ar) {
      if (s >= a && s < a + 90) arBpm += 10 * math.exp(-(s - a) / 15);
    }
    final lf = lfMs /
        1.7 *
        (math.sin(2 * math.pi * 0.085 * s + pl[0]) +
            math.sin(2 * math.pi * 0.1 * s + pl[1]) +
            math.sin(2 * math.pi * 0.115 * s + pl[2]));
    final vlf = vlfMs * math.sin(2 * math.pi * 0.02 * s + pv[0]) +
        0.6 * vlfMs * math.sin(2 * math.pi * 0.033 * s + pv[1]);
    final base = 60000 / (hrSlow + arBpm);
    final fastDevBpm = 60000 / (base + lf + vlf) - (hrSlow + arBpm);
    brNoise = 0.995 * brNoise + 0.06 * (r.nextDouble() - .5);
    final br = math.max(
        6.0,
        br0 +
            k * (hrSlow - hr0) +
            0.3 * arBpm +
            fastK * fastDevBpm +
            0.6 * math.sin(2 * math.pi * s / 1700 + p2) +
            brNoise * 4);
    brs.add(br);
    phase += 2 * math.pi * (br / 60) * (s - prev);
    prev = s;
    final amp =
        (650 / br) * (0.75 + 0.25 * math.sin(2 * math.pi * s / 2300 + pa));
    final v = base + lf + vlf + amp * math.sin(phase) + noiseMs * _gauss(r);
    clock += v;
    nn.add(v);
    t.add(clock);
  }
  if (jitterMs > 0) {
    final tj = [for (final x in t) x + jitterMs * _gauss(r)];
    final nj = <double>[tj.first];
    for (var i = 1; i < tj.length; i++) {
      nj.add(tj[i] - tj[i - 1]);
    }
    return (nn: nj, t: tj, trueMed: _median(brs));
  }
  return (nn: nn, t: t, trueMed: _median(brs));
}

class _Tally {
  int nights = 0, published = 0, wrong = 0, wrongInClaim = 0;
  int normal = 0, normalPublished = 0;
}

final _tallies = <String, _Tally>{};
var _only = <RegExp>[];

bool _wanted(String corpus) =>
    _only.isEmpty || _only.any((re) => re.hasMatch(corpus));

void run(String corpus, String params, Night Function() make) {
  if (!_wanted(corpus)) return;
  final x = make();
  final c = correctRr(x.nn, rrTsMs: x.t);
  final m =
      rsaRespRate(c.nn, c.nnTimesMs, artifactFraction: 1 - c.cleanFraction);
  final t = _tallies.putIfAbsent(corpus, _Tally.new);
  t.nights++;
  final normal = x.trueMed >= 12 && x.trueMed <= 20;
  if (normal) t.normal++;
  var out = 'ABSENT';
  if (m.present) {
    t.published++;
    if (normal) t.normalPublished++;
    out = m.value!.brpm!.toStringAsFixed(2);
    if ((m.value!.brpm! - x.trueMed).abs() > 2) {
      t.wrong++;
      if (x.trueMed < 29.5) t.wrongInClaim++;
      out += ' WRONG';
    }
  }
  print('$corpus $params true ${x.trueMed.toStringAsFixed(2)} -> $out');
}

void main(List<String> args) {
  _only = [for (final a in args) RegExp('^(?:$a)\$')];
  for (final hr in [36, 40, 42, 44, 45, 46, 48, 50, 52, 55, 58, 60, 65, 75]) {
    for (final br in [8, 10, 12, 13, 14, 15, 16, 18, 20, 22, 24, 26, 28, 30]) {
      for (var seed = 0; seed < 4; seed++) {
        run('flat', 'hr $hr br $br seed $seed', () => flatNight(hr, br, seed));
      }
    }
  }
  for (final hr in [40.0, 42.0, 44.0, 46.0, 48.0, 50.0, 55.0]) {
    for (final br in [8.0, 10.0, 12.0, 13.0, 14.0, 15.0, 16.0, 18.0, 20.0,
        22.0, 24.0, 26.0, 28.0, 30.0]) {
      for (final k in [0.0, 0.3]) {
        for (var seed = 0; seed < 2; seed++) {
          run('drift', 'hr $hr br $br k $k seed $seed',
              () => driftNight(hr, br, k, seed));
        }
      }
    }
  }
  for (final hr in [37.0, 39.0, 41.0, 43.0, 45.0, 47.0, 52.0]) {
    for (final br in [9.0, 11.0, 13.0, 14.0, 15.0, 17.0, 19.0, 21.0, 23.0,
        25.0, 27.0, 29.0]) {
      for (final k in [-0.1, 0.15, 0.4]) {
        for (var seed = 10; seed < 12; seed++) {
          run('heldout', 'hr $hr br $br k $k seed $seed',
              () => heldOutNight(hr, br, k, seed));
        }
      }
    }
  }
  for (final hr in [40.0, 44.0, 48.0, 55.0]) {
    for (var seed = 0; seed < 4; seed++) {
      run('nobreath', 'hr $hr seed $seed',
          () => driftNight(hr, 14, 0, seed, rsa: false));
    }
  }
  for (final k in [0.5, 0.6, 0.75, 1.0, 1.5]) {
    for (final hr in [40.0, 42.0, 44.0, 46.0, 48.0, 50.0, 55.0]) {
      for (final br in [10.0, 12.0, 14.0, 16.0, 18.0, 20.0, 22.0, 24.0, 26.0,
          28.0]) {
        for (var seed = 0; seed < 2; seed++) {
          run('coupled-k$k', 'hr $hr br $br seed $seed',
              () => driftNight(hr, br, k, seed));
        }
      }
    }
  }
  for (final hr in [31.0, 33.0, 35.0, 36.5]) {
    for (final br in [10.0, 12.0, 14.0, 16.0, 18.0]) {
      for (var seed = 0; seed < 2; seed++) {
        run('under39', 'hr $hr br $br seed $seed',
            () => driftNight(hr, br, 0, seed));
      }
    }
  }
  for (final (a, b) in [(42.0, 56.0), (44.0, 58.0), (46.0, 62.0)]) {
    for (final br in [12.0, 14.0, 16.0, 18.0, 20.0, 22.0, 24.0, 26.0, 28.0]) {
      for (var seed = 0; seed < 2; seed++) {
        run('blocks', 'hr $a/$b br $br seed $seed',
            () => blockNight(a, b, br, seed));
      }
    }
  }
  for (final k in [0.6, 0.8, 1.0, 1.3]) {
    for (final hr in [37.0, 39.0, 41.0, 43.0, 45.0, 47.0, 52.0]) {
      for (final br in [9.0, 11.0, 13.0, 14.0, 15.0, 17.0, 19.0, 21.0, 23.0,
          25.0, 27.0, 29.0]) {
        run('heldout-coupled-k$k', 'hr $hr br $br seed 20',
            () => heldOutNight(hr, br, k, 20));
      }
    }
  }
  const hrvHr = [40.0, 43.0, 46.0, 49.0, 52.0];
  const hrvBr = [11.0, 13.0, 15.0, 17.0, 19.0, 21.0, 23.0, 25.0, 27.0];
  void hrv(String corpus, Night Function(double hr, double br) make,
      [String seed = '']) {
    for (final hr in hrvHr) {
      for (final br in hrvBr) {
        run(corpus, 'hr $hr br $br$seed', () => make(hr, br));
      }
    }
  }

  for (final k in [0.0, 0.3]) {
    for (var seed = 30; seed < 32; seed++) {
      hrv('hrv', (hr, br) => hrvNight(hr, br, k, seed), ' k $k seed $seed');
    }
    hrv('hrv-arousal', (hr, br) => hrvNight(hr, br, k, 40, arousals: true),
        ' k $k seed 40');
  }
  for (final k in [0.6, 0.8, 1.0, 1.3]) {
    for (var seed = 30; seed < 32; seed++) {
      hrv('hrv-coupled-k$k', (hr, br) => hrvNight(hr, br, k, seed),
          ' seed $seed');
    }
  }
  for (final k in [0.0, 1.0]) {
    hrv(
        'hrv-quiet-k$k',
        (hr, br) => hrvNight(hr, br, k, 50, lfMs: 3, vlfMs: 3, noiseMs: 2),
        ' seed 50');
  }
  hrv('hrv-fastk', (hr, br) => hrvNight(hr, br, 1.0, 60, fastK: 1.0),
      ' k 1.0 fastK 1.0 seed 60');
  for (final k in [0.0, 1.0]) {
    for (final j in [10.0, 25.0]) {
      hrv('hrv-jitter$j-k$k', (hr, br) => hrvNight(hr, br, k, 70, jitterMs: j),
          ' seed 70');
    }
    hrv(
        'hrv-lowhrv-jitter15-k$k',
        (hr, br) => hrvNight(hr, br, k, 80,
            lfMs: 8, vlfMs: 6, noiseMs: 3, jitterMs: 15),
        ' seed 80');
  }
  print('');
  _tallies.forEach((corpus, t) => print('SUMMARY $corpus: nights ${t.nights}, '
      'published ${t.published}, normal 12–20 br/min published '
      '${t.normalPublished}/${t.normal}, wrong (> 2 br/min) ${t.wrong}, '
      'of them in claim (true < 29.5) ${t.wrongInClaim}'));
}
