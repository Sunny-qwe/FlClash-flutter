import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'dns.dart';
import 'override.dart';

typedef _DnsState = OverrideState<DnsOverrideKey, Dns>;

_DnsState _profileDns(ProfileOverrides overrides) =>
    (model: overrides.dns, keys: overrides.dnsOverrideKeys);

ProfileOverrides _setProfileDns(ProfileOverrides overrides, _DnsState state) =>
    overrides.copyWith(dns: state.model, dnsOverrideKeys: state.keys);

/// The keys this page shows itself; the rest live under Advanced.
const _shownKeys = {
  DnsOverrideKey.enable,
  DnsOverrideKey.enhancedMode,
  DnsOverrideKey.nameserverPolicy,
  DnsOverrideKey.nameserver,
  DnsOverrideKey.directNameserver,
  DnsOverrideKey.proxyServerNameserver,
  DnsOverrideKey.defaultNameserver,
};

const _enhancedModes = [DnsMode.normal, DnsMode.fakeIp, DnsMode.redirHost];

String _enhancedModeValue(DnsMode mode) => switch (mode) {
  DnsMode.normal => 'normal',
  DnsMode.fakeIp => 'fake-ip',
  DnsMode.redirHost => 'redir-host',
  DnsMode.hosts => 'hosts',
};

/// A custom profile's DNS, by which domains each server answers for.
///
/// What a key that is not set starts from is what the profile runs on
/// without it: [baselineDns] for the switch, the mode and the nameserver,
/// and nothing for the rest. Clearing the nameserver, the default
/// nameserver or the policy drops the key instead of writing an empty
/// value the Core would refuse or take as an override of its own.
class ProfileDnsView extends ConsumerWidget {
  const ProfileDnsView(this.profileId, {super.key});

  final int profileId;

  ProfileOverrideTarget<DnsOverrideKey, Dns> get _target =>
      ProfileOverrideTarget(
        profileId,
        get: _profileDns,
        set: _setProfileDns,
        issues: customProfileIssuesProvider(
          profileId,
        ).select((state) => state.dns),
      );

  /// The section as it runs, with unset keys at their starting values.
  Dns _display(_DnsState state) {
    var dns = state.model;
    bool sets(DnsOverrideKey key) => state.keys.contains(key);
    if (!sets(DnsOverrideKey.enable)) {
      dns = dns.copyWith(enable: baselineDns.enable);
    }
    if (!sets(DnsOverrideKey.enhancedMode)) {
      dns = dns.copyWith(enhancedMode: baselineDns.enhancedMode);
    }
    if (!sets(DnsOverrideKey.nameserver)) {
      dns = dns.copyWith(nameserver: baselineDns.nameserver);
    }
    if (!sets(DnsOverrideKey.nameserverPolicy)) {
      dns = dns.copyWith(nameserverPolicy: const {});
    }
    if (!sets(DnsOverrideKey.directNameserver)) {
      dns = dns.copyWith(directNameserver: const []);
    }
    if (!sets(DnsOverrideKey.proxyServerNameserver)) {
      dns = dns.copyWith(proxyServerNameserver: const []);
    }
    if (!sets(DnsOverrideKey.defaultNameserver)) {
      dns = dns.copyWith(defaultNameserver: const []);
    }
    return dns;
  }

  void _put(
    WidgetRef ref,
    DnsOverrideKey key,
    Dns Function(Dns dns) update,
  ) {
    _target.update(
      ref,
      (state) => (model: update(state.model), keys: {...state.keys, key}),
    );
  }

  /// Drops [key], resetting its value so a stale one is not left behind.
  void _drop(
    WidgetRef ref,
    DnsOverrideKey key,
    Dns Function(Dns dns) reset,
  ) {
    if (!_target.read(ref).keys.contains(key)) {
      return;
    }
    _target.update(
      ref,
      (state) => (
        model: reset(state.model),
        keys: state.keys.difference({key}),
      ),
    );
  }

  void _setPolicy(
    WidgetRef ref,
    Map<String, String> policy,
    Map<String, String> shown,
  ) {
    if (mapEquals(policy, shown)) {
      return;
    }
    if (policy.isEmpty) {
      _drop(
        ref,
        DnsOverrideKey.nameserverPolicy,
        (dns) => dns.copyWith(nameserverPolicy: const {}),
      );
    } else {
      _put(
        ref,
        DnsOverrideKey.nameserverPolicy,
        (dns) => dns.copyWith(nameserverPolicy: policy),
      );
    }
  }

  void _setList(
    WidgetRef ref, {
    required DnsOverrideKey key,
    required List<String> servers,
    required List<String> shown,
    required Dns Function(Dns dns, List<String> servers) update,
    required bool dropWhenEmpty,
  }) {
    if (listEquals(servers, shown)) {
      return;
    }
    if (servers.isEmpty && dropWhenEmpty) {
      _drop(ref, key, (dns) => update(dns, _resetValue(key)));
    } else {
      _put(ref, key, (dns) => update(dns, servers));
    }
  }

  List<String> _resetValue(DnsOverrideKey key) => switch (key) {
    DnsOverrideKey.nameserver => defaultDns.nameserver,
    DnsOverrideKey.defaultNameserver => defaultDns.defaultNameserver,
    _ => const [],
  };

