// Vicinia tests — nearby Macs: one entry per announced service and advertised
// host and port across network interfaces, distinct services kept apart,
// disappearance and cancellation, earlier callbacks dropped after a restart,
// Local Network denial told apart from other conditions, one browse shared by
// every visible catalog, none while a session owns the network, matching to
// saved Macs, and no side effect on identities, profiles or sessions.
// Browse and resolution events are injected; the last cases run real DNS-SD
// resolutions that receive no answer or are refused at once. None of this is
// real-device evidence.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

@MainActor
@Suite("Nearby Mac discovery", .serialized)
struct DiscoveryServiceTests {
    /// Injected browse and resolution events.
    @MainActor final class Backend {
        final class Operation: DiscoveryOperation {
            private(set) var cancelled = false
            func cancel() { cancelled = true }
        }
        struct Browse {
            let deliver: @MainActor (BrowseEvent) -> Void
            let operation: Operation
        }
        struct Resolve {
            let service: ServiceInstance
            let interface: Int
            let deliver: @MainActor (ServiceResolution) -> Void
            let operation: Operation
        }
        private(set) var browses: [Browse] = []
        private(set) var resolves: [Resolve] = []

        var backend: DiscoveryBackend {
            DiscoveryBackend(browse: { [unowned self] deliver in
                let operation = Operation()
                browses.append(Browse(deliver: deliver, operation: operation))
                return operation
            }, resolve: { [unowned self] service, interface, deliver in
                let operation = Operation()
                resolves.append(Resolve(service: service, interface: interface, deliver: deliver, operation: operation))
                return operation
            })
        }

        func resolve(_ service: ServiceInstance, _ interface: Int) -> Resolve? {
            resolves.last { $0.service == service && $0.interface == interface }
        }
    }

    private static func service(_ name: String) -> ServiceInstance {
        ServiceInstance(name: name, type: "_rfb._tcp.", domain: "local.")
    }

    private func running(_ backend: Backend, slot: LiveSessionSlot = LiveSessionSlot(),
                         emptyAfter: Duration = .seconds(60)) -> DiscoveryService {
        let discovery = DiscoveryService(slot: slot, backend: backend.backend, emptyAfter: emptyAfter)
        discovery.setCatalog(UUID(), visible: true)
        backend.browses.last?.deliver(.condition(.ready))
        return discovery
    }

    @Test func theSameServiceOnTwoInterfacesIsOneMac() throws {
        let backend = Backend()
        let discovery = running(backend)
        let mini = Self.service("Studio Mac mini")
        backend.browses[0].deliver(.results([mini: [1, 16]]))
        #expect(backend.resolves.count == 2 && discovery.status == .searching)
        try #require(backend.resolve(mini, 1)).deliver(.resolved(host: "Studio-Mac-mini.local.", port: 5900))
        try #require(backend.resolve(mini, 16)).deliver(.resolved(host: "studio-mac-mini.local.", port: 5900))
        #expect(discovery.macs.count == 1 && discovery.status == .populated)
        let mac = try #require(discovery.macs.first)
        #expect(mac.name == "Studio Mac mini")
        #expect(NearbyMac.canonical(mac.host) == "studio-mac-mini.local" && !mac.host.hasSuffix("."))
        #expect(mac.endpoint.port == 5900)
    }

    @Test func oneNameAdvertisingTwoHostsIsTwoMacs() throws {
        let backend = Backend()
        let discovery = running(backend)
        let shared = Self.service("Office")
        backend.browses[0].deliver(.results([shared: [4, 7]]))
        try #require(backend.resolve(shared, 4)).deliver(.resolved(host: "office-a.local.", port: 5900))
        try #require(backend.resolve(shared, 7)).deliver(.resolved(host: "office-b.local.", port: 5900))
        #expect(Set(discovery.macs.map(\.host)) == ["office-a.local", "office-b.local"])
    }

