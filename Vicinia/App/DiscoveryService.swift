// Vicinia — nearby Macs: a Bonjour browse for Screen Sharing services
// (`_rfb._tcp`), each announced instance resolved to the host name and port
// it advertises. One shared instance serves every window. It runs only while
// a catalog is visible in an active scene and no session is reserved, open or
// closing, so a session never shares the network with discovery traffic.
// SPDX-License-Identifier: MIT
//
// A discovered Mac is an observation, nothing more: it is not authenticated,
// not proven online and not proven to offer High Performance Screen Sharing.
// Discovery never connects, never opens a connection to probe a service, never
// reads credentials and never reads or saves a Mac's identity; only the
// person's explicit connection does any of that. Four identities stay apart:
// the DNS-SD service instance (here), the logical endpoint it resolves to (a
// host name and port, resolved again when connecting), the saved profile UUID
// and the Mac's authenticated identity.

import Foundation
import Network
import Observation
import Synchronization
import dnssd

/// A Screen Sharing service instance as announced (its DNS-SD identity).
struct ServiceInstance: Hashable, Sendable {
    let name: String
    let type: String
    let domain: String
}

/// A nearby Mac: one announced service instance and the host and port it
/// advertises. The same instance reached through several network interfaces
/// is one Mac; the same name advertising another host, or another name on the
/// same host, is another.
struct NearbyMac: Identifiable, Hashable, Sendable {
    struct ID: Hashable, Sendable {
        let service: ServiceInstance
        /// The advertised host, compared without case and without the DNS root dot.
        let host: String
        let port: UInt16
    }

    let service: ServiceInstance
    /// The advertised host (SRV target) without the DNS root dot.
    let host: String
    /// The advertised port: never assumed to be the standard one.
    let port: UInt16

    var id: ID { ID(service: service, host: Self.canonical(host), port: port) }
    var name: String { service.name }
    /// Where an unsaved connection to it goes; resolved again when connecting.
    var endpoint: ConnectionEndpoint { ConnectionEndpoint(host: host, port: port) }

    /// Whether a saved endpoint names this Mac's advertised host and port:
    /// for display and routing only. Host names are compared without case and
    /// without one trailing root dot; the port must be equal. Service names
    /// and IP addresses are never matched, and the saved spelling, trust
    /// identifier and identity stay exactly as they are.
    func matches(_ endpoint: ConnectionEndpoint) -> Bool {
        endpoint.port == port && Self.canonical(endpoint.host) == Self.canonical(host)
    }

    static func canonical(_ host: String) -> String {
        (host.hasSuffix(".") ? String(host.dropLast()) : host).lowercased()
    }

    /// How connecting to this Mac proceeds, given the saved profiles.
    enum Route: Equatable, Sendable {
        /// Exactly one saved profile names it: that profile, as saved.
        case saved(UUID)
        /// Several saved profiles (other accounts) name it: the person chooses;
        /// none is picked for them.
        case choose([UUID])
        /// No saved profile names it: a new connection to the advertised host and port.
        case unsaved(ConnectionEndpoint, name: String)
    }

    func route(among profiles: [ConnectionProfile]) -> Route {
        let saved = profiles.filter { matches($0.endpoint) }.map(\.id)
        return switch saved.count {
        case 0: .unsaved(endpoint, name: name)
        case 1: .saved(saved[0])
        default: .choose(saved)
        }
    }
}

/// A started browse or resolution; `cancel()` stops it and no result follows.
protocol DiscoveryOperation: AnyObject {
    func cancel()
}

/// The browser's condition, as reported by the system.
enum BrowserCondition: Equatable, Sendable {
    case ready
    /// `denied`: the system refused Local Network access (DNS-SD policy denial).
    case waiting(denied: Bool)
    case failed(denied: Bool)
}

enum BrowseEvent: Sendable {
    case condition(BrowserCondition)
    /// Every announced instance now, with the indices of the interfaces it
    /// was seen on (0: any interface).
    case results([ServiceInstance: Set<Int>])
}

enum ServiceResolution: Equatable, Sendable {
    case resolved(host: String, port: UInt16)
    case failed(denied: Bool)
}

