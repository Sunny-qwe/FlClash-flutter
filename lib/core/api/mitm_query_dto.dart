part of 'dto.dart';

enum MitmStatus {
  informational('1xx'),
  success('2xx'),
  redirection('3xx'),
  clientError('4xx'),
  serverError('5xx'),
  failed('failed'),
  pending('pending'),
  unknown('');

  final String wire;

  const MitmStatus(this.wire);

  static MitmStatus parse(Object? wire) => values.firstWhere(
    (status) => status.wire == wire,
    orElse: () => MitmStatus.unknown,
  );
}

enum MitmKind {
  json,
  html,
  script,
  css,
  image,
  font,
  media,
  text,
  other;

  static MitmKind parse(Object? name) => _enum(values, name, MitmKind.other);
}

/// be7821a7 narrowed the mitm.query filter to hosts + text; status,
/// method and the rest are filtered locally over the fetched page.
@immutable
class MitmFilter {
  final List<String> hosts;
  final String? text;

  const MitmFilter({this.hosts = const [], this.text});

  JsonMap toJson() => {
    if (hosts.isNotEmpty) 'hosts': hosts,
    'text': ?text,
  };
}

@immutable
class MitmApp {
  final String process;
  final String processPath;
  final int? uid;

  const MitmApp({required this.process, this.processPath = '', this.uid});

  factory MitmApp.fromJson(JsonMap json) => MitmApp(
    process: json['process'] as String,
    processPath: json['process-path'] as String? ?? '',
    uid: json['uid'] as int?,
  );
}

/// [start] is RFC 3339. Durations are in milliseconds; one still pending has
/// waited that long when it was listed.
@immutable
class MitmExchangeSummaryDto {
  final int id;
  final String start;
  final bool pending;
  final int duration;
  final String method;
  final String url;
  final int status;
  final int requestSize;
  final int responseSize;
  final String error;
  final String host;
  final String path;
  final String contentType;
  final MitmStatus statusClass;
  final MitmKind kind;
  final bool rewritten;
  final List<String> actionKinds;
  final String answer;
  final int? connectionId;
  final MitmApp? app;

  const MitmExchangeSummaryDto({
    required this.id,
    required this.start,
    this.pending = false,
    required this.duration,
    required this.method,
    required this.url,
    required this.status,
    required this.requestSize,
    required this.responseSize,
    this.error = '',
    required this.host,
    required this.path,
    this.contentType = '',
    required this.statusClass,
    required this.kind,
    this.rewritten = false,
    this.actionKinds = const [],
    this.answer = '',
    this.connectionId,
    this.app,
  });

  factory MitmExchangeSummaryDto.fromJson(JsonMap json) =>
      MitmExchangeSummaryDto(
        id: json['id'] as int,
        start: json['start'] as String,
        pending: json['pending'] as bool? ?? false,
        duration: json['duration'] as int,
        method: json['method'] as String,
        url: json['url'] as String,
        status: json['status'] as int,
        requestSize: json['request-size'] as int,
        responseSize: json['response-size'] as int,
        error: json['error'] as String? ?? '',
        host: json['host'] as String,
        path: json['path'] as String,
        contentType: json['content-type'] as String? ?? '',
        statusClass: MitmStatus.parse(json['status-class']),
        kind: MitmKind.parse(json['kind']),
        rewritten: json['rewritten'] as bool? ?? false,
        actionKinds: _strings(json['action-kinds']),
        answer: json['answer'] as String? ?? '',
        connectionId: json['connection-id'] as int?,
        app: switch (_optionalMap(json['app'])) {
          final app? => MitmApp.fromJson(app),
          null => null,
        },
      );
}

/// One page of `mitm.query`, newest first.
@immutable
class MitmQueryAnswer {
  final bool capturing;

  /// When the oldest exchange held started, or capture was turned on
  /// (RFC 3339).
  final String? since;

  /// The `since` that asks for what changes after this answer.
  final int version;

  /// The lowest id held; a client drops the ids it kept below it.
  final int oldest;
  final int held;
  final int matched;
  final List<MitmExchangeSummaryDto> exchanges;

  /// The `before` of the next page, absent on the last.
  final int? next;

  /// Changed since `since` and no longer matching.
  final List<int> unmatched;

  const MitmQueryAnswer({
    required this.capturing,
    this.since,
    required this.version,
    required this.oldest,
    required this.held,
    required this.matched,
    required this.exchanges,
    this.next,
    this.unmatched = const [],
  });

  factory MitmQueryAnswer.fromJson(JsonMap json) => MitmQueryAnswer(
    capturing: json['capturing'] as bool,
    since: json['since'] as String?,
    version: json['version'] as int,
    oldest: json['oldest'] as int,
    held: json['held'] as int,
    matched: json['matched'] as int,
    exchanges: _list(json['exchanges'], MitmExchangeSummaryDto.fromJson),
    next: json['next'] as int?,
    unmatched: [
      for (final id in json['unmatched'] as List? ?? const []) id as int,
    ],
  );
}