    @Test func twoNamesOnTheSameHostAreTwoMacs() throws {
        let backend = Backend()
        let discovery = running(backend)
        let a = Self.service("Studio"), b = Self.service("Studio (2)")
        backend.browses[0].deliver(.results([a: [4], b: [4]]))
        try #require(backend.resolve(a, 4)).deliver(.resolved(host: "mac.local.", port: 5900))
        try #require(backend.resolve(b, 4)).deliver(.resolved(host: "mac.local.", port: 5900))
        #expect(discovery.macs.map(\.name) == ["Studio", "Studio (2)"])
    }

    @Test func theAdvertisedPortIsKept() throws {
        let backend = Backend()
        let discovery = running(backend)
        let mac = Self.service("Lab")
        backend.browses[0].deliver(.results([mac: []]))                     // no interface reported: any
        let resolve = try #require(backend.resolve(mac, 0))
        resolve.deliver(.resolved(host: "lab.example.", port: 5901))
        #expect(discovery.macs.first?.endpoint == ConnectionEndpoint(host: "lab.example", port: 5901))
    }

    @Test func aVanishedServiceIsRemovedAndItsResolutionCancelled() throws {
        let backend = Backend()
        let discovery = running(backend)
        let a = Self.service("A"), b = Self.service("B")
        backend.browses[0].deliver(.results([a: [4], b: [4]]))
        try #require(backend.resolve(a, 4)).deliver(.resolved(host: "a.local.", port: 5900))
        let pendingB = try #require(backend.resolve(b, 4))
        #expect(discovery.macs.count == 1)
        backend.browses[0].deliver(.results([:]))
        #expect(pendingB.operation.cancelled && discovery.macs.isEmpty && discovery.status == .searching)
        pendingB.deliver(.resolved(host: "b.local.", port: 5900))            // too late: dropped
        #expect(discovery.macs.isEmpty)
    }

    @Test func aServiceStillSeenOnAnotherInterfaceStays() throws {
        let backend = Backend()
        let discovery = running(backend)
        let mini = Self.service("Mac mini")
        backend.browses[0].deliver(.results([mini: [1, 16]]))
        try #require(backend.resolve(mini, 1)).deliver(.resolved(host: "mini.local.", port: 5900))
        let second = try #require(backend.resolve(mini, 16))
        backend.browses[0].deliver(.results([mini: [1]]))                     // interface 16 gone
        #expect(second.operation.cancelled && discovery.macs.count == 1)
        second.deliver(.resolved(host: "elsewhere.local.", port: 5900))       // its late result is dropped
        #expect(discovery.macs.map(\.host) == ["mini.local"])
        backend.browses[0].deliver(.results([:]))
        #expect(discovery.macs.isEmpty)
    }

    @Test func afterAStopNoEarlierCallbackCounts() throws {
        let backend = Backend()
        let discovery = DiscoveryService(slot: LiveSessionSlot(), backend: backend.backend, emptyAfter: .seconds(60))
        let catalog = UUID()
        discovery.setCatalog(catalog, visible: true)
        let first = backend.browses[0]
        first.deliver(.condition(.ready))
        let mini = Self.service("Mac mini")
        first.deliver(.results([mini: [4]]))
        let oldResolve = try #require(backend.resolve(mini, 4))
        discovery.setCatalog(catalog, visible: false)
        #expect(first.operation.cancelled && oldResolve.operation.cancelled)
        #expect(discovery.status == .idle && !discovery.isRunning && discovery.macs.isEmpty)
        discovery.setCatalog(catalog, visible: true)
        #expect(backend.browses.count == 2 && discovery.status == .searching)
        oldResolve.deliver(.resolved(host: "old.local.", port: 5900))         // earlier generation
        first.deliver(.results([Self.service("Old"): [4]]))
        first.deliver(.condition(.failed(denied: true)))
        #expect(discovery.macs.isEmpty && discovery.status == .searching && backend.resolves.count == 1)
        backend.browses[1].deliver(.condition(.ready))
        backend.browses[1].deliver(.results([mini: [4]]))
        try #require(backend.resolve(mini, 4)).deliver(.resolved(host: "mini.local.", port: 5900))
        #expect(discovery.macs.map(\.host) == ["mini.local"])
    }

