import Foundation

// MARK: - MitmResourceRetry: post-tun.start module resource retry (P0-1)
//
// The extension core only fetches a MITM module's remote resources
// (script-path files etc.) at two moments: the post-commit fill
// right after config.apply — which runs BEFORE engine.start /
// tun.start, so the download races tunnel bring-up — and a manual
// mitm.fetchModule RPC. If that first fill fails, nothing ever
// retries: the resource stays missing in the extension core's
// store (its home is the App Group container, separate from the
// app core's sandbox store) and the module's script lines stay
// dead for the whole tunnel run.
//
// PacketTunnelProvider therefore re-checks mitm.moduleStatus a
// few times after tun.start succeeds and re-fetches the modules
// whose resources are still missing/failed. This file is the
// pure decision half of that loop — which modules to fetch, which
// are merely still downloading — kept free of provider state so
// RunnerTests can cover it directly. The scheduling, RPC and
// cancellation live in PacketTunnelProvider.

enum MitmResourceRetry {

    /// Seconds after tun.start at which moduleStatus is re-checked.
    /// Offsets from the start, not per-round sleeps: the first
    /// check leaves the post-commit fill time to finish (no
    /// duplicate download), the later ones cover a network that
    /// only becomes usable once the tunnel is fully up. Bounded:
    /// after the last check the loop gives up until the next
    /// tunnel start or a manual fetch from the module page.
    static let checkOffsetsSeconds: [TimeInterval] = [2, 5, 15, 30]

    /// What one mitm.moduleStatus answer asks the retry loop to do.
    struct Assessment: Equatable {
        /// In-force modules with at least one missing/failed
        /// resource: fetch these (mitm.fetchModule by name).
        /// De-duplicated, in status order.
        let modulesToFetch: [String]
        /// In-force modules whose resources are not settled yet
        /// (fetching, or a state this build does not know) but
        /// need no fetch this round: wait for the next check.
        let pendingModules: [String]

        /// Nothing to fetch and nothing in flight: every in-force
        /// module's resources are ok (or it has none), so the
        /// retry loop can end early.
        var isSettled: Bool {
            modulesToFetch.isEmpty && pendingModules.isEmpty
        }
    }

    /// Assesses one mitm.moduleStatus result value, shaped
    /// `{modules: [{name, inForce, problem?, resources:
    /// [{url, state, file?, error?}]}]}` (the same shape the Dart
    /// MitmModuleStatus DTO parses). Returns nil when the value
    /// does not have that shape at all, so the caller can log the
    /// round as unparsable and still try the next one instead of
    /// mistaking garbage for "all ok".
    ///
    /// Only inForce modules count: a module with a problem
    /// (unreadable / duplicate) or one that is off is not in
    /// force, and fetching its resources would not make it run.
    /// A module with both a fetching and a missing/failed
    /// resource is fetched — the missing one will not heal by
    /// waiting, and fetchModule refetches the module's URLs as a
    /// set anyway.
    static func assess(moduleStatusResult result: Any?) -> Assessment? {
        guard let object = result as? [String: Any],
              let modules = object["modules"] as? [Any] else {
            return nil
        }
        var modulesToFetch: [String] = []
        var pendingModules: [String] = []
        for entry in modules {
            guard let module = entry as? [String: Any],
                  let name = module["name"] as? String, !name.isEmpty,
                  module["inForce"] as? Bool == true else {
                continue
            }
            var needsFetch = false
            var isPending = false
            for resourceEntry in module["resources"] as? [Any] ?? [] {
                guard let resource = resourceEntry as? [String: Any],
                      let state = resource["state"] as? String else {
                    // A resource row without a readable state is
                    // not proof of ok; keep waiting on it.
                    isPending = true
                    continue
                }
                switch state {
                case "ok":
                    break
                case "missing", "failed":
                    needsFetch = true
                default:
                    // "fetching", and any state a newer core adds:
                    // not settled, but fetching now would only
                    // duplicate the download already in flight.
                    isPending = true
                }
            }
            if needsFetch {
                if !modulesToFetch.contains(name) {
                    modulesToFetch.append(name)
                }
            } else if isPending, !pendingModules.contains(name) {
                pendingModules.append(name)
            }
        }
        return Assessment(modulesToFetch: modulesToFetch,
                          pendingModules: pendingModules)
    }
}
