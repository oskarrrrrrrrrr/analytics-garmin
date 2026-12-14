// Körper-Check validation harness (research use only).
//
//   dart run tool/illness_validation/illness_validation.dart extract \
//       --raw ~/data/illness-validation/stanford/COVID-19-Wearables \
//       --out ~/data/illness-validation/derived/nights.csv
//
//   dart run tool/illness_validation/illness_validation.dart run \
//       --nights ~/data/illness-validation/derived/nights.csv \
//       --labels ~/data/illness-validation/labels/labels.csv [--sweep]
//
//   dart run tool/illness_validation/illness_validation.dart synthetic [--sweep]
//
// Prints aggregated metrics only (no per-participant rows). Keep every input
// and derived file under ~/data/illness-validation/, never in the repository.

import 'dart:io';

import 'src/metrics.dart';
import 'src/model.dart';
import 'package:openstrap_analytics/garmin.dart' show KoerperCheckConfig;

import 'src/engine_detector.dart';
import 'src/reference_detector.dart';
import 'src/stanford.dart';
import 'src/synthetic.dart';

void main(List<String> args) {
  if (args.isEmpty) {
    _usage();
    exit(2);
  }
  final opts = <String, String>{};
  for (var i = 1; i < args.length; i++) {
    final a = args[i];
    if (!a.startsWith('--')) continue;
    final key = a.substring(2);
    if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
      opts[key] = args[++i];
    } else {
      opts[key] = 'true';
    }
  }
  switch (args.first) {
    case 'extract':
      _extract(opts);
    case 'run':
      final nights = readNights(File(_req(opts, 'nights')));
      final labels = readLabels(File(_req(opts, 'labels')));
      _report(buildParticipants(nights, labels), opts);
    case 'synthetic':
      _report(
          syntheticCohort(seed: int.tryParse(opts['seed'] ?? '') ?? 7), opts);
    default:
      _usage();
      exit(2);
  }
}

String _req(Map<String, String> opts, String key) {
  final v = opts[key];
  if (v == null) {
    stderr.writeln('missing --$key');
    exit(2);
  }
  return v;
}

void _usage() => stderr.writeln(
    'usage: illness_validation.dart extract --raw DIR --out NIGHTS.csv\n'
    '       illness_validation.dart run --nights NIGHTS.csv --labels LABELS.csv [--sweep]\n'
    '       illness_validation.dart synthetic [--seed N] [--sweep]');

void _extract(Map<String, String> opts) {
  final dir = Directory(_req(opts, 'raw'));
  final groups = groupFiles(dir);
  final ids = groups.keys.toList()..sort();
  final rows = <NightRow>[];
  var i = 0;
  for (final id in ids) {
    rows.addAll(extractParticipant(id, groups[id]!));
    i++;
    if (i % 10 == 0) stderr.writeln('  $i/${ids.length} participants');
  }
  final out = File(_req(opts, 'out'))..parent.createSync(recursive: true);
  writeNights(out, rows);
  final sleep = rows.where((r) => r.source == 'sleep').length;
  stdout.writeln('participants: ${ids.length}, nights: ${rows.length} '
      '(sleep window: $sleep, low-step fallback: ${rows.length - sleep})');
}

