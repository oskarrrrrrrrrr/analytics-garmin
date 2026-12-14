import 'dart:convert';
import 'dart:io';

import 'package:health_mcp/health_mcp.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'support/fixtures.dart';

void main() {
  late Fixture f;
  late McpHttpServer server;
  late Uri url;
  final token = generateBearerToken();

  setUpAll(() async {
    f = makeFixture(days: 35);
    await f.service.sync(days: 35);
    server = McpHttpServer(
        f.service, HttpTransportConfig(port: 0, bearerToken: token, allowedOrigins: {'https://claude.ai'}));
    await server.start();
    url = Uri.parse('http://127.0.0.1:${server.port}/mcp');
  });
  tearDownAll(() async {
    await server.close();
    f.dispose();
  });

  Map<String, String> headers({String? session, String? auth, String? origin}) => {
        'Content-Type': 'application/json',
        'Accept': 'application/json, text/event-stream',
        'Authorization': auth ?? 'Bearer $token',
        if (session != null) 'Mcp-Session-Id': session,
        if (origin != null) 'Origin': origin,
      };

  String rpc(int id, String method, [Map<String, Object?>? params]) => jsonEncode(
      {'jsonrpc': '2.0', 'id': id, 'method': method, if (params != null) 'params': params});

  Future<String> initialize() async {
    final r = await http.post(url,
        headers: headers(),
        body: rpc(1, 'initialize', {
          'protocolVersion': '2025-06-18',
          'capabilities': {},
          'clientInfo': {'name': 't', 'version': '0'},
        }));
    expect(r.statusCode, 200);
    final sid = r.headers['mcp-session-id'];
    expect(sid, isNotNull);
    final n = await http.post(url,
        headers: headers(session: sid),
        body: jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}));
    expect(n.statusCode, 202);
    return sid!;
  }

  test('refuses a weak or missing token at construction', () {
    expect(() => McpHttpServer(f.service, HttpTransportConfig(bearerToken: 'short')),
        throwsArgumentError);
    expect(() => McpHttpServer(f.service,
            HttpTransportConfig(host: InternetAddress.anyIPv4, allowNoAuth: true)),
        throwsArgumentError);
  });

  test('401 without or with a wrong bearer token', () async {
    final r = await http.post(url, headers: headers(auth: ''), body: rpc(1, 'ping'));
    expect(r.statusCode, 401);
    expect(r.headers['www-authenticate'], contains('Bearer'));
    final w = await http.post(url, headers: headers(auth: 'Bearer ${'x' * 64}'), body: rpc(1, 'ping'));
    expect(w.statusCode, 401);
  });

  test('foreign browser Origin is rejected, allow-listed one passes', () async {
    final r = await http.post(url, headers: headers(origin: 'https://evil.example'), body: rpc(1, 'ping'));
    expect(r.statusCode, 403);
    final ok = await http.post(url, headers: headers(origin: 'https://claude.ai'), body: rpc(1, 'ping'));
    expect(ok.statusCode, isNot(403));
  });

  test('initialize -> tools/list -> tools/call over HTTP', () async {
    final sid = await initialize();
    final l = await http.post(url, headers: headers(session: sid), body: rpc(2, 'tools/list'));
    expect(l.statusCode, 200);
    final tools = (jsonDecode(l.body)['result']['tools'] as List).map((t) => t['name']);
    expect(tools, contains('get_today'));
    final c = await http.post(url,
        headers: headers(session: sid),
        body: rpc(3, 'tools/call', {'name': 'get_status', 'arguments': {}}));
    final text = jsonDecode(c.body)['result']['content'][0]['text'] as String;
    expect(jsonDecode(text)['days_cached'], 35);
  });

  test('session handling: missing, unknown, deleted', () async {
    final missing = await http.post(url, headers: headers(), body: rpc(1, 'tools/list'));
    expect(missing.statusCode, 400);
    final unknown = await http.post(url, headers: headers(session: 'nope'), body: rpc(1, 'tools/list'));
    expect(unknown.statusCode, 404);
    final sid = await initialize();
    final d = await http.delete(url, headers: headers(session: sid));
    expect(d.statusCode, 200);
    final after = await http.post(url, headers: headers(session: sid), body: rpc(2, 'tools/list'));
    expect(after.statusCode, 404);
  });

  test('GET has no stream, healthz needs no auth, junk is a parse error', () async {
    expect((await http.get(url, headers: headers())).statusCode, 405);
    final h = await http.get(Uri.parse('http://127.0.0.1:${server.port}/healthz'));
    expect(h.body, 'ok');
    final j = await http.post(url, headers: headers(), body: '{nope');
    expect(j.statusCode, 400);
    expect(jsonDecode(j.body)['error']['code'], -32700);
  });

  test('tokens must come from a generator: passphrases and low-variety strings are refused', () {
    expect(isStrongBearerToken(generateBearerToken()), isTrue);
    expect(isStrongBearerToken('9f86d081884c7d659a2feaa0c55ad015'), isTrue); // 32 hex
    expect(isStrongBearerToken('q3Zt-8Kp_xW2rL9vB7nM4c'), isTrue); // 22 base64url
    expect(isStrongBearerToken('correct horse battery staple and more'), isFalse);
    expect(isStrongBearerToken('mysuperlongpasswordforhealthmcp'), isFalse);
    expect(isStrongBearerToken('a' * 64), isFalse);
    expect(isStrongBearerToken('0123012301230123012301230123012301'), isFalse);
    expect(isStrongBearerToken('9f86d081884c7d659a2feaa0c55ad01'), isFalse); // 31 hex
    expect(() => McpHttpServer(f.service, HttpTransportConfig(bearerToken: 'MyHealthServerPassword2026!')),
        throwsArgumentError);
  });

  group('limits on a second server', () {
    late McpHttpServer small;
    late Uri smallUrl;
    setUpAll(() async {
      small = McpHttpServer(
          f.service,
          HttpTransportConfig(
              port: 0,
              bearerToken: token,
              maxBodyBytes: 1000,
              bodyTimeout: const Duration(milliseconds: 300),
              allowedHosts: {'health.example.com'}));
      await small.start();
      smallUrl = Uri.parse('http://127.0.0.1:${small.port}/mcp');
    });
    tearDownAll(() => small.close());

    test('a body over the cap gets 413', () async {
      final r = await http.post(smallUrl,
          headers: {...headers(), 'Host': 'health.example.com'},
          body: rpc(1, 'ping', {'pad': 'x' * 5000}));
      expect(r.statusCode, 413);
    });

    test('a Host outside the allow-list gets 421', () async {
      final r = await http.post(smallUrl, headers: headers(), body: rpc(1, 'ping'));
      expect(r.statusCode, 421);
    });

    test('a body that never finishes arriving gets 408', () async {
      final sock = await Socket.connect('127.0.0.1', small.port);
      addTearDown(sock.destroy);
      sock.write('POST /mcp HTTP/1.1\r\n'
          'Host: health.example.com\r\n'
          'Authorization: Bearer $token\r\n'
          'Content-Type: application/json\r\n'
          'Accept: application/json\r\n'
          'Content-Length: 500\r\n\r\n'
          '{"jsonrpc":');
      await sock.flush();
      final reply = await utf8.decoder.bind(sock).join().timeout(const Duration(seconds: 5));
      expect(reply, startsWith('HTTP/1.1 408'));
    });
  });

  // Keep last: it fills the failure log for 127.0.0.1.
  test('a flood of wrong tokens is throttled but cannot lock out the right one', () async {
    for (var i = 0; i < 25; i++) {
      await http.post(url, headers: headers(auth: 'Bearer wrong-$i'), body: rpc(1, 'ping'));
    }
    final w = await http.post(url, headers: headers(auth: 'Bearer wrong'), body: rpc(1, 'ping'));
    expect(w.statusCode, 429);
    expect(w.headers['retry-after'], isNotNull);
    final sid = await initialize();
    final ok = await http.post(url, headers: headers(session: sid), body: rpc(2, 'ping'));
    expect(ok.statusCode, 200);
  });
}