/// Where browse events and resolutions come from: the system, or a test.
/// Results are delivered on the main actor, never after `cancel()`.
struct DiscoveryBackend {
    var browse: @MainActor (_ deliver: @escaping @MainActor (BrowseEvent) -> Void) -> any DiscoveryOperation
    var resolve: @MainActor (_ service: ServiceInstance, _ interface: Int,
                             _ deliver: @escaping @MainActor (ServiceResolution) -> Void) -> any DiscoveryOperation

    static let system = DiscoveryBackend(
        browse: { BonjourBrowse(deliver: $0) },
        resolve: { SRVResolution.start($0, interface: $1, deliver: $2) })
}

@MainActor
@Observable
final class DiscoveryService {
    enum Status: Equatable, Sendable {
        /// Not running: no catalog is visible in an active scene, or a session owns the network.
        case idle
        case searching
        /// Still searching, and nothing was found for a while.
        case empty
        case populated
        /// Local Network access is off for Vicinia.
        case denied
        /// The system could not browse (for example, no usable network).
        case unavailable
    }

    nonisolated static let serviceType = "_rfb._tcp"
    /// How long a resolution may take before it counts as failed.
    nonisolated static let resolveTimeoutSeconds = 5

    private(set) var status = Status.idle
    /// Nearby Macs, by name, then host.
    private(set) var macs: [NearbyMac] = []

    @ObservationIgnored private let backend: DiscoveryBackend
    @ObservationIgnored private let slot: LiveSessionSlot
    @ObservationIgnored private let emptyAfter: Duration
    /// Catalogs shown in an active scene.
    @ObservationIgnored private var visible: Set<UUID> = []
    /// Bumped by every start and stop: a callback of another generation is dropped.
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var browser: (any DiscoveryOperation)?
    @ObservationIgnored private var condition = BrowserCondition.ready
    @ObservationIgnored private var waitedLong = false
    @ObservationIgnored private var emptyTimer: Task<Void, Never>?

    private struct ResolveKey: Hashable {
        let service: ServiceInstance
        let interface: Int
    }
    @ObservationIgnored private var observed: [ServiceInstance: Set<Int>] = [:]
    /// Resolutions under way, each with its own token: a result is accepted
    /// only from the resolution currently pending for its key.
    @ObservationIgnored private var pending: [ResolveKey: (token: UUID, operation: any DiscoveryOperation)] = [:]
    @ObservationIgnored private var resolved: [ResolveKey: NearbyMac] = [:]
    /// Resolutions that failed or timed out: not retried until Try Again.
    @ObservationIgnored private var unresolvable: Set<ResolveKey> = []

    static let shared = DiscoveryService(slot: .shared)

    init(slot: LiveSessionSlot, backend: DiscoveryBackend = .system, emptyAfter: Duration = .seconds(10)) {
        self.slot = slot
        self.backend = backend
        self.emptyAfter = emptyAfter
        slot.onOwnershipChange = { [weak self] in self?.reevaluate() }
    }

    var isRunning: Bool { browser != nil }

    /// A catalog became visible in an active scene, or stopped being so.
    func setCatalog(_ id: UUID, visible shown: Bool) {
        if shown { visible.insert(id) } else { visible.remove(id) }
        reevaluate()
    }

    /// Try Again: a fresh browse, when discovery may run at all.
    func retry() {
        stop()
        reevaluate()
    }

    /// Whether a saved endpoint is currently seen nearby (transient; never stored).
    func isNearby(_ endpoint: ConnectionEndpoint) -> Bool {
        macs.contains { $0.matches(endpoint) }
    }

    /// Runs only while some catalog is shown in an active scene and no
    /// session is reserved, connecting, open or closing in any window.
    private func reevaluate() {
        let eligible = !visible.isEmpty && !slot.isLive && !slot.isTearingDown
        if eligible, browser == nil { start() } else if !eligible, browser != nil { stop() }
    }

