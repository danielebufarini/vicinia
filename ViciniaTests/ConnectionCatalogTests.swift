// Vicinia tests — the connection catalog's own rules: grid or list, what
// an empty section says, order and search, the name shown, the address and port entered in the editor, what a removal
// confirmation discloses and reports, which profile a connection belongs to
// (saved, new, or not saved at all), status in words, fingerprints, and how
// a session view reports Close, Cancel and Review, admission only as the
// credential sheet showed the Mac, the password of a connection that never
// started, and an editor whose Mac is gone. Each test uses its own directory
// and only test-only identity names.
// SPDX-License-Identifier: MIT

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Vicinia

@MainActor
@Suite("Connection catalog", .serialized)
struct ConnectionCatalogTests {
    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia catalog \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private static func profile(_ name: String?, _ host: String, user: String? = "anna", last: Date? = nil) -> ConnectionProfile {
        ConnectionProfile(id: UUID(), name: name, endpoint: ConnectionEndpoint(host: host, port: ConnectionEndpoint.defaultPort),
                          username: user, credentialReference: nil, hostTrustIdentifier: nil, lastSuccessfulConnection: last,
                          preferences: ProfilePreferences(), created: Date())
    }

    /// A grid where there is room for one; a list at compact width, at
    /// compact height and at every accessibility text size.
    @Test func theCatalogIsAGridOnlyAtRegularWidthAndOrdinaryTextSizes() {
        #expect(RootView.usesGrid(.regular, .large) && RootView.usesGrid(.regular, .xSmall) && RootView.usesGrid(.regular, .xxxLarge))
        for size in [DynamicTypeSize.accessibility1, .accessibility3, .accessibility5] {
            #expect(!RootView.usesGrid(.regular, size), "\(size)")
        }
        #expect(!RootView.usesGrid(.compact, .large) && !RootView.usesGrid(nil, .large))
        #expect(!RootView.usesGrid(.regular, .large, height: .compact) && RootView.usesGrid(.regular, .large, height: nil))
    }

    /// Saved Macs get large tiles: each at least 600 pt wide where the width
    /// allows, at most 800 pt, and never fewer than one column.
    @Test func savedMacsShareARowOnlyWhenEachTileStaysLarge() {
        let count = RootView.savedColumns(width:)
        #expect(count(0) == 1 && count(400) == 1 && count(599) == 1 && count(1162) == 1)
        #expect(count(1215) == 1 && count(1216) == 2 && count(1328) == 2 && count(1831) == 2 && count(1832) == 3)
        #expect(RootView.savedGridMaxWidth(columns: 1) == 800 && RootView.savedGridMaxWidth(columns: 2) == 1616)
    }

    /// No saved Mac and no Mac matching the search are told apart; Nearby
    /// lists Macs only while the browse sees them, and otherwise tells its state.
    @Test func anEmptySectionAndANoMatchingSearchAreToldApart() {
        #expect(RootView.myMacsSection(saved: 0, visible: 0) == .nothing)
        #expect(RootView.myMacsSection(saved: 3, visible: 0) == .noMatch)
        #expect(RootView.myMacsSection(saved: 3, visible: 1) == .macs)
        #expect(RootView.nearbySection(.populated, visible: 2) == .macs)
        #expect(RootView.nearbySection(.populated, visible: 0) == .noMatch)
        let states: [DiscoveryService.Status] = [.idle, .searching, .empty, .denied, .unavailable]
        for status in states {
            #expect(RootView.nearbySection(status, visible: 0) == .nothing, "\(status)")
        }
        let mac = NearbyMac(service: ServiceInstance(name: "Studio", type: "_rfb._tcp.", domain: "local."), host: "studio-mac.local", port: 5900)
        #expect(RootView.matches(mac, "") && RootView.matches(mac, " stud ") && RootView.matches(mac, "MAC.LOCAL"))
        #expect(!RootView.matches(mac, "lab"))
    }

    /// Nearby takes the place of My Macs only while it is chosen and some
    /// nearby Mac is not saved; otherwise the catalog shows My Macs.
    @Test func nearbyIsShownInPlaceOfMyMacsOnlyWhileChosenAndOffered() {
        #expect(RootView.shownTab(.myMacs, unmatched: 0) == .myMacs && RootView.shownTab(.myMacs, unmatched: 2) == .myMacs)
        #expect(RootView.shownTab(.nearby, unmatched: 1) == .nearby && RootView.shownTab(.nearby, unmatched: 0) == .myMacs)
    }

