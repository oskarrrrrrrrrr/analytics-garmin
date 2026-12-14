// MCP Streamable HTTP transport (spec 2025-06-18), request/response subset.
//
//   POST   /mcp   one JSON-RPC message; requests get a JSON response, notifications 202
//   GET    /mcp   405: this server never pushes, so there is no SSE stream
//   DELETE /mcp   end the session named by Mcp-Session-Id
//   GET    /healthz  liveness, no data, no auth
//
// Every /mcp call needs `Authorization: Bearer <token>` (constant-time
// compared). Browser Origins are rejected unless allow-listed (DNS
// rebinding). Meant to sit behind a TLS-terminating reverse proxy; it speaks
// plain HTTP itself and binds to 127.0.0.1 by default.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:stream_channel/stream_channel.dart';

import '../service/health_service.dart';
import 'mcp_server.dart';

class HttpTransportConfig {
  final InternetAddress host;
  final int port;

  /// Required unless [allowNoAuth] (only honoured on loopback).
  final String? bearerToken;
  final bool allowNoAuth;
  final Set<String> allowedOrigins;

  /// Host names (without port) accepted in the Host header of /mcp calls;
  /// empty means no check. Set it to the public name behind a proxy.
  final Set<String> allowedHosts;
  final Duration sessionIdle;
  final int maxSessions;
  final int maxBodyBytes;

  /// A request body that has not fully arrived after this gets 408.
  final Duration bodyTimeout;

  HttpTransportConfig({
    InternetAddress? host,
    this.port = 8765,
    this.bearerToken,
    this.allowNoAuth = false,
    this.allowedOrigins = const {},
    this.allowedHosts = const {},
    this.bodyTimeout = const Duration(seconds: 30),
    this.sessionIdle = const Duration(hours: 1),
    this.maxSessions = 16,
    this.maxBodyBytes = 1 << 20,
  }) : host = host ?? InternetAddress.loopbackIPv4;
}

class _Session {
  final String id;
  final HealthMcpServer server;
  final StreamController<String> toServer;
  final Map<Object, Completer<Object?>> pending = {};
  DateTime lastSeen = DateTime.now();
  _Session(this.id, this.server, this.toServer);
}

class McpHttpServer {
  final HealthService service;
  final HttpTransportConfig config;
  final void Function(String)? log;
  final _sessions = <String, _Session>{};
  final _authFailures = <String, List<DateTime>>{};
  HttpServer? _http;
  Timer? _reaper;

  McpHttpServer(this.service, this.config, {this.log}) {
    final token = config.bearerToken;
    if (token == null) {
      if (!(config.allowNoAuth && config.host.isLoopback)) {
        throw ArgumentError(
            'HTTP transport needs a bearer token (run `health_mcp http-token`), '
            'or --no-auth on a loopback address.');
      }
    } else if (!isStrongBearerToken(token)) {
      throw ArgumentError(
          'The bearer token must be a random token with at least 128 bits: '
          '32+ hex characters or 22+ base64url characters from a generator, '
          'not a passphrase. Run `health_mcp http-token --rotate`, or '
          '`openssl rand -hex 32`.');
    }
  }

  int get port => _http!.port;

  Future<void> start() async {
    _http = await HttpServer.bind(config.host, config.port);
    _http!.autoCompress = false;
    _reaper = Timer.periodic(const Duration(minutes: 5), (_) => _reap());
    _http!.listen((req) => _handle(req).catchError((Object e) {
          log?.call('request failed: $e');
          try {
            req.response.statusCode = HttpStatus.internalServerError;
            req.response.close();
          } catch (_) {}
        }));
  }

  Future<void> close() async {
    _reaper?.cancel();
    for (final s in _sessions.values.toList()) {
      await _end(s);
    }
    await _http?.close(force: true);
  }

  void _reap() {
    final cutoff = DateTime.now().subtract(config.sessionIdle);
    for (final s in _sessions.values.toList()) {
      if (s.lastSeen.isBefore(cutoff)) _end(s);
    }
  }