    @Test func localNetworkDenialIsToldApartFromOtherConditions() throws {
        let backend = Backend()
        let discovery = running(backend)
        let browse = backend.browses[0]
        #expect(discovery.status == .searching)                              // permission not refused (yet)
        browse.deliver(.condition(.waiting(denied: true)))
        #expect(discovery.status == .denied)
        browse.deliver(.condition(.ready))                                    // access granted afterwards
        #expect(discovery.status == .searching)
        browse.deliver(.condition(.waiting(denied: false)))
        #expect(discovery.status == .unavailable)
        browse.deliver(.condition(.failed(denied: false)))
        #expect(discovery.status == .unavailable)
        browse.deliver(.condition(.failed(denied: true)))
        #expect(discovery.status == .denied)
        // A resolution refused by the same policy reports the denial too.
        browse.deliver(.condition(.ready))
        let mini = Self.service("Mac mini")
        browse.deliver(.results([mini: [4]]))
        try #require(backend.resolve(mini, 4)).deliver(.failed(denied: true))
        #expect(discovery.status == .denied && discovery.macs.isEmpty)
    }

    @Test func nothingFoundForAWhileIsEmptyAndEntriesAreHiddenWhileTheBrowseCannotSee() async throws {
        let backend = Backend()
        let discovery = running(backend, emptyAfter: .milliseconds(50))
        #expect(discovery.status == .searching)
        for _ in 0..<200 where discovery.status != .empty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(discovery.status == .empty)
        let mini = Self.service("Mac mini")
        backend.browses[0].deliver(.results([mini: [4]]))
        try #require(backend.resolve(mini, 4)).deliver(.resolved(host: "mini.local.", port: 5900))
        #expect(discovery.status == .populated)
        backend.browses[0].deliver(.condition(.waiting(denied: false)))
        #expect(discovery.status == .unavailable && discovery.macs.isEmpty && !discovery.isNearby(Self.saved("mini.local")))
        backend.browses[0].deliver(.condition(.ready))
        #expect(discovery.status == .populated && discovery.macs.count == 1)
    }

    @Test func aFailedResolutionIsNotRetriedUntilTryAgain() throws {
        let backend = Backend()
        let discovery = running(backend)
        let mini = Self.service("Mac mini")
        backend.browses[0].deliver(.results([mini: [4]]))
        try #require(backend.resolve(mini, 4)).deliver(.failed(denied: false))
        backend.browses[0].deliver(.results([mini: [4]]))
        #expect(backend.resolves.count == 1 && discovery.macs.isEmpty)
        discovery.retry()
        #expect(backend.browses.count == 2 && backend.browses[0].operation.cancelled)
        backend.browses[1].deliver(.condition(.ready))
        backend.browses[1].deliver(.results([mini: [4]]))
        #expect(backend.resolves.count == 2)
    }

    @Test func everyVisibleCatalogSharesOneBrowse() {
        let backend = Backend()
        let discovery = DiscoveryService(slot: LiveSessionSlot(), backend: backend.backend)
        let a = UUID(), b = UUID()
        discovery.setCatalog(a, visible: true)
        discovery.setCatalog(b, visible: true)
        #expect(backend.browses.count == 1)
        discovery.setCatalog(a, visible: false)                               // window A gone or inactive
        #expect(discovery.isRunning && !backend.browses[0].operation.cancelled)
        discovery.setCatalog(b, visible: false)
        #expect(!discovery.isRunning && backend.browses[0].operation.cancelled && discovery.status == .idle)
        discovery.setCatalog(b, visible: true)
        #expect(backend.browses.count == 2)
    }