    private func start() {
        generation += 1
        let current = generation
        condition = .ready
        waitedLong = false
        status = .searching
        emptyTimer = Task { [weak self, emptyAfter] in
            try? await Task.sleep(for: emptyAfter)
            guard let self, !Task.isCancelled, self.generation == current else { return }
            self.waitedLong = true
            self.refresh()
        }
        browser = backend.browse { [weak self] event in
            guard let self, self.generation == current else { return }     // an earlier browse
            self.handle(event)
        }
    }

    private func stop() {
        generation += 1
        browser?.cancel()
        browser = nil
        emptyTimer?.cancel()
        emptyTimer = nil
        clearObservations()
        status = .idle
    }

    private func clearObservations() {
        for entry in pending.values { entry.operation.cancel() }
        pending = [:]
        observed = [:]
        resolved = [:]
        unresolvable = []
        macs = []
    }

    private func handle(_ event: BrowseEvent) {
        switch event {
        case .condition(let c):
            condition = c                               // entries are shown only while ready
        case .results(let now):
            observe(now)
        }
        refresh()
    }

    /// Follows what is announced now: a vanished instance or interface ends
    /// its resolution and its entry; a new one is resolved once.
    private func observe(_ now: [ServiceInstance: Set<Int>]) {
        observed = now.mapValues { $0.isEmpty ? [0] : $0 }
        let wanted = Set(observed.flatMap { service, interfaces in interfaces.map { ResolveKey(service: service, interface: $0) } })
        for key in Set(pending.keys).subtracting(wanted) { pending.removeValue(forKey: key)?.operation.cancel() }
        for key in Set(resolved.keys).subtracting(wanted) { resolved[key] = nil }
        unresolvable.formIntersection(wanted)
        let current = generation
        for key in wanted where pending[key] == nil && resolved[key] == nil && !unresolvable.contains(key) {
            let token = UUID()
            let operation = backend.resolve(key.service, key.interface) { [weak self] outcome in
                guard let self, self.generation == current, self.pending[key]?.token == token else { return } // stopped, vanished or replaced
                self.pending[key] = nil
                switch outcome {
                case .resolved(let host, let port):
                    let target = host.hasSuffix(".") ? String(host.dropLast()) : host
                    self.resolved[key] = NearbyMac(service: key.service, host: target, port: port)
                case .failed(let denied):
                    self.unresolvable.insert(key)
                    if denied { self.condition = .waiting(denied: true) }
                }
                self.refresh()
            }
            pending[key] = (token, operation)
        }
    }

    /// One entry per instance, advertised host and port, however many
    /// interfaces reached it.
    private func refresh() {
        guard browser != nil else { macs = []; status = .idle; return }
        var unique: [NearbyMac.ID: NearbyMac] = [:]
        if condition == .ready {                        // nothing is shown while the browse cannot see
            for mac in resolved.values where unique[mac.id] == nil { unique[mac.id] = mac }
        }
        macs = unique.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.host < $1.host : order == .orderedAscending
        }
        status = switch condition {
        case .waiting(denied: true), .failed(denied: true): .denied
        case .waiting, .failed: .unavailable
        case .ready: macs.isEmpty ? (waitedLong ? .empty : .searching) : .populated
        }
    }
}

// MARK: - System backend

/// The Bonjour browse, with default parameters (no peer-to-peer). Delivered
/// on the main queue; nothing is delivered after `cancel()`.
private final class BonjourBrowse: DiscoveryOperation, Sendable {
    private let browser: NWBrowser

    init(deliver: @escaping @MainActor (BrowseEvent) -> Void) {
        browser = NWBrowser(for: .bonjour(type: DiscoveryService.serviceType, domain: nil), using: NWParameters())
        browser.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: deliver(.condition(.ready))
                case .waiting(let error): deliver(.condition(.waiting(denied: Self.isPolicyDenied(error))))
                case .failed(let error): deliver(.condition(.failed(denied: Self.isPolicyDenied(error))))
                case .setup, .cancelled: break
                @unknown default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { results, _ in
            var instances: [ServiceInstance: Set<Int>] = [:]
            for result in results {
                guard case .service(let name, let type, let domain, let interface) = result.endpoint else { continue }
                var indices = Set(result.interfaces.map(\.index))
                if let interface { indices.insert(interface.index) }
                instances[ServiceInstance(name: name, type: type, domain: domain), default: []].formUnion(indices)
            }
            MainActor.assumeIsolated { deliver(.results(instances)) }
        }
        browser.start(queue: .main)
    }