  Future<void> _end(_Session s) async {
    _sessions.remove(s.id);
    for (final c in s.pending.values) {
      if (!c.isCompleted) c.complete(null);
    }
    await s.server.shutdown();
    await s.toServer.close();
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    res.headers.set('Cache-Control', 'no-store');
    if (req.uri.path == '/healthz' && req.method == 'GET') {
      res.write('ok');
      return res.close();
    }
    if (req.uri.path != '/mcp') return _reply(res, HttpStatus.notFound, 'not found');

    final hostName = req.headers.host?.toLowerCase();
    if (config.allowedHosts.isNotEmpty &&
        (hostName == null || !config.allowedHosts.contains(hostName))) {
      return _reply(res, HttpStatus.misdirectedRequest, 'host not allowed');
    }
    final origin = req.headers.value('origin');
    if (origin != null && !config.allowedOrigins.contains(origin)) {
      return _reply(res, HttpStatus.forbidden, 'origin not allowed');
    }
    final auth = _authorize(req);
    if (auth == _Auth.throttled) {
      res.headers.set('Retry-After', '600');
      return _reply(res, HttpStatus.tooManyRequests, 'too many failed attempts');
    }
    if (auth == _Auth.denied) {
      res.headers.set('WWW-Authenticate', 'Bearer realm="health-mcp"');
      return _reply(res, HttpStatus.unauthorized, 'unauthorized');
    }

    switch (req.method) {
      case 'POST':
        return _post(req);
      case 'DELETE':
        final s = _sessions[req.headers.value('mcp-session-id') ?? ''];
        if (s == null) return _reply(res, HttpStatus.notFound, 'unknown session');
        await _end(s);
        return _reply(res, HttpStatus.ok, '');
      case 'GET':
        res.headers.set('Allow', 'POST, DELETE');
        return _reply(res, HttpStatus.methodNotAllowed, 'no server-initiated stream');
      default:
        return _reply(res, HttpStatus.methodNotAllowed, 'method not allowed');
    }
  }

  /// The right token is always accepted, even from an address that is being
  /// throttled: behind a reverse proxy every client shares one address, and a
  /// lockout would let anyone shut the real client out. The 256-bit token
  /// makes guessing hopeless anyway; the throttle only cuts off floods of wrong
  /// tokens (429 instead of 401) and keeps the failure log bounded.
  _Auth _authorize(HttpRequest req) {
    final token = config.bearerToken;
    if (token == null) {
      return config.allowNoAuth && config.host.isLoopback
          ? _Auth.ok
          : _Auth.denied;
    }
    final header = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    if (header.startsWith('Bearer ') &&
        _constantTimeEquals(header.substring(7).trim(), token)) {
      return _Auth.ok;
    }
    final ip = req.connectionInfo?.remoteAddress.address ?? '?';
    final now = DateTime.now();
    _authFailures.removeWhere((_, ts) {
      ts.removeWhere((t) => now.difference(t) > const Duration(minutes: 10));
      return ts.isEmpty;
    });
    final fails = _authFailures[ip] ?? [];
    if (fails.length >= 20) return _Auth.throttled;
    if (_authFailures.length < 1024 || _authFailures.containsKey(ip)) {
      _authFailures[ip] = fails..add(now);
    }
    return _Auth.denied;
  }

  Future<void> _post(HttpRequest req) async {
    final res = req.response;
    final accept = req.headers.value('accept') ?? '*/*';
    if (!accept.contains('application/json') && !accept.contains('*/*')) {
      return _reply(res, HttpStatus.notAcceptable, 'accept application/json');
    }
    final String? body;
    try {
      body = await _readBody(req).timeout(config.bodyTimeout);
    } on TimeoutException {
      res.persistentConnection = false;
      return _reply(res, HttpStatus.requestTimeout, 'request body too slow');
    }
    if (body == null) return _reply(res, HttpStatus.requestEntityTooLarge, 'body too large');
    Object? msg;
    try {
      msg = jsonDecode(body);
    } on FormatException {
      return _json(res, HttpStatus.badRequest, _rpcError(null, -32700, 'Parse error'));
    }
    if (msg is! Map) {
      return _json(res, HttpStatus.badRequest, _rpcError(null, -32600, 'Send one JSON-RPC message per request'));
    }

    final isInit = msg['method'] == 'initialize';
    _Session? session;
    final sid = req.headers.value('mcp-session-id');
    if (isInit) {
      if (_sessions.length >= config.maxSessions) _evictOldest();
      session = _newSession();
    } else {
      session = sid == null ? null : _sessions[sid];
      if (session == null) {
        return _json(res, sid == null ? HttpStatus.badRequest : HttpStatus.notFound,
            _rpcError(msg['id'], -32001, sid == null ? 'Missing Mcp-Session-Id' : 'Session expired; initialize again'));
      }
    }
    session.lastSeen = DateTime.now();

    final id = msg['id'];
    final isRequest = msg.containsKey('method') && id != null;
    if (!isRequest) {
      session.toServer.add(body);
      return _reply(res, HttpStatus.accepted, '');
    }
    final c = Completer<Object?>();
    session.pending[id as Object] = c;
    session.toServer.add(body);
    final answer = await c.future.timeout(const Duration(minutes: 5), onTimeout: () {
      session!.pending.remove(id);
      return _rpcError(id, -32603, 'Timed out');
    });
    res.headers.set('Mcp-Session-Id', session.id);
    if (answer == null) {
      return _json(res, HttpStatus.serviceUnavailable, _rpcError(id, -32603, 'Session closed'));
    }
    return _json(res, HttpStatus.ok, answer);
  }