    /// A nearby Mac that a saved Mac names by host and port is not listed a
    /// second time (the saved Mac is marked instead), whoever's account it
    /// is; a Mac paired by nothing but its name or another port stays listed.
    /// Outside its tab Nearby is told only when access is off, the browse
    /// failed or a session is open, and, until a Mac is saved, while looking
    /// or after finding none.
    @Test func aNearbyMacThatIsSavedIsNotListedTwice() {
        func nearby(_ name: String, _ host: String, _ port: UInt16 = 5900) -> NearbyMac {
            NearbyMac(service: ServiceInstance(name: name, type: "_rfb._tcp.", domain: "local."), host: host, port: port)
        }
        let studio = nearby("Studio", "Studio-Mac.local."), lab = nearby("Lab", "lab.local"), other = nearby("Studio", "studio-mac.local", 5901)
        let anna = Self.profile("Studio", "studio-mac.local"), bob = Self.profile("Studio", "studio-mac.local", user: "bob")
        let named = Self.profile("Lab", "192.0.2.7")                                        // the same name, nothing more
        #expect(RootView.unmatched([studio, lab, other], among: []) == [studio, lab, other])
        #expect(RootView.unmatched([studio, lab, other], among: [anna, named]) == [lab, other])
        #expect(RootView.unmatched([studio], among: [anna, bob]).isEmpty)                    // two accounts on one Mac: both marked
        #expect([anna, bob].allSatisfy { studio.matches($0.endpoint) } && !lab.matches(named.endpoint))
        #expect(!RootView.tellsNearby(.populated, saved: 0) && !RootView.tellsNearby(.populated, saved: 2))
        for status in [DiscoveryService.Status.searching, .empty] {
            #expect(RootView.tellsNearby(status, saved: 0) && !RootView.tellsNearby(status, saved: 1), "\(status)")
        }
        for status in [DiscoveryService.Status.idle, .denied, .unavailable] {
            #expect(RootView.tellsNearby(status, saved: 0) && RootView.tellsNearby(status, saved: 3), "\(status)")
        }
    }

    /// Saved Macs with the same name are told apart by their account, never
    /// by an address; a Mac whose name is its own shows neither.
    @Test func macsWithTheSameNameAreToldApartByAccount() {
        let anna = Self.profile("Studio", "studio.local"), bob = Self.profile("studio", "192.0.2.9", user: "bob")
        let none = Self.profile("Studio", "s2.local", user: nil), lab = Self.profile("Lab", "lab.local")
        let all = [anna, bob, none, lab]
        #expect(RootView.account(of: anna, among: all) == "anna" && RootView.account(of: bob, among: all) == "bob")
        #expect(RootView.account(of: none, among: all) == nil && RootView.account(of: lab, among: all) == nil)
        #expect(RootView.account(of: anna, among: [anna, lab]) == nil)
        // Macs without a name are all “Mac”: told apart the same way.
        let first = Self.profile(nil, "a.local"), second = Self.profile(" ", "b.local", user: "bob"), mac = Self.profile("mac", "c.local", user: "carla")
        #expect(RootView.account(of: first, among: [first, lab]) == nil)
        #expect(RootView.account(of: first, among: [first, second, mac]) == "anna" && RootView.account(of: mac, among: [first, second, mac]) == "carla")
    }