void _report(List<Participant> ps, Map<String, String> opts) {
  final withNights = ps.where((p) => p.nights.isNotEmpty).toList();
  final perms = int.tryParse(opts['permutations'] ?? '') ?? 1000;
  final faCap = double.tryParse(opts['fa-cap'] ?? '') ?? 1.0;
  final positives = withNights.where((p) => p.onsets.isNotEmpty).length;
  final healthy = withNights.where((p) => p.healthy).length;
  final undated = withNights.length - positives - healthy;
  final nights = withNights.fold<int>(0, (a, p) => a + p.nights.length);
  stdout.writeln('participants with ≥1 night: ${withNights.length} '
      '(positives with onset date: $positives, healthy: $healthy, '
      'labelled-ill without date: $undated), nights: $nights, '
      'onsets: ${withNights.fold<int>(0, (a, p) => a + p.onsets.length)}');

  // Full grid: needed for the sweep and for leave-one-participant-out.
  final grid = <GridCell>[];
  final cellParams = <(AlertLevel, ReferenceParams)>[];
  for (final level in [AlertLevel.yellow, AlertLevel.red]) {
    for (final z in [1.5, 2.0, 2.5, 3.0]) {
      for (final k in [0.25, 0.5, 1.0]) {
        for (final h in [3.0, 5.0, 8.0]) {
          final p = ReferenceParams(zYellow: z, cusumK: k, cusumH: h);
          grid.add(GridCell(
              '${level.name} ${p.label}',
              participantStats(withNights, ReferenceHrDetector(p),
                  alertAt: level)));
          cellParams.add((level, p));
        }
      }
    }
  }
  final scored = aggregate(grid.first.stats).scoredParticipants;
  stdout.writeln('participants with ≥1 scored night: $scored');

  void block(String title, List<ParticipantStat> stats) {
    final r = aggregate(stats);
    stdout.writeln('\n## $title');
    _printResult(r);
    stdout.writeln('| lead metric | episodes | hits | hit rate [Wilson 95 %] '
        '| chance | lift [95 % CI] | p (perm.) | median lead | lead ≥1 d |');
    stdout.writeln('|---|---|---|---|---|---|---|---|---|');
    for (final m in WindowMode.values) {
      final c = chanceFromStats(stats, mode: m, permutations: perms);
      stdout.writeln('| ${m.name} | ${c.episodes} | ${c.hits} '
          '| ${pct(c.observed)} ${ci(c.observedCi)} | ${pct(c.chance)} '
          '| ${fmt(c.lift * 100, 0)} pp [${fmt(c.ciLow * 100, 0)}, '
          '${fmt(c.ciHigh * 100, 0)}] | ${fmt(c.pValue, 3)} '
          '| ${fmt(c.medianLead, 1)} | ${pct(c.shareLeadAtLeast(1))} |');
    }
  }

  for (final (label, params) in [
    ('default', const ReferenceParams()),
    ('recommended (IN-SAMPLE choice)', recommendedParams),
  ]) {
    for (final level in [AlertLevel.yellow, AlertLevel.red]) {
      block(
          '$label ${params.label}, alert at ${level.name}',
          participantStats(withNights, ReferenceHrDetector(params),
              alertAt: level));
    }
  }

  // The real Körper-Check engine on heart rate alone. Stanford has no
  // respiration or skin temperature, so one ready signal is enough to leave
  // learning; red stays unreachable by design (it needs two strong signals).
  const engine = EngineDetector(KoerperCheckConfig(minReadySignals: 1));
  for (final level in [AlertLevel.yellow, AlertLevel.red]) {
    block(
        'Körper-Check engine (HR only, minReadySignals 1), alert at '
        '${level.name}',
        participantStats(withNights, engine, alertAt: level));
  }

  final lopo = leaveOneParticipantOut(grid, faCap: faCap);
  stdout.writeln('\n## leave-one-participant-out (rule: max hit rate with '
      'pooled FA ≤ $faCap/person-month)');
  stdout.writeln('in-sample choice of the same rule: ${lopo.inSampleChoice}');
  stdout.writeln('choices across ${lopo.heldOut.length} folds: '
      '${lopo.chosenCount.entries.map((e) => '${e.key}: ${e.value}').join('; ')}');
  final inIdx = grid.indexWhere((c) => c.label == lopo.inSampleChoice);
  block('in-sample, rule choice ${grid[inIdx].label}', grid[inIdx].stats);
  block('out-of-sample (LOPO held-out)', lopo.heldOut);

  if (opts['sweep'] == 'true') {
    stdout.writeln('\n## sweep (reference RHR detector, IN-SAMPLE)');
    stdout.writeln('| alert | zYellow | k | h | evaluable | hit rate [Wilson] '
        '| fresh hit | early (≥1 d) | FA/month healthy | FA/month positives '
        '| FA/month pooled |');
    stdout.writeln('|---|---|---|---|---|---|---|---|---|---|---|');
    for (var i = 0; i < grid.length; i++) {
      final (level, p) = cellParams[i];
      final r = aggregate(grid[i].stats);
      stdout.writeln('| ${level.name} | ${p.zYellow} | ${p.cusumK} '
          '| ${p.cusumH.toStringAsFixed(0)} | ${r.evaluableOnsets} '
          '| ${pct(r.hitRate)} ${ci(r.hitRateCi)} | ${pct(r.freshHitRate)} '
          '| ${pct(r.earlyRate)} | ${fmt(r.healthyFaPerMonth)} '
          '| ${fmt(r.positiveFaPerMonth)} | ${fmt(r.pooledFaPerMonth)} |');
    }
  }
}

void _printResult(EvalResult r) {
  stdout.writeln('onsets: ${r.onsets}, evaluable (≥1 scored night in '
      '[-7,+3]): ${r.evaluableOnsets}, hits: ${r.hits} '
      '(hit rate ${pct(r.hitRate)} ${ci(r.hitRateCi)}), fresh-run hits: '
      '${r.freshHits}, early (run start in [-7,-1]): ${r.earlyHits} '
      '(${pct(r.earlyRate)} ${ci(r.earlyRateCi)})');
  stdout.writeln('not evaluable: ${r.onsets - r.evaluableOnsets} '
      '(no night before the window: ${r.notEvalNoHistory}, no night in the '
      'window: ${r.notEvalNoNightInWindow}, baseline not ready: '
      '${r.notEvalBaselineNotReady})');
  stdout.writeln('lead (any) median ${fmt(r.medianLead, 1)}, histogram '
      '${r.leadHistogram.entries.map((e) => '${e.key}:${e.value}').join(' ')}; '
      'lead (fresh) median ${fmt(r.medianFreshLead, 1)}');
  stdout.writeln(
      'false alarms/person-month: healthy ${fmt(r.healthyFaPerMonth)} '
      '(${r.healthyFalseAlarms} over ${fmt(r.healthyNights / daysPerMonth, 1)} '
      'person-months), positives outside illness windows '
      '${fmt(r.positiveFaPerMonth)} (${r.positiveFalseAlarms} over '
      '${fmt(r.positiveNights / daysPerMonth, 1)} person-months), pooled '
      '${fmt(r.pooledFaPerMonth)}');
}