  Widget _policyRow(
    BuildContext context,
    WidgetRef ref,
    Map<String, String> policy,
  ) {
    final l = context.appLocalizations;
    return ListItem.open(
      title: Text(l.dnsSpecifiedDomains),
      subtitle: Text(
        policy.isEmpty ? l.none : l.itemsCount(policy.length),
      ),
      widget: MapEditView(
        title: l.dnsSpecifiedDomains,
        description: l.nameserverPolicyDesc,
        entries: policy,
        keyMaxLength: TextInputLimits.domain,
        valueMaxLength: TextInputLimits.dnsServer,
        titleBuilder: (item) => Text(item.key),
        subtitleBuilder: (item) => Text(item.value),
      ),
      onChanged: (value) {
        if (value is! Map) {
          return;
        }
        _setPolicy(ref, Map<String, String>.from(value), policy);
      },
    );
  }

  Widget _serverRow(
    BuildContext context,
    WidgetRef ref, {
    required DnsOverrideKey key,
    required String title,
    required String description,
    required List<String> servers,
    required Dns Function(Dns dns, List<String> servers) update,
    required bool dropWhenEmpty,
    bool unspecifiedWhenEmpty = false,
  }) {
    final l = context.appLocalizations;
    return ListItem.open(
      title: Text(title),
      subtitle: Text(switch (servers) {
        [] => unspecifiedWhenEmpty ? l.notSpecified : l.none,
        [final only] => only,
        _ => l.itemsCount(servers.length),
      }),
      widget: ListEditView(
        title: title,
        description: description,
        items: servers,
        itemMaxLength: TextInputLimits.dnsServer,
        titleBuilder: Text.new,
      ),
      onChanged: (value) {
        if (value is! List) {
          return;
        }
        _setList(
          ref,
          key: key,
          servers: List<String>.from(value),
          shown: servers,
          update: update,
          dropWhenEmpty: dropWhenEmpty,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    final target = _target;
    final state = ref.watch(target.select((state) => state));
    final dns = _display(state);
    final picked = state.keys.difference(_shownKeys).length;
    return Scaffold(
      title: 'DNS',
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.sectionsTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: [
          if (target.issues case final issues?)
            CustomIssuesBanner(issues: ref.watch(issues)),
          generateSection(
            items: [
              ListItem.toggle(
                title: Text(l.status),
                value: dns.enable,
                onChanged: (value) => _put(
                  ref,
                  DnsOverrideKey.enable,
                  (dns) => dns.copyWith(enable: value),
                ),
              ),
              ListItem<DnsMode>.options(
                title: Text(l.dnsMode),
                options: _enhancedModes,
                value: dns.enhancedMode,
                textBuilder: _enhancedModeValue,
                onChanged: (mode) => _put(
                  ref,
                  DnsOverrideKey.enhancedMode,
                  (dns) => dns.copyWith(enhancedMode: mode),
                ),
              ),
            ],
            footer: dns.enable ? null : l.statusDesc,
          ),
          generateSection(
            items: [_policyRow(context, ref, dns.nameserverPolicy)],
            footer: dns.nameserverPolicy.length > 1
                ? l.dnsPolicyOrderDesc
                : null,
          ),
          generateSection(
            items: [
              _serverRow(
                context,
                ref,
                key: DnsOverrideKey.nameserver,
                title: l.dnsOtherDomains,
                description: l.nameserverDesc,
                servers: dns.nameserver,
                update: (dns, servers) => dns.copyWith(nameserver: servers),
                dropWhenEmpty: true,
              ),
            ],
            footer: dns.nameserver.length > 1 ? l.dnsParallelDesc : null,
          ),
          generateSection(
            title: l.dnsSpecifiedSeparately,
            items: [
              _serverRow(
                context,
                ref,
                key: DnsOverrideKey.directNameserver,
                title: l.dnsDirectDomains,
                description: l.directNameserverDesc,
                servers: dns.directNameserver,
                update: (dns, servers) =>
                    dns.copyWith(directNameserver: servers),
                dropWhenEmpty: false,
                unspecifiedWhenEmpty: true,
              ),
              _serverRow(
                context,
                ref,
                key: DnsOverrideKey.proxyServerNameserver,
                title: l.dnsProxyServerDomains,
                description: l.proxyServerNameserverDesc,
                servers: dns.proxyServerNameserver,
                update: (dns, servers) =>
                    dns.copyWith(proxyServerNameserver: servers),
                dropWhenEmpty: false,
                unspecifiedWhenEmpty: true,
              ),
              _serverRow(
                context,
                ref,
                key: DnsOverrideKey.defaultNameserver,
                title: l.dnsServerDomains,
                description: l.defaultNameserverDesc,
                servers: dns.defaultNameserver,
                update: (dns, servers) =>
                    dns.copyWith(defaultNameserver: servers),
                dropWhenEmpty: true,
                unspecifiedWhenEmpty: true,
              ),
            ],
          ),
          generateSection(
            items: [
              ListItem.open(
                title: Text(l.advancedSettings),
                subtitle: picked == 0
                    ? null
                    : Text(l.settingsCount(picked)),
                widget: DnsView.profile(profileId),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
