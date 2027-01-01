import 'package:collection/collection.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter/foundation.dart';

typedef _JsonMap = Map<String, Object?>;

_JsonMap _object(Object? value) =>
    value is _JsonMap ? value : Map<String, Object?>.from(value as Map);

List<String> _strings(Object? value) => [
  for (final item in value as List? ?? const []) item as String,
];

enum RuleNeed { process, source, inbound, http, script }

@immutable
class NamedRule {
  final String rule;
  final String payload;

  /// From 0.
  final int? index;
  final List<RuleNeed> needs;

  const NamedRule({
    required this.rule,
    this.payload = '',
    this.index,
    this.needs = const [],
  });

  factory NamedRule.fromJson(_JsonMap json) => NamedRule(
    rule: json['rule'] as String? ?? '',
    payload: json['payload'] as String? ?? '',
    index: json['index'] as int?,
    needs: [
      for (final need in _strings(json['needs']))
        if (RuleNeed.values.where((value) => value.name == need).firstOrNull
            case final value?)
          value,
    ],
  );

  String get text => payload.isEmpty ? rule : '$rule,$payload';
}

@immutable
class RuleMatch {
  final Mode mode;

  final NamedRule? rule;

  /// From the node out to the outermost group.
  final List<String> chains;

  final String? ip;

  /// The rules taken not to match, which only a real connection can decide.
  final List<NamedRule> unknown;

  const RuleMatch({
    required this.mode,
    this.rule,
    required this.chains,
    this.ip,
    this.unknown = const [],
  });

  factory RuleMatch.fromJson(_JsonMap json) => RuleMatch(
    mode:
        Mode.values
            .where((value) => value.name == json['mode'])
            .firstOrNull ??
        Mode.rule,
    rule: switch (json['rule']) {
      final String rule when rule.isNotEmpty => NamedRule.fromJson(json),
      _ => null,
    },
    chains: _strings(json['chains']),
    ip: json['ip'] as String?,
    unknown: [
      for (final item in json['unknown'] as List? ?? const [])
        NamedRule.fromJson(_object(item)),
    ],
  );
}
