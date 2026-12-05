import 'package:fl_clash/common/service_probe.dart';
import 'package:fl_clash/models/models.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'core.dart';
import 'route_state.dart';
import 'routed_probe.dart';

part 'generated/outbound_ip.g.dart';

/// Keyed by the outbound a lookup pins: a node name, `DIRECT`, or
/// [routedOutbound] for whatever the rules pick right now.
@Riverpod(keepAlive: true)
class OutboundIpProbe extends _$OutboundIpProbe
    with RoutedProbe<String, IpInfo> {
  @override
  RoutedProbeState<String, IpInfo> build() => buildProbe();

  @override
  Future<Map<String, ProbeAnswer<IpInfo>>> probe(
    String target,
    RouteState route,
  ) async {
    // Unsynced is not "not proxied": before the first route snapshot the
    // tracker still reports proxied=false, and asking DIRECT then fetches
    // the echo URLs straight from the app process — iOS prefers IPv6 and
    // the tunnel is IPv4-only, so the answer is the device's own IPv6
    // instead of the node egress (0.1.26 showed 2408:894e:...). Only claim
    // DIRECT once the route state has synced and says the core is not
    // proxying; before that the routed path (mixed proxy) is correct in
    // both states, and it self-corrects to DIRECT after the sync lands.
    final proxyName =
        target == routedOutbound && route.synced && !route.proxied
            ? directOutbound
            : target;
    final result = await lookupOutboundIp(
      ref.read(coreHandlerProvider),
      proxyName,
    );
    final value = parseOutboundIp(result);
    final exit = result.chains.firstOrNull;
    return {
      target: ProbeAnswer(
        value: value,
        coreEpoch: result.coreEpoch,
        routeVersion: result.routeVersion,
        hits: result.hits,
        timedOut: result.error == probeErrorTimeout,
      ),
      // A node leaves through the same address whatever it is asked for.
      if (value != null && exit != null && exit != target)
        exit: ProbeAnswer(
          value: value,
          coreEpoch: result.coreEpoch,
          routeVersion: result.routeVersion,
          hits: result.nodeHits,
        ),
    };
  }
}