    @Test func nothingIsBrowsedWhileASessionIsReservedOpenOrClosing() throws {
        let backend = Backend()
        let slot = LiveSessionSlot()
        let discovery = running(backend, slot: slot)
        let claim = try #require(slot.claim(trust: "mac.local"))
        #expect(!discovery.isRunning && backend.browses[0].operation.cancelled)
        discovery.setCatalog(UUID(), visible: true)                           // another window's catalog appears
        #expect(!discovery.isRunning && backend.browses.count == 1)
        slot.beginTeardown(claim)
        #expect(!discovery.isRunning)
        slot.finish(claim)
        #expect(discovery.isRunning && backend.browses.count == 2)
        // A request refused before any session existed also frees the network.
        let refused = try #require(slot.claim())
        #expect(!discovery.isRunning)
        slot.finish(refused)
        #expect(discovery.isRunning && backend.browses.count == 3)
    }

    private static func saved(_ host: String, _ port: UInt16 = 5900) -> ConnectionEndpoint {
        ConnectionEndpoint(host: host, port: port)
    }

    private static func profile(_ host: String, _ port: UInt16 = 5900, user: String?) -> ConnectionProfile {
        ConnectionProfile(id: UUID(), name: nil, endpoint: saved(host, port), username: user, credentialReference: nil,
                          hostTrustIdentifier: nil, lastSuccessfulConnection: nil, preferences: ProfilePreferences(),
                          created: Date())
    }

    @Test func savedMacsMatchByHostNameAndPortOnly() {
        let mac = NearbyMac(service: Self.service("Studio"), host: "Studio-Mac.local", port: 5900)
        #expect(mac.matches(Self.saved("studio-mac.local")))
        #expect(mac.matches(Self.saved("STUDIO-MAC.LOCAL.")))                 // case and one root dot ignored
        #expect(!mac.matches(Self.saved("studio-mac.local..")))
        #expect(!mac.matches(Self.saved("studio-mac.local", 5901)))           // another port
        #expect(!mac.matches(Self.saved("Studio")))                           // the service name is no address
        #expect(!mac.matches(Self.saved("192.0.2.10")))                       // never by IP address
        let other = NearbyMac(service: Self.service("Lab"), host: "lab.local", port: 5901)
        let anna = Self.profile("studio-mac.local.", user: "anna")
        #expect(mac.route(among: [anna, Self.profile("lab.local", 5901, user: "bob")]) == .saved(anna.id))
        #expect(other.route(among: [anna]) == .unsaved(ConnectionEndpoint(host: "lab.local", port: 5901), name: "Lab"))
        #expect(anna.endpoint.host == "studio-mac.local.")                    // the saved spelling is never rewritten
    }

    @Test func severalSavedAccountsForOneMacAreAChoice() {
        let mac = NearbyMac(service: Self.service("Studio"), host: "studio.local", port: 5900)
        let anna = Self.profile("studio.local", user: "anna"), bob = Self.profile("Studio.local", user: "bob")
        #expect(mac.route(among: [anna, bob]) == .choose([anna.id, bob.id]))
    }

    /// Discovery touches no identity, no saved profile and no session.
    @Test func discoveryHasNoSideEffect() throws {
        let backend = Backend()
        let slot = LiveSessionSlot()
        let discovery = running(backend, slot: slot)
        let host = "discovery-test-\(UUID().uuidString).local"
        let mini = Self.service("Mac mini")
        backend.browses[0].deliver(.results([mini: [1, 16]]))
        try #require(backend.resolve(mini, 1)).deliver(.resolved(host: host + ".", port: 5900))
        try #require(backend.resolve(mini, 16)).deliver(.resolved(host: host + ".", port: 5900))
        #expect(discovery.macs.count == 1)
        for id in [host, host + ".", HostTrust.identifier(for: Self.saved(host, 5901))] {
            #expect(try HostKeyPinStore.pinned(host: id) == nil)
        }
        #expect(!slot.isLive && !slot.isTearingDown && !slot.ownsTrust(host))
        discovery.setCatalog(UUID(), visible: false)
        #expect(discovery.isRunning)                                          // the first catalog is still shown
    }

