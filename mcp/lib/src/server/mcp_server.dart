// The MCP surface: read-only tools over HealthService, plus `sync_now`, and
// two small resources. Built on the official dart_mcp package; the transport
// (stdio or Streamable HTTP) only supplies the StreamChannel.

import 'dart:async';
import 'dart:convert';

import 'package:dart_mcp/server.dart';

import '../garmin/connect_client.dart';
import '../service/health_service.dart';
import '../service/metrics.dart';

const serverVersion = '0.1.0';

const _instructions = '''
Personal health data from the user's Garmin watch, evaluated with the
OpenStrap analytics (published, cited methods; every value is relative to the
user's own baseline). Start with get_today for "how am I doing"; use get_day,
get_sleep, get_workouts and get_trend for detail and history, get_koerper_check
for the illness early warning, coach_context for a full coaching snapshot.
Values that were not measured are omitted, never zero. Scores are estimates
from a wrist wearable, not medical diagnoses. Data comes from a local cache;
sync_now refreshes it from Garmin Connect.''';

base class HealthMcpServer extends MCPServer with ToolsSupport, ResourcesSupport {
  final HealthService service;

  HealthMcpServer(super.channel, this.service, {super.protocolLogSink})
      : super.fromStreamChannel(
          implementation: Implementation(name: 'health-mcp', version: serverVersion),
          instructions: _instructions,
        ) {
    _registerTools();
    _registerResources();
  }

  static final _readOnly = ToolAnnotations(
      readOnlyHint: true, idempotentHint: true, openWorldHint: false);

  void _registerTools() {
    registerTool(
      Tool(
        name: 'get_today',
        description: 'Today at a glance: recovery score and drivers, last night\'s '
            'sleep, strain and training load, Body Battery, stress, HRV status, '
            'vitals and illness flags. Syncs from Garmin first when the cache is '
            'older than an hour.',
        inputSchema: ObjectSchema(properties: {}),
        annotations: ToolAnnotations(
            readOnlyHint: true, idempotentHint: true, openWorldHint: true),
      ),
      (_) => _run(service.getToday),
    );
    registerTool(
      Tool(
        name: 'get_koerper_check',
        description: 'Körper-Check illness early warning for one night (green / '
            'yellow / red with reasons). Until the engine is merged it returns '
            'available=false plus the existing illness signals (RHR CUSUM, '
            'multivariate anomaly, skin-temperature flag) for the last 7 days.',
        inputSchema: ObjectSchema(properties: {
          'date': StringSchema(
              description: 'Night to check, YYYY-MM-DD (default: newest)',
              pattern: r'^\d{4}-\d{2}-\d{2}$'),
        }),
        annotations: _readOnly,
      ),
      (r) => _run(() => service.getKoerperCheck(date: r.arguments?['date'] as String?)),
    );
    registerTool(
      Tool(
        name: 'get_trend',
        description: 'History of one metric: stats (mean, median, min, max, last 7 '
            'days vs before, slope per week) and the series (daily up to 62 days, '
            'weekly means beyond).',
        inputSchema: ObjectSchema(
          properties: {
            'metric': UntitledSingleSelectEnumSchema(
              description: 'Metric key',
              values: trendMetrics.keys.toList(),
            ),
            'days': IntegerSchema(
                description: 'Window ending at the newest day (default 30)',
                minimum: 2,
                maximum: 730),
          },
          required: ['metric'],
        ),
        annotations: _readOnly,
      ),
      (r) => _run(() => service.getTrend(
          r.arguments!['metric'] as String, _int(r.arguments?['days'], 30))),
    );
    registerTool(
      Tool(
        name: 'get_sleep',
        description: 'Sleep per night (duration, bed/wake time, stages, efficiency, '
            'need and performance, Garmin score, resp rate, HRV) plus averages and '
            'long-term sleep debt, regularity (SRI), social jetlag and chronotype.',
        inputSchema: ObjectSchema(properties: {
          'days': IntegerSchema(description: 'Nights (default 7)', minimum: 1, maximum: 90),
        }),
        annotations: _readOnly,
      ),
      (r) => _run(() => service.getSleep(_int(r.arguments?['days'], 7))),
    );
    registerTool(
      Tool(
        name: 'get_workouts',
        description: 'Workouts (sport, start, duration, distance, HR, TRIMP, HR '
            'zones, HR recovery) with totals per sport.',
        inputSchema: ObjectSchema(properties: {
          'days': IntegerSchema(description: 'Days back (default 14)', minimum: 1, maximum: 365),
        }),
        annotations: _readOnly,
      ),
      (r) => _run(() => service.getWorkouts(_int(r.arguments?['days'], 14))),
    );
    registerTool(
      Tool(
        name: 'get_day',
        description: 'Everything for one calendar day: the get_today block plus '
            'heart detail (nocturnal RHR, HR dip), lnRMSSD readiness band, '
            'percentiles of your own history, activity and workouts.',
        inputSchema: ObjectSchema(
          properties: {
            'date': StringSchema(description: 'YYYY-MM-DD', pattern: r'^\d{4}-\d{2}-\d{2}$'),
          },
          required: ['date'],
        ),
        annotations: _readOnly,
      ),
      (r) => _run(() => service.getDay(r.arguments!['date'] as String)),
    );
    registerTool(
      Tool(
        name: 'sync_now',
        description: 'Pull fresh data from Garmin Connect into the local cache and '
            're-evaluate. Without days: from two days before the newest cached day. '
            'Runs at most once every 30 minutes; force=true shortens that to 10 '
            'minutes (hard floor) and limits the window to 14 days.',
        inputSchema: ObjectSchema(properties: {
          'days': IntegerSchema(
              description: 'Re-fetch this many days (1-90; 1-14 with force)', minimum: 1, maximum: 90),
          'force': BooleanSchema(description: 'Use the 10-minute floor instead of 30 minutes'),
        }),
        annotations: ToolAnnotations(
            readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true),
      ),
      (r) => _run(() => service.sync(
          days: r.arguments?['days'] as int?,
          force: r.arguments?['force'] == true,
          fromMcp: true)),
    );
    registerTool(
      Tool(
        name: 'coach_context',
        description: 'Coaching snapshot in the OpenStrap Coach view format '
            '(exportGarminHistoryForCoach): every daily metric pivoted by date, '
            'workout sessions and personal baselines. include_series adds the '
            'hypnogram and the last day\'s intraday curves (large).',
        inputSchema: ObjectSchema(properties: {
          'days': IntegerSchema(description: 'Days (default 14)', minimum: 1, maximum: 90),
          'include_series': BooleanSchema(description: 'Add hypnogram + intraday series'),
        }),
        annotations: _readOnly,
      ),
      (r) => _run(() => service.coachContext(
          days: _int(r.arguments?['days'], 14),
          includeSeries: r.arguments?['include_series'] == true)),
    );
    registerTool(
      Tool(
        name: 'get_status',
        description: 'Cache and login status: days cached, date range, last sync '
            'and its error, Körper-Check engine availability.',
        inputSchema: ObjectSchema(properties: {}),
        annotations: _readOnly,
      ),
      (_) => _run(() async => service.status()),
    );
  }

  void _registerResources() {
    addResource(
      Resource(
        uri: 'health://today',
        name: 'Daily health summary',
        description: 'Markdown summary of today (same data as get_today).',
        mimeType: 'text/markdown',
      ),
      (r) async => ReadResourceResult(contents: [
        TextResourceContents(
            uri: 'health://today', text: await service.todayMarkdown(), mimeType: 'text/markdown'),
      ]),
    );
    addResource(
      Resource(
        uri: 'health://status',
        name: 'Cache status',
        mimeType: 'application/json',
      ),
      (r) async => ReadResourceResult(contents: [
        TextResourceContents(
            uri: 'health://status', text: jsonEncode(service.status()), mimeType: 'application/json'),
      ]),
    );
  }

  static int _int(Object? v, int fallback) => v is int ? v : (v is num ? v.round() : fallback);

  Future<CallToolResult> _run(Future<Map<String, Object?>> Function() body) async {
    try {
      final out = await body();
      return CallToolResult(content: [Content.text(text: jsonEncode(out))]);
    } on HealthServiceException catch (e) {
      return _error(e.message);
    } on GarminAuthException catch (e) {
      return _error(GarminConnectClient.redactSensitive(e.message));
    } on GarminMfaRequired catch (e) {
      return _error(e.toString());
    } on ArgumentError catch (e) {
      return _error(e.message.toString());
    }
  }

  static CallToolResult _error(String msg) =>
      CallToolResult(isError: true, content: [Content.text(text: msg)]);
}