  _Session _newSession() {
    final id = _randomHex(16);
    final toServer = StreamController<String>();
    final fromServer = StreamController<String>();
    final server = HealthMcpServer(
        StreamChannel<String>.withCloseGuarantee(toServer.stream, fromServer.sink), service);
    final s = _Session(id, server, toServer);
    fromServer.stream.listen((raw) {
      final decoded = jsonDecode(raw);
      for (final m in decoded is List ? decoded : [decoded]) {
        if (m is Map && m['id'] != null && !m.containsKey('method')) {
          s.pending.remove(m['id'])?.complete(m);
        }
        // Server-to-client notifications and requests are dropped: there is
        // no SSE stream, and this server never needs to ask the client.
      }
    });
    _sessions[id] = s;
    return s;
  }

  void _evictOldest() {
    final oldest = _sessions.values.reduce((a, b) => a.lastSeen.isBefore(b.lastSeen) ? a : b);
    _end(oldest);
  }

  Future<String?> _readBody(HttpRequest req) async {
    final buf = BytesBuilder(copy: false);
    await for (final chunk in req) {
      buf.add(chunk);
      if (buf.length > config.maxBodyBytes) return null;
    }
    return utf8.decode(buf.takeBytes(), allowMalformed: false);
  }

  static Map<String, Object?> _rpcError(Object? id, int code, String message) => {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      };

  static Future<void> _json(HttpResponse res, int status, Object? body) {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    return res.close();
  }

  static Future<void> _reply(HttpResponse res, int status, String text) {
    res.statusCode = status;
    if (text.isNotEmpty) res.write(text);
    return res.close();
  }
}

bool _constantTimeEquals(String a, String b) {
  final x = utf8.encode(a);
  final y = utf8.encode(b);
  var diff = x.length ^ y.length;
  for (var i = 0; i < max(x.length, y.length); i++) {
    diff |= (i < x.length ? x[i] : 0) ^ (i < y.length ? y[i] : 0);
  }
  return diff == 0;
}

String _randomHex(int bytes) {
  final r = Random.secure();
  return [for (var i = 0; i < bytes; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
}

/// A new random bearer token (256 bits, hex).
String generateBearerToken() => _randomHex(32);

final _hexToken = RegExp(r'^[0-9a-fA-F]{32,}$');
final _base64UrlToken = RegExp(r'^[A-Za-z0-9_-]{22,}={0,2}$');

/// Whether [token] looks like the output of a random generator with at least
/// 128 bits: 32+ hex characters, or 22+ base64url characters. Passphrases
/// (spaces, punctuation, plain words) and low-variety strings are refused. A
/// heuristic: it cannot prove randomness, only reject what clearly is not.
bool isStrongBearerToken(String token) {
  final distinct = token.split('').toSet().length;
  if (_hexToken.hasMatch(token)) return distinct >= 8;
  if (!_base64UrlToken.hasMatch(token)) return false;
  final body = token.replaceAll('=', '');
  return distinct >= 12 &&
      body.contains(RegExp('[A-Z]')) &&
      body.contains(RegExp('[a-z]')) &&
      body.contains(RegExp(r'[0-9_-]'));
}

enum _Auth { ok, denied, throttled }