    /// The system resolver: an unanswered resolution fails after its bound,
    /// once; a cancelled one delivers nothing. Its DNS-SD reference is
    /// released on its own queue (Thread Sanitizer runs cover this case).
    @Test(.timeLimit(.minutes(1))) func anUnansweredSystemResolutionFailsOnceAndACancelledOneIsSilent() async throws {
        let service = ServiceInstance(name: "vicinia-test-\(UUID().uuidString)", type: "_rfb._tcp", domain: "local.")
        @MainActor final class Outcomes { var values: [ServiceResolution] = [] }
        let outcomesBox = Outcomes(), cancelledBox = Outcomes()
        let started = ContinuousClock.now
        let answered = DiscoveryBackend.system.resolve(service, 0) { outcomesBox.values.append($0) }
        let cancelled = DiscoveryBackend.system.resolve(service, 0) { cancelledBox.values.append($0) }
        cancelled.cancel()
        while outcomesBox.values.isEmpty, ContinuousClock.now - started < .seconds(20) { try await Task.sleep(for: .milliseconds(50)) }
        let elapsed = ContinuousClock.now - started
        try await Task.sleep(for: .milliseconds(300))
        answered.cancel()                                                     // after the end: no effect
        try await Task.sleep(for: .milliseconds(100))
        #expect(outcomesBox.values.count == 1)
        #expect(outcomesBox.values.first.map { if case .failed = $0 { true } else { false } } == true)
        #expect(elapsed >= .seconds(DiscoveryService.resolveTimeoutSeconds) - .milliseconds(100))
        #expect(cancelledBox.values.isEmpty)
    }

    /// The system resolver: a result already on its way to the main actor when
    /// its resolution is cancelled is not delivered. A name longer than a DNS
    /// label is refused as soon as the resolution starts, so once the
    /// resolver's queue has started both resolutions, both results wait for
    /// the main actor, in that order. The one cancelled then is dropped; the
    /// other, which arrives after it, proves both were waiting.
    @Test(.timeLimit(.minutes(1))) func aSystemResolutionCancelledWhileItsResultWaitsDeliversNothing() async {
        let refused = ServiceInstance(name: String(repeating: "x", count: 64), type: "_rfb._tcp", domain: "local.")
        @MainActor final class Outcomes { var values: [ServiceResolution] = [] }
        let cancelledBox = Outcomes(), deliveredBox = Outcomes()
        let cancelled = DiscoveryBackend.system.resolve(refused, 0) { cancelledBox.values.append($0) }
        _ = DiscoveryBackend.system.resolve(refused, 0) { deliveredBox.values.append($0) }
        SRVResolution.queue.sync {}                                           // both were started, and refused
        cancelled.cancel()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
        #expect(deliveredBox.values == [.failed(denied: false)])
        #expect(cancelledBox.values.isEmpty)
    }

    /// The system resolver: once its queue has ended a cancelled resolution,
    /// nothing keeps it (or what its result would have reached) alive; in
    /// particular not its timeout, which is still to come.
    @Test func aCancelledSystemResolutionIsNotKeptUntilItsTimeout() {
        let service = ServiceInstance(name: "vicinia-test-\(UUID().uuidString)", type: "_rfb._tcp", domain: "local.")
        var resolution: (any DiscoveryOperation)? = DiscoveryBackend.system.resolve(service, 0) { _ in }
        weak let kept = resolution
        resolution?.cancel()
        resolution = nil
        SRVResolution.queue.sync {}                                           // started, then ended by the cancellation
        #expect(kept == nil)
    }
}