    @Test func myMacsAreOrderedByLastConnectionThenName() {
        let now = Date()
        let never = Self.profile("Zeta", "z.local"), neverToo = Self.profile(nil, "alpha.local")
        let older = Self.profile("Studio", "s.local", last: now.addingTimeInterval(-3600))
        let recent = Self.profile("Office", "o.local", last: now)
        let sameTime = Self.profile("Attic", "a.local", last: now)
        #expect(RootView.sorted([never, older, neverToo, recent, sameTime]).map(\.id)
                == [sameTime.id, recent.id, older.id, neverToo.id, never.id])
    }

    /// A Mac without a name is shown as “Mac”, never by its address; it is still found by it.
    @Test func anUnnamedMacIsShownAsMacAndSearchCoversNameAddressAndAccount() {
        let named = Self.profile("Studio", "studio.local"), unnamed = Self.profile("  ", "192.0.2.10")
        var custom = Self.profile(nil, "lab.example")
        custom.endpoint.port = 5901
        #expect(RootView.displayName(named) == "Studio")
        #expect(RootView.displayName(unnamed) == "Mac" && RootView.displayName(custom) == "Mac")
        #expect(RootView.matches(unnamed, "192.0") && RootView.matches(custom, "lab.ex") && RootView.matches(custom, "mac"))
        #expect(RootView.accountChoice(unnamed) == "Mac (anna)")
        #expect(RootView.matches(named, "") && RootView.matches(named, "stud") && RootView.matches(named, "STUDIO.LOC"))
        #expect(RootView.matches(named, "ann") && !RootView.matches(named, "bob"))
        #expect(RootView.accountChoice(named) == "Studio (anna)")
        #expect(RootView.accountChoice(Self.profile("Studio", "s.local", user: nil)) == "Studio (no account saved)")
    }

    /// The editor uses the one address parser; the advanced Port field applies
    /// unless the address names another port.
    @Test func theEditorAcceptsEveryAddressFormAndOnePort() {
        func endpoint(_ address: String, _ port: String = "") -> ConnectionEndpoint? {
            try? MacEditor.endpoint(address: address, port: port).get()
        }
        #expect(endpoint("studio.local") == ConnectionEndpoint(host: "studio.local", port: 5900))
        #expect(endpoint("studio.local.", "5901") == ConnectionEndpoint(host: "studio.local.", port: 5901))
        #expect(endpoint("192.0.2.10:5902") == ConnectionEndpoint(host: "192.0.2.10", port: 5902))
        #expect(endpoint("192.0.2.10:5902", "5902") == ConnectionEndpoint(host: "192.0.2.10", port: 5902))
        #expect(endpoint("fe80::1%en0", "5903") == ConnectionEndpoint(host: "fe80::1%en0", port: 5903))
        #expect(endpoint("[2001:db8::1]:5904") == ConnectionEndpoint(host: "2001:db8::1", port: 5904))
        #expect(MacEditor.endpoint(address: "192.0.2.10:5902", port: "5903") == .failure(.invalidPort))
        for port in ["0", "65536", "59a", "-1", "123456"] {
            #expect(MacEditor.endpoint(address: "studio.local", port: port) == .failure(.invalidPort), "\(port)")
        }
        #expect(MacEditor.endpoint(address: "  ", port: "") == .failure(.empty))
        #expect(MacEditor.endpoint(address: "http://studio.local", port: "") == .failure(.invalidHost))
    }

    @Test func aRemovalConfirmationDisclosesWhatHappensToTheIdentity() {
        let endpoint = ConnectionEndpoint(host: "studio.local", port: 5900)
        func confirmation(forgets: [String: String] = [:], shared: [String: Set<UUID>] = [:], unreadable: Set<String> = [])
            -> ProfileStore.RemovalConfirmation {
            .init(profileID: UUID(), endpoint: endpoint, username: "anna", recordedTrust: nil,
                  forgets: forgets, shared: shared, unreadable: unreadable)
        }
        let forgets = RootView.removalMessage(confirmation(forgets: ["studio.local": "aa"]), name: "Studio")
        #expect(forgets.contains("forgotten too") && forgets.contains("studio.local"))
        let shared = RootView.removalMessage(confirmation(shared: ["studio.local": [UUID()]]), name: "Studio")
        #expect(shared.contains("kept because other saved Macs use it") && !shared.contains("forgotten"))
        let unreadable = RootView.removalMessage(confirmation(unreadable: ["studio.local"]), name: "Studio")
        #expect(unreadable.contains("could not be read, so it is kept"))
        #expect(RootView.removalMessage(confirmation(), name: "Studio") == "“Studio” is removed from My Macs.")
    }

    /// Every outcome is told apart; a removal that was not saved never claims success.
    @Test func everyRemovalOutcomeIsReportedDistinctly() {
        let results: [Result<ProfileStore.IdentityOutcome, ProfileStore.RemovalRefusal>] = [
            .success(.none), .success(.kept(sharedWith: 1)), .success(.forgotten), .success(.retained),
            .failure(.notFound), .failure(.inUse), .failure(.unavailable), .failure(.changed), .failure(.notSaved)]
        let notices = results.map { RootView.removalNotice($0, name: "Studio") }
        #expect(Set(notices).count == results.count)
        let notSaved = RootView.removalNotice(.failure(.notSaved), name: "Studio")
        #expect(notSaved.contains("could not be removed") && notSaved.contains("Nothing was forgotten"))
    }

    /// Which profile a connection belongs to.
    @Test func aConnectionBelongsToTheSavedMacANewOneOrNone() async throws {
        let d = Directory()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil)
        let endpoint = ConnectionEndpoint(host: "catalog-test-\(UUID().uuidString).invalid", port: 5900)
        let anna = try store.create(name: "Studio", endpoint: endpoint, username: "anna").get()
        let open = try store.create(endpoint: ConnectionEndpoint(host: "open-test.invalid", port: 5900), username: nil).get()
        func pending(_ destination: ConnectTarget.Destination, _ account: String, save: Bool = true) -> PendingConnection {
            PendingConnection(target: ConnectTarget(destination: destination, title: "", address: "", account: account, identity: .firstUse),
                              account: account, password: SecretBytes("unused"), save: save)
        }
        // A saved Mac with its account, or with none saved: that profile.
        #expect(RootView.binding(for: pending(.saved(anna, endpoint, account: "anna"), "anna"), endpoint: endpoint, in: store).profileID == anna)
        let openEndpoint = try #require(store.profile(open)).endpoint
        #expect(RootView.binding(for: pending(.saved(open, openEndpoint, account: nil), "bob"), endpoint: openEndpoint, in: store).profileID == open)
        // Another account typed for a saved Mac: a new connection, saved at its first desktop.
        let other = RootView.binding(for: pending(.saved(anna, endpoint, account: "anna"), "bob"), endpoint: endpoint, in: store)
        #expect(other.profileID != anna && store.profile(other.profileID) == nil)
        other.recordSuccessfulConnection()
        #expect(store.profile(other.profileID)?.username == "bob" && store.profile(anna)?.username == "anna")
        // A nearby Mac to save, with its service name; or not saved at all.
        let nearby = ConnectionEndpoint(host: "nearby-test-\(UUID().uuidString).local", port: 5901)
        let saving = RootView.binding(for: pending(.unsaved(nearby, name: "Mac mini"), "anna"), endpoint: nearby, in: store)
        #expect(store.profile(saving.profileID) == nil)
        saving.recordSuccessfulConnection()
        #expect(store.profile(saving.profileID)?.name == "Mac mini" && store.profile(saving.profileID)?.endpoint == nearby)
        let count = store.document.profiles.count
        let transient = RootView.binding(for: pending(.unsaved(nearby, name: "Mac mini"), "carol", save: false), endpoint: nearby, in: store)
        transient.save(ProfilePreferences(audio: AudioPreference(enabled: false)))
        transient.recordSuccessfulConnection()
        #expect(store.document.profiles.count == count && store.profile(transient.profileID) == nil)
        await store.flush()
    }

    /// Status is told in words (VoiceOver and on screen), never by color alone.
    /// A saved Mac never tells its address there; a nearby Mac tells the one it announces.
    @Test func statusIsToldInWords() {
        let date = Date(timeIntervalSinceNow: -120)
        let saved = MacTileContent(name: "Studio", detail: nil, lastConnection: .some(date), nearby: true,
                                   issue: .authenticationFailed)
        #expect(saved.accessibilityValue.hasPrefix("Seen on this network, not checked, Account name or password not accepted, Last connected"))
        let never = MacTileContent(name: "Lab", detail: "anna", lastConnection: .some(nil), nearby: false, issue: nil)
        #expect(never.accessibilityValue == "Never connected, anna")
        let nearby = MacTileContent(name: "Mac mini", detail: "mini.local", lastConnection: nil, nearby: false, issue: nil)
        #expect(nearby.accessibilityValue == "mini.local")
        let issues: [ConnectionIssue] = [.localNetworkDenied, .resolutionFailed, .unreachable, .timedOut, .authenticationFailed,
                                         .identityMismatch(beforeSignIn: true), .verificationFailed, .unsupportedHost,
                                         .otherConsoleUser, .mediaPathFailed, .sessionBusy(.otherWindow)]
        #expect(Set(issues.map(\.shortTitle)).count == issues.count)
    }

    @Test func fingerprintsAreGroupedForReading() {
        #expect(Fingerprint.grouped("0123456789ABCDEF01") == "0123 4567 89AB CDEF 01")
        #expect(Fingerprint.grouped("") == "")
    }

    /// Cancel (before the first desktop) and Close end the attempt first and
    /// report no failure; Review closes the same way and names the address.
    @Test func closeCancelAndReviewStopTheSessionAndReportHowItWasLeft() {
        let endpoint = ConnectionEndpoint(host: "review-test.invalid", port: 5901)
        let source = SessionSource(id: "catalog-exit", clipURL: nil,
                                   live: LiveRequest(endpoint: endpoint, username: "anna", password: SecretBytes("unused")))
        var exits: [SessionExit] = [], closes = 0
        let controller = SessionController()
        let view = SessionView(source: source, controller: controller, onClose: { closes += 1 }, onExit: { exits.append($0) })
        #expect(!controller.hasPresentedDesktop)                              // Cancel is offered
        view.close()
        view.reviewIdentity()
        #expect(exits == [.closed(nil), .reviewIdentity(endpoint, presented: nil)] && closes == 2)
        #expect(controller.issue == nil)
    }

    // MARK: admission: only as the credential sheet showed the Mac

    /// A unique, test-only identity name: never the name of a real Mac.
    private static func testHost() -> String { "catalog-test-\(UUID().uuidString).invalid" }

    private static func endpoint(_ host: String, _ port: UInt16 = ConnectionEndpoint.defaultPort) -> ConnectionEndpoint {
        ConnectionEndpoint(host: host, port: port)
    }

    /// A window of the test host's scene that a session could be presented over.
    private static func window() throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        return window
    }

    /// The secret was wiped: nothing is left to use.
    private static func wiped(_ secret: SecretBytes) -> Bool { secret.consume { _ in true } == nil }

    /// One submitted credential sheet: what admission decided, the password,
    /// and the saved Macs just before.
    private struct Attempt {
        let admission: RootView.Admission
        let password: SecretBytes
        let before: ProfileDocument
    }

    private static func submit(_ target: ConnectTarget, account: String, save: Bool = true, in window: UIWindow,
                               store: ProfileStore, slot: LiveSessionSlot, pins: ProfileStore.PinAccess = .keychain) -> Attempt {
        let before = store.document, password = SecretBytes("secret")
        let admission = RootView.admit(PendingConnection(target: target, account: account, password: password, save: save),
                                       in: window, store: store, slot: slot, pins: pins)
        return Attempt(admission: admission, password: password, before: before)
    }

    /// Refused with `notice`: the password is wiped, no session is reserved
    /// or owns the identity, and no saved Mac was added or changed.
    private static func expectRefused(_ attempt: Attempt, _ notice: String, trust: String, store: ProfileStore,
                                      slot: LiveSessionSlot, _ comment: Comment) {
        guard case .refused(let reason) = attempt.admission else { Issue.record("admitted: \(comment)"); return }
        #expect(reason == notice, comment)
        #expect(wiped(attempt.password), comment)
        #expect(!slot.isLive && !slot.isTearingDown && !slot.ownsTrust(trust), comment)
        #expect(store.document == attempt.before, comment)
    }

    /// Admitted: the session is reserved, owns the identity of the endpoint
    /// the sheet showed and connects there, and the password is still the
    /// session's to use. Returns the claim and the profile the session belongs to.
    private static func expectAdmitted(_ attempt: Attempt, to endpoint: ConnectionEndpoint, slot: LiveSessionSlot,
                                       _ comment: Comment) -> (LiveSessionSlot.Claim, ProfileBinding)? {
        guard case .admitted(let claim, let binding, let admitted) = attempt.admission else {
            Issue.record("refused: \(comment)"); return nil
        }
        #expect(admitted == endpoint && slot.holds(claim) && slot.ownsTrust(HostTrust.identifier(for: endpoint)), comment)
        #expect(slot.isInUse(binding.profileID), comment)
        #expect(attempt.password.consume { _ in true } == true, comment)
        return (claim, binding)
    }

    /// A saved Mac's credential sheet authorizes the endpoint, the saved
    /// account and the Mac identity it was shown with. If, before the
    /// password is submitted, the profile is moved to another Mac, port or
    /// network interface, its saved account is changed, it is removed, or the
    /// identity saved for the address is forgotten, replaced or cannot be
    /// read: refused, the password wiped, nothing reserved, saved or
    /// forgotten. Unchanged, renamed, or with another account typed in the
    /// sheet itself, it connects to the endpoint the sheet showed.
    @Test func aSavedMacIsConnectedOnlyAsItsCredentialSheetShowedIt() async throws {
        let d = Directory(), slot = LiveSessionSlot()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let window = try Self.window()
        defer { window.windowScene = nil }
        let macA = Self.endpoint(Self.testHost()), trustID = HostTrust.identifier(for: macA)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let id = try store.create(name: "Mac A", endpoint: macA, username: "alice").get()
        func sheet(_ profile: UUID) throws -> ConnectTarget { .saved(try #require(store.profile(profile))) }
        func submit(_ target: ConnectTarget, account: String = "alice", pins: ProfileStore.PinAccess = .keychain) -> Attempt {
            Self.submit(target, account: account, in: window, store: store, slot: slot, pins: pins)
        }
        func refused(_ attempt: Attempt, _ comment: Comment, notice: String = RootView.changedNotice) {
            Self.expectRefused(attempt, notice, trust: trustID, store: store, slot: slot, comment)
        }
        let shown = try sheet(id)
        #expect(shown.endpoint == macA && shown.identity == .saved(fingerprint: "aa") && !shown.firstUse)

        var target = try sheet(id)
        _ = try store.edit(id, endpoint: Self.endpoint(Self.testHost()), username: "alice").get()
        refused(submit(target), "moved to another Mac")
        _ = try store.edit(id, endpoint: macA, username: "alice").get()
        target = try sheet(id)
        _ = try store.edit(id, endpoint: Self.endpoint(macA.host, 5901), username: "alice").get()
        refused(submit(target), "moved to another port")
        _ = try store.edit(id, endpoint: macA, username: "alice").get()
        let zone = "test\(UUID().uuidString.prefix(8))"
        let scoped = try store.create(endpoint: Self.endpoint("fe80::1%\(zone)a"), username: "alice").get()
        target = try sheet(scoped)
        _ = try store.edit(scoped, endpoint: Self.endpoint("fe80::1%\(zone)b"), username: "alice").get()
        refused(submit(target), "moved to another network interface")
        target = try sheet(id)
        _ = try store.edit(id, endpoint: macA, username: "bob").get()
        refused(submit(target), "another account saved for it")
        _ = try store.edit(id, endpoint: macA, username: "alice").get()

        target = try sheet(id)
        try HostKeyPinStore.forget(host: trustID)
        refused(submit(target), "its saved identity was forgotten: no silent first use")
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        target = try sheet(id)
        try HostKeyPinStore.forget(host: trustID)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "bb")
        refused(submit(target), "its saved identity was replaced")
        #expect(try HostKeyPinStore.pinned(host: trustID) == "bb")
        try HostKeyPinStore.forget(host: trustID)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        struct Locked: Error {}
        refused(submit(try sheet(id), pins: .init(pinned: { _ in throw Locked() }, forget: { _ in })), "its saved identity cannot be read")

        let gone = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "alice").get()
        target = try sheet(gone)
        #expect(await store.remove(try store.removal(of: gone).get()) == .success(.none))
        refused(submit(target), "removed", notice: RootView.removedNotice)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")

        for (target, change, comment) in [(try sheet(id), "", "unchanged"), (try sheet(id), "Studio", "renamed")] as [(ConnectTarget, String, Comment)] {
            if !change.isEmpty { _ = try store.rename(id, to: change).get() }
            guard case let (claim, binding)? = Self.expectAdmitted(submit(target), to: macA, slot: slot, comment) else { continue }
            #expect(binding.profileID == id, comment)
            slot.finish(claim)
        }
        let typed = Self.expectAdmitted(submit(try sheet(id), account: "carol"), to: macA, slot: slot, "another account typed in the sheet")
        if case let (claim, binding)? = typed {
            #expect(binding.profileID != id && store.profile(binding.profileID) == nil)   // a new connection, saved at its first desktop
            #expect(store.profile(id)?.username == "alice")
            slot.finish(claim)
        }
        await store.flush()
    }

    /// A Mac not saved (nearby, or typed): its sheet authorizes the identity
    /// saved for its address then. With none saved, the first connection
    /// saves one, with no other question, also when another connection saved
    /// one meanwhile (the session checks the Mac against it). With one saved,
    /// it must still be that one: forgotten (a downgrade to first use),
    /// replaced or unreadable is refused. A nearby Mac that is one saved Mac
    /// gets that Mac's sheet and is checked as saved.
    @Test func aMacNotSavedIsConnectedOnlyWithTheIdentityItsSheetWasShownWith() async throws {
        let d = Directory(), slot = LiveSessionSlot()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let window = try Self.window()
        defer { window.windowScene = nil }
        let nearby = Self.endpoint(Self.testHost(), 5901), trustID = HostTrust.identifier(for: nearby)
        defer { try? HostKeyPinStore.forget(host: trustID) }
        func submit(_ target: ConnectTarget, save: Bool = true, pins: ProfileStore.PinAccess = .keychain) -> Attempt {
            Self.submit(target, account: "alice", save: save, in: window, store: store, slot: slot, pins: pins)
        }
        func refused(_ attempt: Attempt, _ comment: Comment) {
            Self.expectRefused(attempt, RootView.changedNotice, trust: trustID, store: store, slot: slot, comment)
        }
        func sheet() -> ConnectTarget { .unsaved(nearby, name: "Mac mini", account: nil) }

        let firstUse = sheet()
        #expect(firstUse.firstUse && firstUse.identity == .firstUse && firstUse.endpoint == nearby)
        if case let (claim, binding)? = Self.expectAdmitted(submit(firstUse), to: nearby, slot: slot, "first use") {
            #expect(store.profile(binding.profileID) == nil)                      // saved only at its first desktop
            slot.finish(claim)
        }
        let savedMeanwhile = sheet()
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        if case let (claim, _)? = Self.expectAdmitted(submit(savedMeanwhile), to: nearby, slot: slot, "saved meanwhile") { slot.finish(claim) }

        var target = sheet()
        #expect(!target.firstUse && target.identity == .saved(fingerprint: "aa"))
        try HostKeyPinStore.forget(host: trustID)
        refused(submit(target), "forgotten: no silent first use")
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        target = sheet()
        try HostKeyPinStore.forget(host: trustID)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "bb")
        refused(submit(target), "replaced")
        #expect(try HostKeyPinStore.pinned(host: trustID) == "bb")
        struct Locked: Error {}
        refused(submit(sheet(), pins: .init(pinned: { _ in throw Locked() }, forget: { _ in })), "unreadable")
        if case let (claim, binding)? = Self.expectAdmitted(submit(sheet(), save: false), to: nearby, slot: slot, "unchanged, not saved") {
            #expect(store.profile(binding.profileID) == nil && store.document.profiles.isEmpty)
            slot.finish(claim)
        }

        let studio = try store.create(name: "Studio", endpoint: nearby, username: "alice").get()
        let mac = NearbyMac(service: ServiceInstance(name: "Mac mini", type: "_rfb._tcp.", domain: "local."), host: nearby.host, port: nearby.port)
        guard case .saved(let routed) = mac.route(among: store.document.profiles) else { Issue.record("expected the saved Mac"); return }
        #expect(routed == studio)
        target = .saved(try #require(store.profile(routed)))
        _ = try store.edit(studio, endpoint: Self.endpoint(nearby.host, 5902), username: "alice").get()
        refused(submit(target), "the nearby Mac's saved profile moved")
        await store.flush()
    }

    /// While a saved Mac's removal is being written, nothing connects with
    /// its profile: not its own sheet, nor another account's sheet typed as
    /// its account, nor a nearby Mac to save that would be it. Refused before
    /// anything is reserved; once the removal could not be saved, its sheet
    /// connects again.
    @Test(.timeLimit(.minutes(1))) func noSessionIsAdmittedForAProfileWhoseRemovalIsBeingWritten() async throws {
        let d = Directory(), disk = ProfileStoreTests.Disk(), slot = LiveSessionSlot()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, write: disk.write,
                                 inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let window = try Self.window()
        defer { window.windowScene = nil }
        let address = Self.endpoint(Self.testHost()), trustID = HostTrust.identifier(for: address)
        let anna = try store.create(endpoint: address, username: "anna").get()
        let bob = try store.create(endpoint: address, username: "bob").get()
        await store.flush()
        let annasSheet = ConnectTarget.saved(try #require(store.profile(anna)))
        let bobsSheet = ConnectTarget.saved(try #require(store.profile(bob)))
        let nearbySheet = ConnectTarget.unsaved(address, name: nil, account: nil)
        let shown = try store.removal(of: anna).get()
        disk.hold()
        let removal = Task { await store.remove(shown) }
        await disk.held()
        for (target, account, comment) in [(annasSheet, "anna", "its own sheet"),
                                           (annasSheet, "carol", "its own sheet, another account typed"),
                                           (bobsSheet, "anna", "another account's sheet"),
                                           (nearbySheet, "anna", "a nearby Mac to save")] as [(ConnectTarget, String, Comment)] {
            Self.expectRefused(Self.submit(target, account: account, in: window, store: store, slot: slot),
                               RootView.changedNotice, trust: trustID, store: store, slot: slot, comment)
        }
        disk.release(.fail)
        #expect(await removal.value == .failure(.notSaved))
        let again = Self.submit(annasSheet, account: "anna", in: window, store: store, slot: slot)
        if case let (claim, binding)? = Self.expectAdmitted(again, to: address, slot: slot, "after the failed removal") {
            #expect(binding.profileID == anna)
            slot.finish(claim)
        }
        await store.flush()
    }

    /// A connection confirmed in the sheet is started only once the sheet has
    /// gone. If the catalog goes away first, its password is wiped and a late
    /// dismissal starts nothing; a newer confirmation replaces an older one;
    /// a connection taken to be started keeps its password.
    @Test func aConnectionAbandonedBeforeItsSheetHasGoneNeverStarts() throws {
        let target = ConnectTarget(destination: .unsaved(Self.endpoint(Self.testHost()), name: nil), title: "", address: "",
                                   account: "", identity: .firstUse)
        func confirmed() -> PendingConnection {
            PendingConnection(target: target, account: "anna", password: SecretBytes("secret"), save: false)
        }
        let handoff = CredentialHandoff()
        #expect(handoff.take() == nil)                                         // dismissed without Connect
        let abandoned = confirmed()
        handoff.hold(abandoned)
        handoff.abandon()                                                      // the catalog went away first
        #expect(Self.wiped(abandoned.password) && handoff.take() == nil)      // the late dismissal starts nothing
        let older = confirmed(), newer = confirmed()
        handoff.hold(older)
        handoff.hold(newer)
        #expect(Self.wiped(older.password))
        let taken = try #require(handoff.take())                               // the sheet has gone
        #expect(taken.password === newer.password && handoff.take() == nil)
        handoff.abandon()                                                      // the catalog goes away with the session
        #expect(taken.password.consume { _ in true } == true)
    }

    /// An editor opened for a saved Mac only ever edits that Mac: when the
    /// Mac was gone before the editor loaded it, is gone at Save, or is being
    /// removed, the save is refused and no Mac is created. Add Mac creates
    /// one; an edit keeps the Mac's identity (UUID).
    @Test(.timeLimit(.minutes(1))) func aStaleEditorNeverCreatesAMac() async throws {
        let d = Directory(), disk = ProfileStoreTests.Disk()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, write: disk.write)
        let address = Self.endpoint(Self.testHost()), moved = Self.endpoint(Self.testHost())
        let quiet = ProfilePreferences(audio: AudioPreference(enabled: false))
        #expect(MacEditor.commit(editing: nil, loaded: nil, endpoint: address, name: "Studio", account: "anna",
                                 preferences: quiet, in: store) == nil)
        let id = try #require(store.document.profiles.first?.id)
        #expect(store.profile(id)?.preferences == quiet)
        let loaded = try #require(store.profile(id))
        #expect(MacEditor.commit(editing: id, loaded: loaded, endpoint: moved, name: "Office", account: "anna",
                                 preferences: loaded.preferences, in: store) == nil)
        #expect(store.document.profiles.map(\.id) == [id] && store.profile(id)?.endpoint == moved && store.profile(id)?.name == "Office")
        let current = try #require(store.profile(id))
        func save(_ original: ConnectionProfile?, name: String?) -> ProfileStore.ChangeError? {
            MacEditor.commit(editing: id, loaded: original, endpoint: moved, name: name, account: "anna",
                             preferences: current.preferences, in: store)
        }
        let shown = try store.removal(of: id).get()
        disk.hold()
        let removal = Task { await store.remove(shown) }
        await disk.held()
        #expect(save(current, name: "Office") == .inUse && save(current, name: "Lab") == .inUse)   // being removed
        disk.release(.normal)
        #expect(await removal.value == .success(.none))
        #expect(save(current, name: "Office") == .notFound && save(current, name: "Lab") == .notFound)  // gone at Save
        #expect(save(nil, name: "Lab") == .notFound)                                                     // gone before it loaded
        #expect(store.document.profiles.isEmpty)
        await store.flush()
        #expect(ProfileStore(directory: d.url, legacyDefaults: nil).document.profiles.isEmpty)
    }
}