    func cancel() {
        browser.stateUpdateHandler = nil
        browser.browseResultsChangedHandler = nil
        browser.cancel()
    }

    static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { Int(code) == kDNSServiceErr_PolicyDenied } else { false }
    }
}

/// One DNS-SD SRV resolution (`DNSServiceResolve`): a multicast DNS query for
/// the instance's advertised host and port; no connection is opened to the
/// Mac. Bounded by `DiscoveryService.resolveTimeoutSeconds`. Every DNS-SD call, the
/// reply and the release run on one serial queue, so the reference is
/// deallocated there, exactly once; the result is delivered on the main
/// actor, never after a `cancel()` made there: one that was already on its
/// way to the main actor is dropped when it arrives.
final class SRVResolution: DiscoveryOperation, @unchecked Sendable {
    /// Serial; nothing on it waits for the main actor.
    static let queue = DispatchQueue(label: "it.danielebufarini.vicinia.discovery", qos: .utility)
    private let deliver: @MainActor (ServiceResolution) -> Void
    /// Set by `cancel()`, read on the main actor just before delivering.
    private let cancelled = Atomic(false)
    // Touched only on `queue`.
    private var reference: DNSServiceRef?
    private var context: UnsafeMutableRawPointer?
    private var done = false

    private init(deliver: @escaping @MainActor (ServiceResolution) -> Void) { self.deliver = deliver }

    fileprivate static func start(_ service: ServiceInstance, interface: Int,
                                  deliver: @escaping @MainActor (ServiceResolution) -> Void) -> SRVResolution {
        let operation = SRVResolution(deliver: deliver)
        queue.async { operation.begin(service, interface: interface) }
        return operation
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
        Self.queue.async { self.finish(nil) }
    }

    /// On `queue`.
    private func begin(_ service: ServiceInstance, interface: Int) {
        guard !done else { return }                     // cancelled before it began
        let context = Unmanaged.passRetained(self).toOpaque()   // released by `finish`
        self.context = context
        var reference: DNSServiceRef?
        let error = DNSServiceResolve(&reference, 0, UInt32(clamping: interface), service.name, service.type,
                                      service.domain, { _, _, _, error, _, target, port, _, _, context in
            guard let context else { return }
            let operation = Unmanaged<SRVResolution>.fromOpaque(context).takeUnretainedValue()
            if error == DNSServiceErrorType(kDNSServiceErr_NoError), let target {
                operation.finish(.resolved(host: String(cString: target), port: UInt16(bigEndian: port)))
            } else {
                operation.finish(.failed(denied: Int(error) == kDNSServiceErr_PolicyDenied))
            }
        }, context)
        guard error == DNSServiceErrorType(kDNSServiceErr_NoError), let reference else {
            finish(.failed(denied: Int(error) == kDNSServiceErr_PolicyDenied))
            return
        }
        self.reference = reference
        guard DNSServiceSetDispatchQueue(reference, Self.queue) == DNSServiceErrorType(kDNSServiceErr_NoError) else {
            finish(.failed(denied: false))
            return
        }
        // Until it ends the resolution is kept alive by `context`; the timeout does not keep it longer.
        Self.queue.asyncAfter(deadline: .now() + .seconds(DiscoveryService.resolveTimeoutSeconds)) { [weak self] in
            self?.finish(.failed(denied: false))
        }
    }

    /// On `queue`: ends the resolution once; nil (cancelled) delivers nothing.
    private func finish(_ outcome: ServiceResolution?) {
        guard !done else { return }
        done = true
        if let reference { DNSServiceRefDeallocate(reference) }
        reference = nil
        if let context { Unmanaged<SRVResolution>.fromOpaque(context).release() }
        context = nil
        guard let outcome else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard !self.cancelled.load(ordering: .relaxed) else { return }   // cancelled while this waited
                self.deliver(outcome)
            }
        }
    }
}
