// End-to-end: start the real executable in stdio mode against a prepared
// cache and walk initialize -> tools/list -> tools/call, line-delimited
// JSON-RPC exactly as Claude Code / Claude Desktop do.

@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  test('stdio: initialize -> tools/list -> tools/call', () async {
    final f = makeFixture(days: 35);
    addTearDown(f.dispose);
    await f.service.sync(days: 35);
    final config = Directory('${f.dir.path}/config')..createSync();

    final proc = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'bin/health_mcp.dart', 'serve'],
      environment: {
        'HEALTH_MCP_DATA_DIR': f.store.root.path,
        'HEALTH_MCP_CONFIG_DIR': config.path,
        'HEALTH_MCP_AUTO_SYNC_MINUTES': '0',
      },
    );
    addTearDown(proc.kill);
    final stderrText = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen(stderrText.write);

    final replies = StreamController<Map<String, dynamic>>.broadcast();
    final nonJson = <String>[];
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      try {
        replies.add(jsonDecode(line) as Map<String, dynamic>);
      } on FormatException {
        nonJson.add(line); // anything but protocol on stdout breaks clients
      }
    });

    Future<Map<String, dynamic>> send(int id, String method, [Map<String, Object?>? params]) {
      final reply = replies.stream.firstWhere((m) => m['id'] == id);
      proc.stdin.writeln(jsonEncode(
          {'jsonrpc': '2.0', 'id': id, 'method': method, if (params != null) 'params': params}));
      return reply.timeout(const Duration(minutes: 2),
          onTimeout: () => fail('no reply to $method; stderr: $stderrText'));
    }

    final init = await send(1, 'initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': {},
      'clientInfo': {'name': 'smoke', 'version': '0'},
    });
    expect(init['result']['serverInfo']['name'], 'health-mcp');
    proc.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}));

    final list = await send(2, 'tools/list');
    final names = [for (final t in list['result']['tools'] as List) t['name']];
    expect(names, containsAll(['get_today', 'get_trend', 'sync_now', 'coach_context']));

    final today = await send(3, 'tools/call', {'name': 'get_today', 'arguments': {}});
    final payload = jsonDecode(today['result']['content'][0]['text'] as String) as Map;
    expect(payload['date'], '2026-12-14');
    expect(payload['recovery'], isA<Map>());

    // No Garmin tokens in this config dir: sync_now must explain, not crash.
    final sync = await send(4, 'tools/call', {'name': 'sync_now', 'arguments': {}});
    expect(sync['result']['isError'], isTrue);
    expect(sync['result']['content'][0]['text'], contains('import-tokens'));

    expect(nonJson, isEmpty);
    await proc.stdin.close();
    expect(await proc.exitCode.timeout(const Duration(seconds: 30)), 0);
  });
}
