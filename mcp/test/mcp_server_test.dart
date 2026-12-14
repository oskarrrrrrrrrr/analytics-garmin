// Protocol-level tests: a raw JSON-RPC client talks to HealthMcpServer over
// an in-memory channel, exactly as Claude would over stdio.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:health_mcp/health_mcp.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/fixtures.dart';

class RpcClient {
  final StreamController<String> _toServer = StreamController();
  final StreamController<String> _fromServer = StreamController();
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  var _id = 0;
  late final HealthMcpServer server;

  RpcClient(HealthService service) {
    server = HealthMcpServer(
        StreamChannel.withCloseGuarantee(_toServer.stream, _fromServer.sink), service);
    _fromServer.stream.listen((raw) {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final id = m['id'];
      if (id is int && !m.containsKey('method')) _pending.remove(id)?.complete(m);
    });
  }

  Future<Map<String, dynamic>> request(String method, [Map<String, Object?>? params]) {
    final id = ++_id;
    final c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    _toServer.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, if (params != null) 'params': params}));
    return c.future.timeout(const Duration(minutes: 2));
  }

  void notify(String method) => _toServer.add(jsonEncode({'jsonrpc': '2.0', 'method': method}));

  Future<void> initialize() async {
    final r = await request('initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': {},
      'clientInfo': {'name': 'test', 'version': '0'},
    });
    expect(r['result']['serverInfo']['name'], 'health-mcp');
    notify('notifications/initialized');
  }

  /// tools/call -> decoded JSON payload of the first text block.
  Future<(bool, Object?)> call(String tool, [Map<String, Object?> args = const {}]) async {
    final r = await request('tools/call', {'name': tool, 'arguments': args});
    final result = r['result'] as Map<String, dynamic>;
    final text = (result['content'] as List).first['text'] as String;
    final isError = result['isError'] == true;
    return (isError, isError ? text : jsonDecode(text));
  }

  Future<void> close() async {
    await server.shutdown();
    await _toServer.close();
  }
}

const expectedTools = {
  'get_today',
  'get_koerper_check',
  'get_trend',
  'get_sleep',
  'get_workouts',
  'get_day',
  'sync_now',
  'coach_context',
  'get_status',
};

void main() {
  late Fixture f;
  late RpcClient c;
  setUpAll(() async {
    f = makeFixture(days: 40);
    await f.service.sync(days: 40);
    c = RpcClient(f.service);
    await c.initialize();
  });
  tearDownAll(() async {
    await c.close();
    f.dispose();
  });

  test('initialize advertises tools and resources', () async {
    final r = await RpcClient(f.service).request('initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': {},
      'clientInfo': {'name': 't', 'version': '0'},
    });
    final caps = r['result']['capabilities'] as Map;
    expect(caps.keys, containsAll(['tools', 'resources']));
    expect(r['result']['instructions'], contains('get_today'));
  });

  test('tools/list has every tool, read-only ones annotated', () async {
    final r = await c.request('tools/list');
    final tools = {for (final t in r['result']['tools'] as List) t['name']: t};
    expect(tools.keys.toSet(), expectedTools);
    for (final name in expectedTools.difference({'sync_now'})) {
      expect(tools[name]['annotations']['readOnlyHint'], isTrue, reason: name);
    }
    expect(tools['sync_now']['annotations']['readOnlyHint'], isFalse);
    final metricEnum =
        tools['get_trend']['inputSchema']['properties']['metric']['enum'] as List;
    expect(metricEnum, containsAll(['hrv', 'readiness', 'sleep_hours', 'strain']));
  });

  test('get_today', () async {
    final (err, out) = await c.call('get_today');
    expect(err, isFalse);
    expect((out as Map)['date'], '2026-12-14');
    expect(out.keys, containsAll(['recovery', 'sleep', 'strain', 'body_battery', 'stress', 'hrv']));
  });

  test('get_day / get_sleep / get_workouts / get_trend', () async {
    expect(((await c.call('get_day', {'date': '2026-12-12'})).$2 as Map)['workouts'], hasLength(1));
    expect(((await c.call('get_sleep', {'days': 3})).$2 as Map)['nights'], 3);
    expect(((await c.call('get_workouts', {'days': 7})).$2 as Map)['count'], 2);
    final (err, t) = await c.call('get_trend', {'metric': 'rhr', 'days': 10});
    expect(err, isFalse);
    expect((t as Map)['series'], hasLength(10));
  });

  test('get_koerper_check, coach_context, get_status', () async {
    expect(((await c.call('get_koerper_check')).$2 as Map)['available'], isFalse);
    final (_, cc) = await c.call('coach_context', {'days': 2});
    expect(((cc as Map)['metrics_by_date'] as Map).keys, hasLength(2));
    expect(((await c.call('get_status')).$2 as Map)['days_cached'], 40);
  });

  test('no tool or resource output carries activity names (they leak places)', () async {
    final outputs = <String>[];
    for (final (tool, args) in [
      ('get_today', <String, Object?>{}),
      ('get_day', {'date': '2026-12-12'}),
      ('get_workouts', {'days': 40}),
      ('get_sleep', {'days': 14}),
      ('get_trend', {'metric': 'trimp', 'days': 40}),
      ('get_koerper_check', <String, Object?>{}),
      ('coach_context', {'days': 40, 'include_series': true}),
      ('get_status', <String, Object?>{}),
    ]) {
      final r = await c.request('tools/call', {'name': tool, 'arguments': args});
      outputs.add(jsonEncode(r));
    }
    for (final uri in ['health://today', 'health://status']) {
      outputs.add(jsonEncode(await c.request('resources/read', {'uri': uri})));
    }
    expect(outputs.join(), contains('running')); // the workouts are there
    for (final o in outputs) {
      expect(o, isNot(contains('Sampletown')));
    }
    // Nor in the cache on disk.
    for (final f in f.store.root.listSync(recursive: true).whereType<File>()) {
      expect(f.readAsStringSync(), isNot(contains('Sampletown')), reason: f.path);
    }
  });

  test('sync_now goes through the guard', () async {
    final (err, out) = await c.call('sync_now');
    expect(err, isFalse);
    expect((out as Map)['skipped'], isTrue);
    final (_, early) = await c.call('sync_now', {'force': true});
    expect((early as Map)['skipped'], isTrue);
    f.advance(const Duration(minutes: 11));
    final (err2, forced) = await c.call('sync_now', {'force': true, 'days': 60});
    expect(err2, isFalse);
    expect((forced as Map)['synced'], isTrue);
    expect(f.source.calls.last.$1, '2026-12-01'); // forced over MCP: 14 days
  });

  test('bad arguments come back as tool errors, not crashes', () async {
    final (e1, m1) = await c.call('get_trend', {'metric': 'nonsense'});
    expect(e1, isTrue);
    expect(m1, contains('nonsense'));
    final (e2, _) = await c.call('get_day', {});
    expect(e2, isTrue);
    final (e3, m3) = await c.call('get_day', {'date': '2026-13-45'});
    expect(e3, isTrue, reason: '$m3');
  });

  test('resources: list and read health://today', () async {
    final l = await c.request('resources/list');
    final uris = [for (final r in l['result']['resources'] as List) r['uri']];
    expect(uris, containsAll(['health://today', 'health://status']));
    final r = await c.request('resources/read', {'uri': 'health://today'});
    final text = (r['result']['contents'] as List).first['text'] as String;
    expect(text, contains('# Health summary 2026-12-14'));
  });
}
