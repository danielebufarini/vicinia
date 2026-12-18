// Vicinia tests — saved Mac profiles and per-Mac preferences: round trip,
// isolation, exact endpoint resolution, one-time V1 migration, schema 1
// documents, explicit changes, confirmed removal that is on disk before any
// saved identity is forgotten, repairs that keep an identity a profile left
// until that change is on disk, session writers bound to the endpoint and
// account they connected to, and failure handling without silent data loss.
// Each test uses its own directory and its own test-only identity names.
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
@testable import Vicinia

@MainActor
@Suite("Profile store", .serialized)
struct ProfileStoreTests {
    /// The name contains a space, like Application Support.
    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia profiles \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private func reopen(_ d: Directory, legacy: UserDefaults? = nil) -> ProfileStore {
        ProfileStore(directory: d.url, legacyDefaults: legacy)
    }

    @Test func preferencesRoundTripAndStayIsolatedBetweenMacs() async throws {
        let d = Directory()
        let store = reopen(d)
        let a = store.binding(host: "mac-a.local", username: "anna")
        let b = store.binding(host: "192.0.2.20", username: "bob")
        #expect(a.profileID != b.profileID && store.document.profiles.isEmpty)    // unused: nothing saved yet
        a.save(ProfilePreferences(audio: AudioPreference(enabled: false)))
        #expect(store.document.profiles.isEmpty)                                 // a draft is saved at its first desktop
        a.recordSuccessfulConnection()
        b.recordSuccessfulConnection()
        await store.flush()
        #expect(store.lastWriteError == nil)
        let again = reopen(d)
        #expect(again.document.profiles.count == 2 && again.loadIssue == nil)
        #expect(again.profile(a.profileID)?.preferences.audio == AudioPreference(enabled: false))
        #expect(again.profile(b.profileID)?.preferences.audio == nil)            // another Mac keeps its default
        #expect(again.profile(b.profileID)?.lastSuccessfulConnection != nil)
        #expect(again.profile(a.profileID)?.endpoint == ConnectionEndpoint(host: "mac-a.local", port: 5900))
        let resolved = again.binding(host: "mac-a.local", username: "anna")
        #expect(resolved.profileID == a.profileID && resolved.preferences.audio?.enabled == false)
        // Session snapshots are copies: a later save does not change an earlier snapshot.
        resolved.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        #expect(resolved.preferences.audio?.enabled == false && again.profile(a.profileID)?.preferences.audio?.enabled == true)
        await again.flush()
    }

    @Test func resolutionIsExactAndNeverEditsOrMergesAProfile() async throws {
        let d = Directory()
        let store = reopen(d)
        let original = store.binding(host: "mac.local", username: "anna")
        original.recordSuccessfulConnection()
        let before = try #require(store.profile(original.profileID))
        for (host, port, user) in [("MAC.local", UInt16(5900), "anna"), ("mac.local ", 5900, "anna"), ("mac.local", 5901, "anna"),
                                   ("mac.local", 5900, "Anna"), ("mac.local", 5900, "")] {
            let other = store.binding(host: host, port: port, username: user)
            #expect(other.profileID != original.profileID)                   // no merge by similar name/address
            other.recordSuccessfulConnection()
        }
        #expect(store.document.profiles.count == 6)
        #expect(store.profile(original.profileID)?.endpoint == before.endpoint)
        #expect(store.profile(original.profileID)?.username == before.username)
        // The first desktop associates the endpoint's own identity, nothing else.
        #expect(store.profile(original.profileID)?.hostTrustIdentifier == HostTrust.identifier(for: before.endpoint))
        #expect(store.profile(original.profileID)?.credentialReference == nil)
        #expect(store.binding(host: "mac.local", username: "anna").profileID == original.profileID)
        await store.flush()
    }

    @Test func legacyDefaultsAreMigratedOnceWithoutCredentialsOrTrust() async throws {
        let d = Directory(), legacy = TestDefaults()
        defer { legacy.remove() }
        let host = "migration-\(UUID().uuidString).invalid"
        legacy.defaults.set(host, forKey: "host")
        legacy.defaults.set("alice", forKey: "user")
        try HostKeyPinStore.pin(host: host, fingerprint: "ab12")          // an existing host-key pin
        defer { try? HostKeyPinStore.forget(host: host) }
        let store = reopen(d, legacy: legacy.defaults)
        await store.flush()
        #expect(try HostKeyPinStore.pinned(host: host) == "ab12")          // trust is untouched
        let migrated = try #require(store.document.profiles.first)
        #expect(store.document.profiles.count == 1 && store.document.migratedLegacyDefaults)
        #expect(migrated.endpoint == ConnectionEndpoint(host: host, port: 5900) && migrated.username == "alice")
        #expect(migrated.credentialReference == nil && migrated.hostTrustIdentifier == nil && migrated.preferences == ProfilePreferences())
        #expect(legacy.defaults.string(forKey: "host") == host)             // the V1 form keeps its prefill
        #expect(store.binding(host: host, username: "alice").profileID == migrated.id)
        // Once only: a later launch with other defaults does not add a profile.
        legacy.defaults.set("other.invalid", forKey: "host")
        let later = reopen(d, legacy: legacy.defaults)
        #expect(later.document.profiles.map(\.id) == [migrated.id])
        // No V1 host: nothing invented.
        let empty = Directory(), none = TestDefaults()
        defer { none.remove() }
        let fresh = reopen(empty, legacy: none.defaults)
        #expect(fresh.document.profiles.isEmpty && fresh.document.migratedLegacyDefaults)
        await fresh.flush()
    }

    @Test func anUnreadableFileIsSetAsideNotOverwritten() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: d.url.appending(path: "profiles.json"))
        let store = reopen(d)
        guard case .unreadable(let aside?) = store.loadIssue else { Issue.record("expected a set-aside file, got \(String(describing: store.loadIssue))"); return }
        #expect(try Data(contentsOf: d.url.appending(path: aside)) == garbage)  // kept byte for byte
        store.binding(host: "mac.local", username: "anna").recordSuccessfulConnection()
        await store.flush()
        #expect(reopen(d).document.profiles.count == 1)                    // a fresh document works again
    }

    @Test func aNewerSchemaIsReadOnly() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let newer = Data(#"{"schemaVersion": 99, "profiles": [], "somethingNew": true}"#.utf8)
        let file = d.url.appending(path: "profiles.json")
        try newer.write(to: file)
        let store = reopen(d, legacy: nil)
        #expect(store.loadIssue == .newerSchema(99))
        store.binding(host: "mac.local", username: "anna").recordSuccessfulConnection()
        #expect(store.document.profiles.count == 1)                         // usable in memory
        await store.flush()
        #expect(try Data(contentsOf: file) == newer)                       // never written back
    }

    @Test(arguments: [0, -1]) func nonpositiveSchemaIsUnreadable(_ version: Int) {
        let data = Data("{\"schemaVersion\":\(version),\"profiles\":[],\"migratedLegacyDefaults\":true}".utf8)
        if case .failure(.unreadable) = ProfileStore.decode(data) {} else {
            Issue.record("Schema version \(version) must be treated as unreadable")
        }
    }

    @Test func twoCorruptDocumentsInTheSameSecondAreBothKept() async throws {
        let d = Directory()
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let file = d.url.appending(path: "profiles.json")
        let first = Data("first corrupt document".utf8), second = Data("second corrupt document".utf8)
        try first.write(to: file)
        let one = ProfileStore(directory: d.url, legacyDefaults: nil, now: now)
        await one.flush()
        try second.write(to: file)
        let two = ProfileStore(directory: d.url, legacyDefaults: nil, now: now)
        await two.flush()
        guard case .unreadable(let a?) = one.loadIssue, case .unreadable(let b?) = two.loadIssue else {
            Issue.record("Both original files must be preserved")
            return
        }
        #expect(a != b)
        #expect(try Data(contentsOf: d.url.appending(path: a)) == first)
        #expect(try Data(contentsOf: d.url.appending(path: b)) == second)
    }

    @Test func writeFailureNoticeContainsNoUnderlyingPathOrErrorText() async throws {
        let d = Directory()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, write: { _, url in
            throw NSError(domain: "TestDisk", code: 71, userInfo: [NSFilePathErrorKey: url.path])
        })
        store.binding(host: "mac.local", username: "user").recordSuccessfulConnection()
        await store.flush()
        let notice = try #require(store.lastWriteError)
        #expect(notice == String(localized: "Mac preferences could not be saved."))
        #expect(!notice.contains("TestDisk") && !notice.contains(d.url.path))
    }

    @Test func aFailedAtomicWriteLeavesThePreviousFileAndIsReported() async throws {
        let d = Directory()
        let first = reopen(d)
        let a = first.binding(host: "mac.local", username: "anna")
        a.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        a.recordSuccessfulConnection()
        await first.flush()
        let file = d.url.appending(path: "profiles.json")
        let before = try Data(contentsOf: file)
        struct DiskFull: Error {}
        let failing = ProfileStore(directory: d.url, legacyDefaults: nil, write: { _, _ in throw DiskFull() })
        failing.binding(host: "mac.local", username: "anna").save(ProfilePreferences(audio: AudioPreference(enabled: false)))
        await failing.flush()
        #expect(failing.lastWriteError != nil)
        #expect(try Data(contentsOf: file) == before)
        #expect(reopen(d).profile(a.profileID)?.preferences.audio?.enabled == true)
    }

    /// The first session after migration: an adopted V1 profile has no audio
    /// choice yet, so its binding carries none and the default applies: off.
    @Test func aMigratedProfileCarriesNoAudioChoice() async throws {
        let d = Directory(), legacy = TestDefaults()
        defer { legacy.remove() }
        legacy.defaults.set("192.0.2.47", forKey: "host")
        legacy.defaults.set("alice", forKey: "user")
        let first = reopen(d, legacy: legacy.defaults)
        await first.flush()
        let later = reopen(d, legacy: legacy.defaults)                    // the next launch reads the file
        let binding = later.binding(host: "192.0.2.47", username: "alice")
        #expect(binding.profileID == first.document.profiles.first?.id && binding.preferences.audio == nil)
        #expect((binding.preferences.audio?.enabled ?? AudioPipeline.defaultEnabled) == false)
    }

    @Test func aStoreThatCouldNotBeReadIsReportedOnTheConnectionScreen() {
        #expect(RootView.storeNotice(nil) == nil)
        #expect(RootView.storeNotice(.unreadable(setAsideName: "profiles-unreadable-x.json"))?.contains("profiles-unreadable-x.json") == true)
        #expect(RootView.storeNotice(.unreadable(setAsideName: nil)) != nil && RootView.storeNotice(.newerSchema(2)) != nil)
    }

    // MARK: explicit changes, drafts and removal

    private static func endpoint(_ host: String, _ port: UInt16 = ConnectionEndpoint.defaultPort) -> ConnectionEndpoint {
        ConnectionEndpoint(host: host, port: port)
    }

    /// The failure of a change, nil when it succeeded.
    private static func failure(_ result: Result<Void, ProfileStore.ChangeError>) -> ProfileStore.ChangeError? {
        if case .failure(let error) = result { error } else { nil }
    }

    /// Why a repair was refused, nil when the identity was forgotten.
    private static func refusal(_ result: Result<Void, ProfileStore.RepairRefusal>) -> ProfileStore.RepairRefusal? {
        if case .failure(let refusal) = result { refusal } else { nil }
    }

    /// A unique, test-only identity name: never the name of a real Mac.
    private static func testHost() -> String { "profile-test-\(UUID().uuidString).invalid" }

    @Test func aDraftIsSavedAtItsFirstPresentedDesktopWithItsPreferences() async throws {
        let d = Directory()
        let store = reopen(d)
        let draft = store.binding(host: "mac.local", port: 5901, username: "anna")
        draft.save(ProfilePreferences(clipboard: ClipboardPreference(automaticSync: true)))
        #expect(store.document.profiles.isEmpty && store.profile(draft.profileID) == nil)
        draft.recordSuccessfulConnection()
        let saved = try #require(store.profile(draft.profileID))
        #expect(saved.endpoint == Self.endpoint("mac.local", 5901) && saved.username == "anna")
        #expect(saved.preferences.clipboard?.automaticSync == true && saved.lastSuccessfulConnection != nil)
        #expect(saved.hostTrustIdentifier == "[mac.local]:5901")
        draft.recordSuccessfulConnection()                                  // a later desktop adds nothing
        #expect(store.document.profiles.count == 1)
        await store.flush()
        let reopened = try #require(reopen(d).profile(draft.profileID))   // dates are stored to the second
        #expect(reopened.endpoint == saved.endpoint && reopened.username == saved.username)
        #expect(reopened.preferences == saved.preferences && reopened.hostTrustIdentifier == saved.hostTrustIdentifier)
    }

    @Test func explicitChangesApplyOnlyToExistingProfiles() async throws {
        let d = Directory()
        let store = reopen(d)
        let id = try store.create(name: "Studio", endpoint: Self.endpoint("mac.local"), username: "anna").get()
        #expect(store.profile(id)?.name == "Studio" && store.document.profiles.count == 1)
        #expect(store.create(endpoint: Self.endpoint("mac.local"), username: "anna") == .failure(.duplicate(id)))
        let other = try store.create(endpoint: Self.endpoint("mac.local"), username: "bob").get()  // another account
        #expect(Self.failure(store.rename(id, to: "Office")) == nil && store.profile(id)?.name == "Office")
        #expect(Self.failure(store.edit(other, endpoint: Self.endpoint("mac.local"), username: "anna")) == .duplicate(id))
        // Trust never moves with an edited endpoint.
        store.binding(for: id)?.recordSuccessfulConnection()
        #expect(store.profile(id)?.hostTrustIdentifier == "mac.local")
        #expect(Self.failure(store.edit(id, endpoint: Self.endpoint("mac.local", 5901), username: "anna")) == nil)
        #expect(store.profile(id)?.hostTrustIdentifier == nil && store.profile(id)?.endpoint.port == 5901)
        let missing = UUID()
        #expect(Self.failure(store.rename(missing, to: "x")) == .notFound)
        #expect(Self.failure(store.edit(missing, endpoint: Self.endpoint("a"), username: nil)) == .notFound)
        #expect(store.removal(of: missing) == .failure(.notFound))
        #expect(store.binding(for: missing) == nil && store.document.profiles.count == 2)
        await store.flush()
    }

    // MARK: removal: confirmed as shown, on disk first, then the identity

    /// Disk writes for one store: normal, refused, or written and then
    /// reported as failed (an unknown outcome). A write can also be held: it
    /// starts, then waits until the test releases it with the outcome it
    /// should have, so the test runs on the main actor meanwhile.
    final class Disk: Sendable {
        enum Mode: Sendable { case normal, fail, writeThenFail }
        private struct State {
            var mode = Mode.normal
            /// The mode of the writes after the held one.
            var after: Mode?
            var holding = false
            var waiting = false
            var arrived: CheckedContinuation<Void, Never>?
            /// What reached the file, in order (an unknown outcome included).
            var written: [Data] = []
        }
        private let state = Mutex(State())
        private let gate = DispatchSemaphore(value: 0)

        func set(_ mode: Mode) {
            state.withLock { $0.mode = mode; $0.after = nil }
        }

        /// The next write that starts waits until `release`.
        func hold() { state.withLock { $0.holding = true } }

        /// Returns once the held write has started and waits.
        func held() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let ready = state.withLock { s -> Bool in
                    if s.waiting { return true }
                    s.arrived = c
                    return false
                }
                if ready { c.resume() }
            }
        }

        /// The held write goes on as `mode`, the writes after it as `next`.
        func release(_ mode: Mode, then next: Mode = .normal) {
            state.withLock { $0.mode = mode; $0.after = next; $0.waiting = false }
            gate.signal()
        }

        /// The documents that reached the file, in order.
        var written: [ProfileDocument] { state.withLock { $0.written }.compactMap { try? ProfileStore.decode($0).get() } }

        var write: @Sendable (Data, URL) throws -> Void {
            { [self] data, url in
                let (waits, arrived) = state.withLock { s -> (Bool, CheckedContinuation<Void, Never>?) in
                    guard s.holding else { return (false, nil) }
                    s.holding = false
                    s.waiting = true
                    defer { s.arrived = nil }
                    return (true, s.arrived)
                }
                if waits {
                    arrived?.resume()
                    gate.wait()
                }
                let mode = state.withLock { s in
                    defer { if let next = s.after { s.mode = next; s.after = nil } }
                    return s.mode
                }
                struct Refused: Error {}
                if mode == .fail { throw Refused() }
                try data.write(to: url, options: .atomic)
                state.withLock { $0.written.append(data) }
                if mode == .writeThenFail { throw Refused() }
            }
        }
    }

    /// A store whose writes `disk` controls and whose sessions `slot` owns.
    private static func store(_ d: Directory, _ disk: Disk, slot: LiveSessionSlot = LiveSessionSlot(),
                       pins: ProfileStore.PinAccess = .keychain) -> ProfileStore {
        ProfileStore(directory: d.url, legacyDefaults: nil, write: disk.write,
                     inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) }, pins: pins)
    }

    /// An ordinary profile: removed on disk and still gone after a restart; a
    /// rename after the confirmation does not make it stale. Once only.
    @Test func anOrdinaryProfileIsRemovedDurably() async throws {
        let d = Directory()
        let store = reopen(d)
        let id = try store.create(name: "Studio", endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let keep = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let shown = try store.removal(of: id).get()
        #expect(shown.forgets.isEmpty && shown.shared.isEmpty && shown.unreadable.isEmpty && !shown.forgetsIdentity)
        #expect(Self.failure(store.rename(id, to: "Office")) == nil)
        #expect(await store.remove(shown) == .success(.none))
        #expect(store.profile(id) == nil && store.profile(keep) != nil && store.lastWriteError == nil)
        await store.flush()
        let again = reopen(d)
        #expect(again.profile(id) == nil && again.profile(keep) != nil)
        #expect(await store.remove(shown) == .failure(.notFound))
        #expect(store.removal(of: UUID()) == .failure(.notFound))
    }

    /// Another account on the same endpoint shares its identity; another port
    /// or host is another identity. Neither is touched; the last profile that
    /// uses the identity forgets exactly that one, as disclosed.
    @Test func removalKeepsSharedAndUnrelatedIdentities() async throws {
        let d = Directory()
        let store = reopen(d)
        let host = Self.testHost()
        let shared = HostTrust.identifier(for: Self.endpoint(host))
        let otherPort = HostTrust.identifier(for: Self.endpoint(host, 5901))
        let unrelated = HostTrust.identifier(for: Self.endpoint(Self.testHost()))
        for id in [shared, otherPort, unrelated] { try HostKeyPinStore.pin(host: id, fingerprint: "aa") }
        defer { for id in [shared, otherPort, unrelated] { try? HostKeyPinStore.forget(host: id) } }
        let anna = try store.create(endpoint: Self.endpoint(host), username: "anna").get()
        let bob = try store.create(endpoint: Self.endpoint(host), username: "bob").get()
        let custom = try store.create(endpoint: Self.endpoint(host, 5901), username: "anna").get()
        let first = try store.removal(of: anna).get()
        #expect(first.shared == [shared: [bob]] && first.forgets.isEmpty && !first.forgetsIdentity)
        #expect(await store.remove(first) == .success(.kept(sharedWith: 1)))
        #expect(try HostKeyPinStore.pinned(host: shared) == "aa")
        let last = try store.removal(of: bob).get()
        #expect(last.forgets == [shared: "aa"] && last.shared.isEmpty && last.forgetsIdentity)
        #expect(await store.remove(last) == .success(.forgotten))
        #expect(try HostKeyPinStore.pinned(host: shared) == nil)
        #expect(try HostKeyPinStore.pinned(host: otherPort) == "aa")
        #expect(try HostKeyPinStore.pinned(host: unrelated) == "aa")
        await store.flush()
        #expect(reopen(d).document.profiles.map(\.id) == [custom])
    }

    /// The identity recorded for a profile counts as well as the one its
    /// address names, even when they disagree: both are disclosed and forgotten.
    @Test func aRecordedIdentityThatDisagreesWithTheAddressIsDisclosedAndForgotten() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let host = Self.testHost()
        let derived = HostTrust.identifier(for: Self.endpoint(host))
        let recorded = HostTrust.identifier(for: Self.endpoint(Self.testHost()))
        let id = UUID()
        try Data("""
        {"schemaVersion":2,"migratedLegacyDefaults":true,"profiles":[{"id":"\(id.uuidString)",
        "endpoint":{"host":"\(host)","port":5900},"username":"anna","hostTrustIdentifier":"\(recorded)",
        "preferences":{},"created":"2026-10-01T10:00:00Z"}]}
        """.utf8).write(to: d.url.appending(path: "profiles.json"))
        for t in [derived, recorded] { try HostKeyPinStore.pin(host: t, fingerprint: "aa") }
        defer { for t in [derived, recorded] { try? HostKeyPinStore.forget(host: t) } }
        let store = reopen(d)
        let shown = try store.removal(of: id).get()
        #expect(shown.recordedTrust == recorded && shown.forgets == [derived: "aa", recorded: "aa"])
        #expect(await store.remove(shown) == .success(.forgotten))
        #expect(try HostKeyPinStore.pinned(host: derived) == nil)
        #expect(try HostKeyPinStore.pinned(host: recorded) == nil)
        await store.flush()
    }

    /// Refused by the store itself, from the claim until the session's
    /// teardown completed, also for a confirmation shown before the session.
    @Test func theProfileOfALiveSessionCannotBeRemoved() async throws {
        let slot = LiveSessionSlot()
        let d = Directory()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil,
                                 inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let endpoint = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let id = try store.create(endpoint: endpoint, username: "anna").get()
        let before = try store.removal(of: id).get()
        let claim = try #require(slot.claim(trust: trustID))
        slot.attach(id, to: claim)
        #expect(store.removal(of: id) == .failure(.inUse))
        #expect(await store.remove(before) == .failure(.inUse))
        slot.beginTeardown(claim)
        #expect(await store.remove(before) == .failure(.inUse))
        #expect(store.profile(id) != nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        slot.finish(claim)
        #expect(await store.remove(before) == .success(.forgotten))
        await store.flush()
        #expect(reopen(d).profile(id) == nil)
    }

    /// Its identity is shared with another saved Mac, so only the profile's
    /// own session refuses the removal; the other profile is removable meanwhile.
    @Test func aProfileSharingItsIdentityIsNotRemovedWhileItsSessionLasts() async throws {
        let slot = LiveSessionSlot()
        let d = Directory()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil,
                                 inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let endpoint = Self.endpoint(Self.testHost())
        let anna = try store.create(endpoint: endpoint, username: "anna").get()
        let bob = try store.create(endpoint: endpoint, username: "bob").get()
        let before = try store.removal(of: anna).get()
        let claim = try #require(slot.claim(trust: HostTrust.identifier(for: endpoint)))
        slot.attach(anna, to: claim)
        #expect(store.removal(of: anna) == .failure(.inUse))
        #expect(await store.remove(before) == .failure(.inUse))
        let bobRemoval = try store.removal(of: bob).get()
        #expect(await store.remove(bobRemoval) == .success(.kept(sharedWith: 1)))
        #expect(store.profile(anna) != nil)
        slot.finish(claim)
        await store.flush()
        #expect(reopen(d).document.profiles.map(\.id) == [anna])
    }

    /// The identity it would forget is used by another attempt (an unsaved
    /// connection, or another profile's): refused, nothing changes. A shared
    /// identity is kept anyway, so then the attempt does not matter.
    @Test func anIdentityInUseByAnotherAttemptIsNeverForgotten() async throws {
        let slot = LiveSessionSlot()
        let store = ProfileStore(directory: Directory().url, legacyDefaults: nil,
                                 inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let endpoint = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let anna = try store.create(endpoint: endpoint, username: "anna").get()
        let shown = try store.removal(of: anna).get()
        let pending = try #require(slot.claim(trust: trustID))
        #expect(store.removal(of: anna) == .failure(.inUse))
        #expect(await store.remove(shown) == .failure(.inUse))
        #expect(store.profile(anna) != nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        let bob = try store.create(endpoint: endpoint, username: "bob").get()
        let sharedRemoval = try store.removal(of: anna).get()
        #expect(sharedRemoval.shared == [trustID: [bob]])
        #expect(await store.remove(sharedRemoval) == .success(.kept(sharedWith: 1)))
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        slot.finish(pending)
        await store.flush()
    }

    /// A confirmation for a profile whose account, address or recorded
    /// identity changed afterwards removes nothing.
    @Test func aConfirmationForAnEditedProfileIsStale() async throws {
        let d = Directory()
        let store = reopen(d)
        let host = Self.testHost()
        let trustID = HostTrust.identifier(for: Self.endpoint(host))
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let id = try store.create(endpoint: Self.endpoint(host), username: "anna").get()
        let shown = try store.removal(of: id).get()
        #expect(Self.failure(store.edit(id, endpoint: Self.endpoint(host), username: "bob")) == nil)
        #expect(await store.remove(shown) == .failure(.changed))
        let afterAccount = try store.removal(of: id).get()
        let moved = Self.endpoint(Self.testHost())
        #expect(Self.failure(store.edit(id, endpoint: moved, username: "bob")) == nil)
        #expect(await store.remove(afterAccount) == .failure(.changed))
        #expect(store.profile(id)?.endpoint == moved)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")          // the old address's identity is untouched
        let afterAddress = try store.removal(of: id).get()
        store.binding(for: id)?.recordSuccessfulConnection()                  // its session completed meanwhile
        #expect(await store.remove(afterAddress) == .failure(.changed))
        let current = try store.removal(of: id).get()
        #expect(await store.remove(current) == .success(.none))
        await store.flush()
        #expect(reopen(d).profile(id) == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
    }

    /// The saved identity was acquired, or replaced, after the confirmation
    /// was shown: nothing is removed, and the identity stays.
    @Test func aConfirmationForAnotherIdentityStateIsStale() async throws {
        let store = reopen(Directory())
        let host = Self.testHost()
        let trustID = HostTrust.identifier(for: Self.endpoint(host))
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let id = try store.create(endpoint: Self.endpoint(host), username: "anna").get()
        let nothingSaved = try store.removal(of: id).get()
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        #expect(await store.remove(nothingSaved) == .failure(.changed))       // forgetting it was never disclosed
        let shown = try store.removal(of: id).get()
        try HostKeyPinStore.forget(host: trustID)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "bb")
        #expect(await store.remove(shown) == .failure(.changed))
        #expect(store.profile(id) != nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "bb")
        let current = try store.removal(of: id).get()
        #expect(current.forgets == [trustID: "bb"])
        #expect(await store.remove(current) == .success(.forgotten))
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        await store.flush()
    }

    /// Another profile started, or stopped, using the identity after the
    /// confirmation was shown: what it would forget changed, so nothing is removed.
    @Test func aConfirmationWhoseSharingChangedIsStale() async throws {
        let store = reopen(Directory())
        let endpoint = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let anna = try store.create(endpoint: endpoint, username: "anna").get()
        let last = try store.removal(of: anna).get()
        let bob = try store.create(endpoint: endpoint, username: "bob").get()
        #expect(await store.remove(last) == .failure(.changed))
        let shared = try store.removal(of: anna).get()
        #expect(shared.shared == [trustID: [bob]])
        let bobRemoval = try store.removal(of: bob).get()
        #expect(await store.remove(bobRemoval) == .success(.kept(sharedWith: 1)))
        #expect(await store.remove(shared) == .failure(.changed))             // it would now forget the identity
        #expect(store.profile(anna) != nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        await store.flush()
    }

    /// While the removal is being written, a session takes the identity, or a
    /// connection that uses it is saved: the removal stays on disk, the
    /// identity is kept, and the outcome says so.
    @Test func aChangeWhileTheRemovalIsWrittenKeepsTheIdentity() async throws {
        let slot = LiveSessionSlot()
        let disk = Disk()
        let d = Directory()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, write: disk.write,
                                 inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        let a = Self.endpoint(Self.testHost()), b = Self.endpoint(Self.testHost())
        let ta = HostTrust.identifier(for: a), tb = HostTrust.identifier(for: b)
        for t in [ta, tb] { try HostKeyPinStore.pin(host: t, fingerprint: "aa") }
        defer { for t in [ta, tb] { try? HostKeyPinStore.forget(host: t) } }
        let annaA = try store.create(endpoint: a, username: "anna").get()
        let annaB = try store.create(endpoint: b, username: "anna").get()
        await store.flush()
        let shownA = try store.removal(of: annaA).get()
        disk.hold()
        let removalA = Task { await store.remove(shownA) }
        await disk.held()
        let claim = slot.claim(trust: ta)                                     // a session takes the identity
        disk.release(.normal)
        #expect(await removalA.value == .success(.retained))
        #expect(claim != nil)
        #expect(try HostKeyPinStore.pinned(host: ta) == "aa")
        if let claim { slot.finish(claim) }
        let shownB = try store.removal(of: annaB).get()
        disk.hold()
        let removalB = Task { await store.remove(shownB) }
        await disk.held()
        store.binding(host: b.host, username: "bob").recordSuccessfulConnection()   // a connection that uses it is saved
        disk.release(.normal)
        #expect(await removalB.value == .success(.retained))
        #expect(try HostKeyPinStore.pinned(host: tb) == "aa")
        await store.flush()
        let again = reopen(d)
        #expect(again.profile(annaA) == nil && again.profile(annaB) == nil)
        #expect(again.document.profiles.map(\.username) == ["bob"])
    }

    /// The removal could not be written, or whether it was is unknown: it is
    /// not reported as done, the profile is back, its identity is untouched,
    /// and after a restart both are still there. Confirmed afresh once the
    /// disk works, it succeeds.
    @Test(arguments: [Disk.Mode.fail, .writeThenFail])
    func aRemovalThatCouldNotBeSavedKeepsTheProfileAndItsIdentity(_ mode: Disk.Mode) async throws {
        let d = Directory(), disk = Disk()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, write: disk.write)
        let host = Self.testHost()
        let trustID = HostTrust.identifier(for: Self.endpoint(host))
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let id = try store.create(name: "Studio", endpoint: Self.endpoint(host), username: "anna").get()
        let other = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        await store.flush()
        let before = store.document.profiles
        let shown = try store.removal(of: id).get()
        disk.set(mode)
        #expect(await store.remove(shown) == .failure(.notSaved))
        #expect(store.document.profiles == before && store.lastWriteError != nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        await store.flush()
        let again = reopen(d)
        #expect(again.profile(id)?.name == "Studio" && again.profile(other) != nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        disk.set(.normal)
        let fresh = try store.removal(of: id).get()
        #expect(await store.remove(fresh) == .success(.forgotten))
        await store.flush()
        #expect(reopen(d).profile(id) == nil && store.lastWriteError == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
    }

    /// A profile's preview is given up when the profile names another Mac or
    /// account, when its saved identity is repaired, and when its removal is
    /// on disk: never for a rename, an unchanged edit or a removal that
    /// could not be saved. A session's binding is current only until then.
    @Test func aPreviewIsGivenUpWithTheMacItShowed() async throws {
        @MainActor final class Revoked { var ids: [UUID] = [] }
        let d = Directory(), disk = Disk(), revoked = Revoked()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, write: disk.write, revokePreview: { revoked.ids.append($0) })
        let host = Self.testHost(), endpoint = Self.endpoint(host)
        let trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let a = try store.create(name: "Studio", endpoint: endpoint, username: "anna").get()
        let b = try store.create(name: "Studio", endpoint: endpoint, username: "bob").get()
        let c = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let session = try #require(store.binding(for: a))
        #expect(session.isCurrent())
        try store.rename(a, to: "Office").get()
        try store.edit(a, endpoint: endpoint, username: "anna").get()
        #expect(revoked.ids.isEmpty && session.isCurrent())

        let repair = try store.identityRepair(for: endpoint).get()
        #expect(Self.refusal(store.forget(repair)) == nil)
        #expect(Set(revoked.ids) == [a, b] && revoked.ids.count == 2)                     // every profile of that Mac, no other
        revoked.ids = []

        try store.edit(a, endpoint: endpoint, username: "carla").get()
        #expect(revoked.ids == [a] && !session.isCurrent())
        try store.edit(b, endpoint: Self.endpoint(Self.testHost()), username: "bob").get()
        #expect(revoked.ids == [a, b])
        revoked.ids = []

        await store.flush()
        let removing = try #require(store.binding(for: c))
        let shown = try store.removal(of: c).get()
        disk.set(.fail)
        #expect(await store.remove(shown) == .failure(.notSaved))
        #expect(revoked.ids.isEmpty && removing.isCurrent())
        disk.set(.normal)
        _ = try await store.remove(try store.removal(of: c).get()).get()
        #expect(revoked.ids == [c] && !removing.isCurrent())
        await store.flush()
    }

    /// The removal is on disk but the identity cannot be deleted: reported,
    /// and the identity is kept.
    @Test func aFailedIdentityDeleteIsReportedAndKeepsTheIdentity() async throws {
        struct Locked: Error {}
        let d = Directory()
        let deletes = Recorder<String>()
        let pins = ProfileStore.PinAccess(pinned: { _ in "aa" }, forget: { deletes.add($0); throw Locked() })
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, pins: pins)
        let id = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let shown = try store.removal(of: id).get()
        #expect(shown.forgetsIdentity)
        #expect(await store.remove(shown) == .success(.retained))
        #expect(deletes.all.count == 1 && store.profile(id) == nil)
        await store.flush()
        #expect(reopen(d).profile(id) == nil)
    }

    /// A Keychain that cannot be read: the profile can be removed, its
    /// identity is kept, and nothing is deleted.
    @Test func anUnreadableIdentityIsKept() async throws {
        struct Locked: Error {}
        let deletes = Recorder<String>()
        let store = ProfileStore(directory: Directory().url, legacyDefaults: nil,
                                 pins: .init(pinned: { _ in throw Locked() }, forget: { deletes.add($0) }))
        let endpoint = Self.endpoint(Self.testHost())
        let id = try store.create(endpoint: endpoint, username: "anna").get()
        let shown = try store.removal(of: id).get()
        #expect(shown.unreadable == [HostTrust.identifier(for: endpoint)] && !shown.forgetsIdentity)
        #expect(await store.remove(shown) == .success(.retained))
        #expect(deletes.all.isEmpty && store.profile(id) == nil)
        await store.flush()
    }

    /// Saved Macs that are read-only or could not be read reliably: no
    /// removal, and no explicit change is kept only in memory.
    @Test func removalAndExplicitChangesNeedAReliableWritableStore() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let file = d.url.appending(path: "profiles.json")
        let newer = Data(#"{"schemaVersion": 99, "profiles": []}"#.utf8)
        try newer.write(to: file)
        let readOnly = reopen(d)
        #expect(readOnly.isReadOnly && readOnly.removal(of: UUID()) == .failure(.unavailable))
        #expect(Self.failure(readOnly.create(endpoint: Self.endpoint("mac.local"), username: "anna").map { _ in }) == .readOnly)
        #expect(Self.failure(readOnly.rename(UUID(), to: "x")) == .readOnly)
        #expect(Self.failure(readOnly.edit(UUID(), endpoint: Self.endpoint("mac.local"), username: nil)) == .readOnly)
        #expect(Self.failure(readOnly.setPreferences(UUID(), ProfilePreferences())) == .readOnly)
        #expect(Self.failure(readOnly.setDefaults(ProfilePreferences())) == .readOnly)
        await readOnly.flush()
        #expect(try Data(contentsOf: file) == newer)
        let garbled = Directory()
        try FileManager.default.createDirectory(at: garbled.url, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: garbled.url.appending(path: "profiles.json"))
        let setAside = reopen(garbled)
        let id = try setAside.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()  // a fresh list works
        #expect(!setAside.isReadOnly && setAside.removal(of: id) == .failure(.unavailable))
        await setAside.flush()
    }

    /// Session writers that outlive their profile never bring it back, on disk either.
    @Test func aRemovedProfileIsNeverRecreated() async throws {
        let d = Directory()
        let store = reopen(d, legacy: nil)
        let id = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let binding = try #require(store.binding(for: id))
        let draft = store.binding(host: Self.testHost(), username: "bob")
        draft.recordSuccessfulConnection()
        let first = try store.removal(of: id).get()
        #expect(await store.remove(first) == .success(.none))
        let second = try store.removal(of: draft.profileID).get()
        #expect(await store.remove(second) == .success(.none))
        for writer in [binding, draft] {
            writer.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
            writer.recordSuccessfulConnection()
        }
        #expect(store.document.profiles.isEmpty)
        await store.flush()
        #expect(reopen(d).document.profiles.isEmpty)
    }

    // MARK: removal while its write is under way

    /// While a removal is being written, the profile is still in every check
    /// and no repair can forget an identity it uses, by its address or as
    /// recorded: not one shown now, nor one confirmed before. If the write
    /// fails or its outcome is unknown, the profile and both identities are
    /// still there after a restart; if it succeeds, both are forgotten as
    /// confirmed and the earlier repair confirmation is stale.
    @Test(.timeLimit(.minutes(1)), arguments: [Disk.Mode.fail, .writeThenFail, .normal])
    func noRepairForgetsAnIdentityWhileARemovalThatUsesItIsWritten(_ outcome: Disk.Mode) async throws {
        let d = Directory(), disk = Disk()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let address = Self.endpoint(Self.testHost()), recordedAt = Self.endpoint(Self.testHost())
        let derived = HostTrust.identifier(for: address), recorded = HostTrust.identifier(for: recordedAt)
        let id = UUID()
        try Data("""
        {"schemaVersion":2,"migratedLegacyDefaults":true,"profiles":[{"id":"\(id.uuidString)",
        "endpoint":{"host":"\(address.host)","port":5900},"username":"anna","hostTrustIdentifier":"\(recorded)",
        "preferences":{},"created":"2026-10-01T10:00:00Z"}]}
        """.utf8).write(to: d.url.appending(path: "profiles.json"))
        try HostKeyPinStore.pin(host: derived, fingerprint: "aa")
        try HostKeyPinStore.pin(host: recorded, fingerprint: "bb")
        defer { for t in [derived, recorded] { try? HostKeyPinStore.forget(host: t) } }
        let store = Self.store(d, disk)
        let byAddress = try store.identityRepair(for: address).get(), asRecorded = try store.identityRepair(for: recordedAt).get()
        #expect(byAddress.profiles == [id] && asRecorded.profiles == [id])
        let shown = try store.removal(of: id).get()
        #expect(shown.forgets == [derived: "aa", recorded: "bb"])
        disk.hold()
        let removal = Task { await store.remove(shown) }
        await disk.held()
        #expect(store.profile(id) != nil && store.isRemoving(id))
        #expect(store.identityRepair(for: address) == .failure(.inUse))
        #expect(store.identityRepair(for: recordedAt) == .failure(.inUse))
        #expect(Self.refusal(store.forget(byAddress)) == .inUse)
        #expect(Self.refusal(store.forget(asRecorded)) == .inUse)
        disk.release(outcome)
        let result = await removal.value
        #expect(!store.isRemoving(id))
        await store.flush()
        let again = reopen(d)
        if outcome == .normal {
            #expect(result == .success(.forgotten))
            #expect(try HostKeyPinStore.pinned(host: derived) == nil && HostKeyPinStore.pinned(host: recorded) == nil)
            #expect(store.profile(id) == nil && again.profile(id) == nil)
            try HostKeyPinStore.pin(host: derived, fingerprint: "aa")         // saved again by a later connection
            #expect(Self.refusal(store.forget(byAddress)) == .changed)       // the profile it named is gone
            #expect(try HostKeyPinStore.pinned(host: derived) == "aa")
        } else {
            #expect(result == .failure(.notSaved))
            #expect(try HostKeyPinStore.pinned(host: derived) == "aa" && HostKeyPinStore.pinned(host: recorded) == "bb")
            #expect(store.profile(id) != nil && again.profile(id)?.hostTrustIdentifier == recorded)
            #expect(try store.identityRepair(for: address).get().profiles == [id])
        }
    }

    /// Two profiles share an identity. While the removal of one is being
    /// written, neither can be removed again (nor shown for removal), so the
    /// other is never taken for the identity's last user. Whatever the
    /// write's outcome, the identity stays while a profile uses it; once the
    /// first removal is on disk, the old confirmation for the other is stale
    /// and a fresh one forgets the identity.
    @Test(.timeLimit(.minutes(1)), arguments: [Disk.Mode.fail, .writeThenFail, .normal])
    func removalsOfProfilesSharingAnIdentityNeverOverlap(_ outcome: Disk.Mode) async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let endpoint = Self.endpoint(Self.testHost()), trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let anna = try store.create(endpoint: endpoint, username: "anna").get()
        let bob = try store.create(endpoint: endpoint, username: "bob").get()
        await store.flush()
        let first = try store.removal(of: anna).get(), second = try store.removal(of: bob).get()
        #expect(first.shared == [trustID: [bob]] && second.shared == [trustID: [anna]])
        disk.hold()
        let removal = Task { await store.remove(first) }
        await disk.held()
        #expect(store.removal(of: bob) == .failure(.inUse) && store.removal(of: anna) == .failure(.inUse))
        #expect(await store.remove(second) == .failure(.inUse))
        #expect(await store.remove(first) == .failure(.inUse))
        disk.release(outcome)
        let result = await removal.value
        await store.flush()
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        if outcome == .normal {
            #expect(result == .success(.kept(sharedWith: 1)))
            #expect(reopen(d).document.profiles.map(\.id) == [bob])
            #expect(await store.remove(second) == .failure(.changed))       // it would now forget the identity
            let last = try store.removal(of: bob).get()
            #expect(last.forgets == [trustID: "aa"])
            #expect(await store.remove(last) == .success(.forgotten))
            #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        } else {
            #expect(result == .failure(.notSaved))
            #expect(Set(reopen(d).document.profiles.map(\.id)) == [anna, bob])
        }
        await store.flush()
    }

    /// Changes made while a removal is being written. The profile being
    /// removed cannot be edited, renamed or given its own settings, and a new
    /// one with its address and account is a duplicate. Everything else
    /// changes as usual and is written once the write has settled, never as a
    /// competing snapshot meanwhile. If the write fails or its outcome is
    /// unknown, no file written afterwards lacks the profile, and after a
    /// restart it is there with every change; if it succeeds, no file written
    /// afterwards has it, every change is kept, and its session's writers
    /// bring nothing back.
    @Test(.timeLimit(.minutes(1)), arguments: [Disk.Mode.fail, .writeThenFail, .normal])
    func changesWhileARemovalIsWrittenAreKeptAndNeverDropOrRestoreTheProfile(_ outcome: Disk.Mode) async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let address = Self.endpoint(Self.testHost())
        let anna = try store.create(name: "Studio", endpoint: address, username: "anna").get()
        let lab = try store.create(name: "Lab", endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let annasSession = try #require(store.binding(for: anna))
        await store.flush()
        let shown = try store.removal(of: anna).get()
        disk.hold()
        let removal = Task { await store.remove(shown) }
        await disk.held()
        let writtenBefore = disk.written.count
        // The profile being removed.
        #expect(Self.failure(store.rename(anna, to: "Office")) == .inUse)
        #expect(Self.failure(store.edit(anna, endpoint: Self.endpoint(Self.testHost()), username: "bob")) == .inUse)
        #expect(Self.failure(store.setPreferences(anna, ProfilePreferences(audio: AudioPreference(enabled: false)))) == .inUse)
        #expect(store.create(endpoint: address, username: "anna") == .failure(.duplicate(anna)))
        annasSession.save(ProfilePreferences(pointer: PointerPreference(mode: .direct)))     // its last session's choice
        // Everything else.
        let moved = Self.endpoint(Self.testHost())
        #expect(Self.failure(store.rename(lab, to: "Lab 2")) == nil)
        #expect(Self.failure(store.edit(lab, endpoint: moved, username: "anna")) == nil)
        #expect(Self.failure(store.setPreferences(lab, ProfilePreferences(clipboard: ClipboardPreference(automaticSync: true)))) == nil)
        #expect(Self.failure(store.setDefaults(ProfilePreferences(audio: AudioPreference(enabled: false)))) == nil)
        let added = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "carol").get()
        let draft = store.binding(host: Self.testHost(), username: "dan")
        draft.recordSuccessfulConnection()
        disk.release(outcome)
        let result = await removal.value
        await store.flush()
        let afterwards = disk.written.dropFirst(writtenBefore + (outcome == .fail ? 0 : 1))   // after the removal's own write
        #expect(!afterwards.isEmpty)
        let again = reopen(d)
        let others: Set<UUID> = [lab, added, draft.profileID]
        #expect(again.profile(lab)?.name == "Lab 2" && again.profile(lab)?.endpoint == moved)
        #expect(again.profile(lab)?.preferences.clipboard?.automaticSync == true)
        #expect(again.document.defaults.audio?.enabled == false)
        if outcome == .normal {
            #expect(result == .success(.none))
            #expect(afterwards.allSatisfy { doc in !doc.profiles.contains { $0.id == anna } })
            #expect(Set(again.document.profiles.map(\.id)) == others)
            annasSession.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
            annasSession.recordSuccessfulConnection()
            #expect(store.profile(anna) == nil)
            await store.flush()
            #expect(reopen(d).profile(anna) == nil)
        } else {
            #expect(result == .failure(.notSaved))
            #expect(afterwards.allSatisfy { doc in doc.profiles.contains { $0.id == anna } })
            #expect(Set(again.document.profiles.map(\.id)) == others.union([anna]))
            #expect(again.profile(anna)?.name == "Studio" && again.profile(anna)?.preferences.pointer?.mode == .direct)
        }
    }

    /// While a removal is being written, a profile that uses its identity is
    /// added, or another profile is moved to its address: the identity is
    /// kept although that change is not on disk yet. What changes while the
    /// changes are then written decides nothing more: what the removal forgot
    /// or kept was decided when its own write completed, and an identity no
    /// longer used afterwards is not forgotten by it either.
    @Test(.timeLimit(.minutes(1))) func anIdentityGainedWhileARemovalIsWrittenIsKept() async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let a = Self.endpoint(Self.testHost()), b = Self.endpoint(Self.testHost())
        let ta = HostTrust.identifier(for: a), tb = HostTrust.identifier(for: b)
        for t in [ta, tb] { try HostKeyPinStore.pin(host: t, fingerprint: "aa") }
        defer { for t in [ta, tb] { try? HostKeyPinStore.forget(host: t) } }
        let annaA = try store.create(endpoint: a, username: "anna").get()
        let annaB = try store.create(endpoint: b, username: "anna").get()
        let lab = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "lab").get()
        await store.flush()
        let shownA = try store.removal(of: annaA).get()
        #expect(shownA.forgets == [ta: "aa"])
        disk.hold()
        let first = Task { await store.remove(shownA) }
        await disk.held()
        let bob = try store.create(endpoint: a, username: "bob").get()
        disk.hold()                                                             // the write of that change waits too
        disk.release(.normal)
        #expect(await first.value == .success(.retained))
        #expect(try HostKeyPinStore.pinned(host: ta) == "aa")
        await disk.held()
        #expect(Self.failure(store.edit(bob, endpoint: Self.endpoint(Self.testHost()), username: "bob")) == nil)
        disk.release(.normal)
        await store.flush()
        #expect(try HostKeyPinStore.pinned(host: ta) == "aa")
        let shownB = try store.removal(of: annaB).get()
        disk.hold()
        let second = Task { await store.remove(shownB) }
        await disk.held()
        #expect(Self.failure(store.edit(lab, endpoint: b, username: "lab")) == nil)
        disk.release(.normal)
        #expect(await second.value == .success(.retained))
        #expect(try HostKeyPinStore.pinned(host: tb) == "aa")
        await store.flush()
        let again = reopen(d)
        #expect(again.profile(annaA) == nil && again.profile(annaB) == nil)
        #expect(again.profile(bob) != nil && again.profile(lab)?.endpoint == b)
    }

    /// One identity of the profile is forgotten while another could not be
    /// read: the outcome is not "forgotten", and the unreadable one is not deleted.
    @Test func anIdentityForgottenBesideAnUnreadableOneIsNotReportedAsAllForgotten() async throws {
        struct Locked: Error {}
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let address = Self.endpoint(Self.testHost())
        let derived = HostTrust.identifier(for: address), recorded = HostTrust.identifier(for: Self.endpoint(Self.testHost()))
        let id = UUID()
        try Data("""
        {"schemaVersion":2,"migratedLegacyDefaults":true,"profiles":[{"id":"\(id.uuidString)",
        "endpoint":{"host":"\(address.host)","port":5900},"username":"anna","hostTrustIdentifier":"\(recorded)",
        "preferences":{},"created":"2026-10-01T10:00:00Z"}]}
        """.utf8).write(to: d.url.appending(path: "profiles.json"))
        let deletes = Recorder<String>()
        let pins = ProfileStore.PinAccess(pinned: { trustID in
            if trustID == derived { throw Locked() }
            return deletes.all.contains(trustID) ? nil : "aa"
        }, forget: { deletes.add($0) })
        let store = ProfileStore(directory: d.url, legacyDefaults: nil, pins: pins)
        let shown = try store.removal(of: id).get()
        #expect(shown.forgets == [recorded: "aa"] && shown.unreadable == [derived])
        let result = await store.remove(shown)
        #expect(result == .success(.retained))
        #expect(deletes.all == [recorded])
        #expect(!RootView.removalNotice(result, name: "Studio").contains("was forgotten"))
        await store.flush()
        #expect(reopen(d).profile(id) == nil)
    }

    /// The write status tells the outcome of the newest write: one that
    /// reports late changes nothing. A removal that could not be saved stays
    /// reported as not removed, with nothing forgotten, while the status
    /// clears once the profile is written back.
    @Test(.timeLimit(.minutes(1))) func theWriteStatusFollowsTheNewestWriteAndAFailedRemovalStaysReported() async throws {
        let orderedDirectory = Directory()
        let ordered = ProfileStore(directory: orderedDirectory.url, legacyDefaults: nil)
        ordered.report(nil, of: 1_000)
        ordered.report("older", of: 999)
        #expect(ordered.lastWriteError == nil)
        ordered.report("newer", of: 1_001)
        #expect(ordered.lastWriteError == "newer")
        await ordered.flush()
        #expect(ordered.lastWriteError == "newer")                            // its first write reported last: ignored

        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let id = try store.create(name: "Studio", endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        await store.flush()
        let shown = try store.removal(of: id).get()
        disk.hold()
        let removal = Task { await store.remove(shown) }
        await disk.held()
        disk.release(.fail, then: .normal)
        let result = await removal.value
        #expect(result == .failure(.notSaved) && store.lastWriteError != nil)
        await store.flush()
        #expect(store.lastWriteError == nil && reopen(d).profile(id) != nil)  // written back: the status clears
        let notice = RootView.removalNotice(result, name: "Studio")
        #expect(notice.contains("could not be removed") && notice.contains("Nothing was forgotten"))
    }

    // MARK: session writers: bound to the endpoint and account the session connected to

    /// An endpoint edited while its session runs: the success is not recorded
    /// on it, and no identity is associated with the new endpoint.
    @Test func anEndpointEditedDuringASessionGetsNoStaleTrustAssociation() async throws {
        let store = reopen(Directory())
        let id = try store.create(endpoint: Self.endpoint("mac-a.local"), username: "anna").get()
        let binding = try #require(store.binding(for: id))
        #expect(Self.failure(store.edit(id, endpoint: Self.endpoint("mac-b.local"), username: "anna")) == nil)
        binding.recordSuccessfulConnection()
        #expect(store.profile(id)?.hostTrustIdentifier == nil && store.profile(id)?.lastSuccessfulConnection == nil)
        await store.flush()
    }

    /// A profile retargeted (another address, or another account) while a
    /// session still holds its binding: nothing that session does reaches it
    /// (preferences, access time, identity association), in memory or on
    /// disk. A session of the retargeted profile writes normally.
    @Test(arguments: [true, false]) func aRetargetedProfileGetsNothingFromAStaleSession(_ addressChanged: Bool) async throws {
        let d = Directory()
        let store = reopen(d)
        let host = Self.testHost()
        let id = try store.create(name: "Studio", endpoint: Self.endpoint(host), username: "anna").get()
        store.binding(for: id)?.recordSuccessfulConnection()                 // connected once before
        let stale = try #require(store.binding(for: id))
        let target = addressChanged ? Self.endpoint(Self.testHost()) : Self.endpoint(host)
        let account = addressChanged ? "anna" : "bob"
        #expect(Self.failure(store.edit(id, endpoint: target, username: account)) == nil)
        await store.flush()
        let edited = try #require(store.profile(id))
        let editedOnDisk = try #require(reopen(d).profile(id))
        stale.save(ProfilePreferences(audio: AudioPreference(enabled: false), clipboard: ClipboardPreference(automaticSync: true)))
        stale.recordSuccessfulConnection()
        #expect(store.profile(id) == edited)
        #expect(edited.preferences == ProfilePreferences() && edited.endpoint == target && edited.username == account)
        #expect(edited.hostTrustIdentifier == (addressChanged ? nil : HostTrust.identifier(for: Self.endpoint(host))))
        await store.flush()
        #expect(reopen(d).profile(id) == editedOnDisk)
        let current = try #require(store.binding(for: id))
        current.save(ProfilePreferences(audio: AudioPreference(enabled: false)))
        current.recordSuccessfulConnection()
        await store.flush()
        let written = try #require(reopen(d).profile(id))
        #expect(written.preferences == ProfilePreferences(audio: AudioPreference(enabled: false)))
        #expect(written.hostTrustIdentifier == HostTrust.identifier(for: target))
    }

    /// A rename changes neither the Mac nor the account: its session keeps saving.
    @Test func aRenamedProfileStillReceivesItsSessionsWrites() async throws {
        let d = Directory()
        let store = reopen(d)
        let endpoint = Self.endpoint(Self.testHost())
        let id = try store.create(endpoint: endpoint, username: "anna").get()
        let binding = try #require(store.binding(for: id))
        #expect(Self.failure(store.rename(id, to: "Office")) == nil)
        binding.save(ProfilePreferences(audio: AudioPreference(enabled: false)))
        binding.recordSuccessfulConnection()
        await store.flush()
        let again = try #require(reopen(d).profile(id))
        #expect(again.name == "Office" && again.preferences.audio == AudioPreference(enabled: false))
        #expect(again.lastSuccessfulConnection != nil && again.hostTrustIdentifier == HostTrust.identifier(for: endpoint))
    }

    /// The tracking speed is one more choice of the same hierarchy: this Mac's
    /// own, else the one for every Mac, else Normal. Never set, it is not in
    /// the saved document at all, so a document saved before it existed reads
    /// as Normal and one that never chose it is written as before.
    @Test func theTrackingSpeedFollowsTheHierarchyAndIsAbsentUntilChosen() async throws {
        #expect(TrackingPreference.Speed.normal.gain == 1)
        #expect(TrackingPreference.Speed.slow.gain < 1 && TrackingPreference.Speed.fast.gain > 1)
        let d = Directory()
        let store = reopen(d)
        let mac = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let other = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        await store.flush()
        let file = d.url.appending(path: "profiles.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("tracking"))
        #expect(try #require(store.binding(for: mac)).preferences.resolved(over: store.document.defaults).tracking == nil)

        #expect(Self.failure(store.setDefaults(ProfilePreferences(tracking: TrackingPreference(speed: .fast)))) == nil)
        #expect(Self.failure(store.setPreferences(mac, ProfilePreferences(tracking: TrackingPreference(speed: .slow)))) == nil)
        await store.flush()
        let again = reopen(d)
        let own = try #require(again.binding(for: mac)), inherited = try #require(again.binding(for: other))
        #expect(own.preferences.resolved(over: own.defaults).tracking?.speed == .slow)
        #expect(inherited.preferences.tracking == nil && inherited.preferences.resolved(over: inherited.defaults).tracking?.speed == .fast)
        // A choice of another feature made in a session leaves it as it is.
        own.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        #expect(again.profile(mac)?.preferences.tracking?.speed == .slow)
    }

    /// A session saves only what it changed, only for its own profile: another
    /// profile, the editor's choices for other features and the global
    /// defaults stay as they are, and defaults are never copied into a profile.
    @Test func aSessionSavesOnlyWhatItChangedForItsOwnProfile() async throws {
        let d = Directory()
        let store = reopen(d)
        let defaults = ProfilePreferences(audio: AudioPreference(enabled: false), pointer: PointerPreference(mode: .direct))
        #expect(Self.failure(store.setDefaults(defaults)) == nil)
        let a = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let b = try store.create(endpoint: Self.endpoint(Self.testHost()), username: "anna").get()
        let session = try #require(store.binding(for: a))
        #expect(session.defaults == defaults && session.preferences == ProfilePreferences())
        #expect(Self.failure(store.setPreferences(a, ProfilePreferences(display: DisplayPreference(profile: .moreSpace)))) == nil)
        session.save(ProfilePreferences(clipboard: ClipboardPreference(automaticSync: true)))
        let expected = ProfilePreferences(display: DisplayPreference(profile: .moreSpace), clipboard: ClipboardPreference(automaticSync: true))
        #expect(store.profile(a)?.preferences == expected)
        #expect(store.profile(b)?.preferences == ProfilePreferences() && store.document.defaults == defaults)
        await store.flush()
        let again = reopen(d)
        #expect(again.profile(a)?.preferences == expected && again.profile(b)?.preferences == ProfilePreferences())
        #expect(again.document.defaults == defaults)
    }

    /// A new connection's profile is saved at its first desktop only when no
    /// identical profile (same address and account) was saved meanwhile; its
    /// writes never reach that profile. Without a conflict it is saved with
    /// the name it was given.
    @Test func aDraftIsNotSavedBesideAProfileAddedMeanwhile() async throws {
        let d = Directory()
        let store = reopen(d)
        let host = Self.testHost()
        let draft = store.binding(host: host, username: "anna", name: "Nearby Studio")
        draft.save(ProfilePreferences(audio: AudioPreference(enabled: false)))
        let added = try store.create(name: "Added by hand", endpoint: Self.endpoint(host), username: "anna").get()
        draft.recordSuccessfulConnection()
        draft.save(ProfilePreferences(clipboard: ClipboardPreference(automaticSync: true)))
        #expect(store.document.profiles.map(\.id) == [added] && store.profile(draft.profileID) == nil)
        let kept = try #require(store.profile(added))
        #expect(kept.name == "Added by hand" && kept.preferences == ProfilePreferences() && kept.lastSuccessfulConnection == nil)
        await store.flush()
        #expect(reopen(d).profile(added) == reopen(d).document.profiles.first && reopen(d).document.profiles.count == 1)
        let nearby = store.binding(host: Self.testHost(), username: "anna", name: "Nearby Studio")
        nearby.recordSuccessfulConnection()
        await store.flush()
        #expect(reopen(d).profile(nearby.profileID)?.name == "Nearby Studio")
    }

    /// A connection the person chose not to save: defaults apply, nothing is written.
    @Test func anUnsavedConnectionWritesNothing() async throws {
        let d = Directory()
        let store = reopen(d)
        #expect(Self.failure(store.setDefaults(ProfilePreferences(audio: AudioPreference(enabled: false)))) == nil)
        let binding = store.unsavedBinding()
        #expect(binding.defaults.audio?.enabled == false && binding.preferences == ProfilePreferences())
        binding.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        binding.recordSuccessfulConnection()
        #expect(store.document.profiles.isEmpty)
        await store.flush()
        #expect(reopen(d).document.profiles.isEmpty)
    }

    /// Repair forgets exactly the identity it names, lists the profiles that
    /// use it, and reconnects nothing.
    @Test func identityRepairForgetsExactlyOneIdentity() async throws {
        let store = reopen(Directory())
        let host = Self.testHost()
        let standard = HostTrust.identifier(for: Self.endpoint(host))
        let custom = HostTrust.identifier(for: Self.endpoint(host, 5901))
        for id in [standard, custom] { try HostKeyPinStore.pin(host: id, fingerprint: "aa") }
        defer { for id in [standard, custom] { try? HostKeyPinStore.forget(host: id) } }
        let a = try store.create(endpoint: Self.endpoint(host, 5901), username: "anna").get()
        let b = try store.create(endpoint: Self.endpoint(host), username: "anna").get()
        for id in [a, b] { store.binding(for: id)?.recordSuccessfulConnection() }
        let repair = try store.identityRepair(for: Self.endpoint(host, 5901)).get()
        #expect(repair.trustIdentifier == custom && repair.profiles == [a] && repair.fingerprint == "aa")
        #expect(Self.refusal(store.forget(repair)) == nil)
        #expect(try HostKeyPinStore.pinned(host: custom) == nil)
        #expect(try HostKeyPinStore.pinned(host: standard) == "aa")
        #expect(store.profile(a)?.hostTrustIdentifier == nil && store.profile(b)?.hostTrustIdentifier == standard)
        await store.flush()
    }

    /// From the claim until its teardown has completed, a session owns its
    /// endpoint's identity: nothing forgets it, whatever was confirmed before.
    /// Another identity stays repairable meanwhile.
    @Test func anIdentityOwnedByASessionIsNeverForgotten() async throws {
        let slot = LiveSessionSlot()
        let store = ProfileStore(directory: Directory().url, legacyDefaults: nil, ownsTrust: { slot.ownsTrust($0) })
        let endpoint = Self.endpoint(Self.testHost()), unrelated = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint), unrelatedID = HostTrust.identifier(for: unrelated)
        for id in [trustID, unrelatedID] { try HostKeyPinStore.pin(host: id, fingerprint: "aa") }
        defer { for id in [trustID, unrelatedID] { try? HostKeyPinStore.forget(host: id) } }
        let confirmed = try store.identityRepair(for: endpoint).get()          // shown before any session
        let claim = try #require(slot.claim(trust: trustID))                   // reserved: connecting or waiting
        #expect(store.identityRepair(for: endpoint) == .failure(.inUse))
        #expect(Self.refusal(store.forget(confirmed)) == .inUse)
        #expect(Self.refusal(store.forget(try store.identityRepair(for: unrelated).get())) == nil)
        slot.beginTeardown(claim)                                              // closing
        let successor = try #require(slot.claim(trust: "successor-test-\(UUID().uuidString)"))
        #expect(Self.refusal(store.forget(confirmed)) == .inUse)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        #expect(try HostKeyPinStore.pinned(host: unrelatedID) == nil)
        slot.finish(claim)                                                     // teardown completed
        #expect(Self.refusal(store.forget(confirmed)) == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        slot.finish(successor)
        // A claim taken without an identity gets one bound once; it is never replaced.
        let late = try #require(slot.claim())
        slot.bind(trust: trustID, to: late)
        slot.bind(trust: unrelatedID, to: late)
        #expect(slot.ownsTrust(trustID) && !slot.ownsTrust(unrelatedID))
        slot.finish(late)
        #expect(!slot.ownsTrust(trustID))
        await store.flush()
    }

    /// The confirmation is for one saved identity. Nothing can be confirmed
    /// while none is saved; if the one shown was removed or replaced meanwhile,
    /// nothing is deleted and nothing is reported as forgotten.
    @Test func aConfirmationForAnotherIdentityStateDeletesNothing() async throws {
        let store = reopen(Directory())
        let endpoint = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint)
        defer { try? HostKeyPinStore.forget(host: trustID) }
        #expect(store.identityRepair(for: endpoint) == .failure(.nothingSaved))
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        let shown = try store.identityRepair(for: endpoint).get()
        try HostKeyPinStore.forget(host: trustID)
        #expect(Self.refusal(store.forget(shown)) == .nothingSaved)            // already gone: not a success
        try HostKeyPinStore.pin(host: trustID, fingerprint: "bb")             // acquired after it was shown
        #expect(Self.refusal(store.forget(shown)) == .changed)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "bb")
        let fresh = try store.identityRepair(for: endpoint).get()
        #expect(fresh.fingerprint == "bb" && Self.refusal(store.forget(fresh)) == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        await store.flush()
    }

    /// The confirmation names the saved connections that use the identity; if
    /// another one now uses it (added by hand or saved by a session that
    /// completed meanwhile), nothing is deleted.
    @Test func aConfirmationWhoseConnectionsChangedDeletesNothing() async throws {
        let store = reopen(Directory())
        let host = Self.testHost(), endpoint = Self.endpoint(host)
        let trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let anna = try store.create(endpoint: endpoint, username: "anna").get()
        let shown = try store.identityRepair(for: endpoint).get()
        #expect(shown.profiles == [anna])
        let bob = try store.create(endpoint: endpoint, username: "bob").get()
        #expect(Self.refusal(store.forget(shown)) == .changed)
        let withBob = try store.identityRepair(for: endpoint).get()
        let carol = store.binding(host: host, username: "carol")               // a session completed meanwhile
        carol.recordSuccessfulConnection()
        #expect(Self.refusal(store.forget(withBob)) == .changed)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        let current = try store.identityRepair(for: endpoint).get()
        #expect(current.profiles == [anna, bob, carol.profileID] && Self.refusal(store.forget(current)) == nil)
        await store.flush()
    }

    /// A connection whose recorded identity is the one being forgotten counts,
    /// even when its address names another; that record is cleared with it.
    @Test func aRecordedIdentityCountsAsAReferenceWhenTheAddressDiffers() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let endpoint = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint), id = UUID()
        try Data("""
        {"schemaVersion":2,"migratedLegacyDefaults":true,"profiles":[{"id":"\(id.uuidString)",
        "endpoint":{"host":"\(Self.testHost())","port":5900},"username":"anna","hostTrustIdentifier":"\(trustID)",
        "preferences":{},"created":"2026-10-01T10:00:00Z"}]}
        """.utf8).write(to: d.url.appending(path: "profiles.json"))
        let store = reopen(d)
        try #require(store.loadIssue == nil && store.profile(id) != nil)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let shown = try store.identityRepair(for: endpoint).get()
        #expect(shown.profiles == [id])
        #expect(Self.refusal(store.forget(shown)) == nil)
        #expect(store.profile(id)?.hostTrustIdentifier == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        await store.flush()
    }

    /// Saved connections that cannot be read reliably, or a Keychain that
    /// cannot be read: nothing is shown as forgettable and nothing is deleted.
    @Test func forgettingIsRefusedWithoutAReliableInventory() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 99, "profiles": []}"#.utf8).write(to: d.url.appending(path: "profiles.json"))
        let newer = reopen(d)
        let endpoint = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: endpoint)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let confirmed = ProfileStore.IdentityRepair(endpoint: endpoint, trustIdentifier: trustID, profiles: [], fingerprint: "aa")
        #expect(newer.identityRepair(for: endpoint) == .failure(.unavailable))
        #expect(Self.refusal(newer.forget(confirmed)) == .unavailable)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        struct Locked: Error {}
        let deletes = Recorder<String>()
        let locked = ProfileStore(directory: Directory().url, legacyDefaults: nil,
                                  pins: .init(pinned: { _ in throw Locked() }, forget: { deletes.add($0) }))
        #expect(locked.identityRepair(for: endpoint) == .failure(.failed))
        #expect(Self.refusal(locked.forget(confirmed)) == .failed && deletes.all.isEmpty)
    }

    // MARK: repair: an identity a profile stopped using, until that change is on disk

    /// A profile moves to another address. Until that change is on disk, the
    /// file may still say the profile uses its old address's identity, so no
    /// repair forgets it: none shown now, nor one shown before the profile
    /// used it (`.inUse` while written, `.unavailable` once the write failed
    /// or its outcome is unknown). Another identity, and changes that keep
    /// every identity in use, are unaffected. After a restart the file's
    /// profile still has its identity; once a later write succeeds, the
    /// repair shown before forgets it as usual.
    @Test(.timeLimit(.minutes(1)), arguments: [Disk.Mode.fail, .writeThenFail, .normal])
    func noRepairForgetsAnIdentityAProfileLeftUntilThatIsOnDisk(_ outcome: Disk.Mode) async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let old = Self.endpoint(Self.testHost()), new = Self.endpoint(Self.testHost()), unrelated = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: old), unrelatedID = HostTrust.identifier(for: unrelated)
        for t in [trustID, unrelatedID] { try HostKeyPinStore.pin(host: t, fingerprint: "aa") }
        defer { for t in [trustID, unrelatedID] { try? HostKeyPinStore.forget(host: t) } }
        let bob = try store.create(endpoint: old, username: "bob").get()      // shares the identity throughout
        let lab = try store.create(endpoint: unrelated, username: "lab").get()
        let shown = try store.identityRepair(for: old).get()                   // shown before anna used it
        #expect(shown.profiles == [bob])
        let anna = try store.create(name: "Studio", endpoint: new, username: "anna").get()
        #expect(Self.failure(store.edit(anna, endpoint: old, username: "anna")) == nil)
        store.binding(for: anna)?.recordSuccessfulConnection()
        await store.flush()
        #expect(try store.identityRepair(for: old).get().profiles == [anna, bob])
        disk.hold()
        #expect(Self.failure(store.edit(anna, endpoint: new, username: "anna")) == nil)
        await disk.held()
        #expect(store.identityRepair(for: old) == .failure(.inUse))
        #expect(Self.refusal(store.forget(shown)) == .inUse)
        #expect(Self.failure(store.rename(anna, to: "Office")) == nil)
        #expect(Self.failure(store.edit(lab, endpoint: unrelated, username: "lab 2")) == nil)
        #expect(try store.identityRepair(for: unrelated).get().profiles == [lab])
        disk.release(outcome, then: outcome)
        await store.flush()
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        if outcome != .normal {
            #expect(store.lastWriteError != nil)
            #expect(store.identityRepair(for: old) == .failure(.unavailable))
            #expect(Self.refusal(store.forget(shown)) == .unavailable)
            #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
            if outcome == .fail {
                let again = reopen(d)
                #expect(again.profile(anna)?.endpoint == old && again.profile(anna)?.hostTrustIdentifier == trustID)
                #expect(try again.identityRepair(for: old).get().profiles == [anna, bob])
            }
            disk.set(.normal)
            #expect(Self.failure(store.setDefaults(ProfilePreferences(audio: AudioPreference(enabled: false)))) == nil)
            await store.flush()
        }
        #expect(store.lastWriteError == nil && reopen(d).profile(anna)?.endpoint == new)
        #expect(try store.identityRepair(for: old).get() == shown)
        #expect(Self.refusal(store.forget(shown)) == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        #expect(try HostKeyPinStore.pinned(host: unrelatedID) == "aa")
    }

    /// While a removal is being written, another profile moves to another
    /// address: that change waits for the removal's write, so the file keeps
    /// the old address, and no repair forgets its identity, not even once the
    /// removal's own write succeeded (its snapshot was taken before the
    /// change). Only the write that includes the change settles it; if that
    /// one fails or its outcome is unknown, the identity is kept.
    @Test(.timeLimit(.minutes(1)), arguments: [Disk.Mode.fail, .writeThenFail, .normal])
    func aRepairWaitsForAChangeHeldBackByARemovalToBeOnDisk(_ outcome: Disk.Mode) async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let a = Self.endpoint(Self.testHost()), b = Self.endpoint(Self.testHost())
        let ta = HostTrust.identifier(for: a), tb = HostTrust.identifier(for: b)
        try HostKeyPinStore.pin(host: ta, fingerprint: "aa")
        try HostKeyPinStore.pin(host: tb, fingerprint: "bb")
        defer { for t in [ta, tb] { try? HostKeyPinStore.forget(host: t) } }
        let annaA = try store.create(endpoint: a, username: "anna").get()
        let annaB = try store.create(endpoint: b, username: "anna").get()
        store.binding(for: annaB)?.recordSuccessfulConnection()
        await store.flush()
        // What a confirmation shown while no saved Mac used the identity holds.
        let orphan = ProfileStore.IdentityRepair(endpoint: b, trustIdentifier: tb, profiles: [], fingerprint: "bb")
        let shown = try store.removal(of: annaA).get()
        disk.hold()
        let removal = Task { await store.remove(shown) }
        await disk.held()
        #expect(Self.failure(store.edit(annaB, endpoint: Self.endpoint(Self.testHost()), username: "anna")) == nil)
        #expect(store.identityRepair(for: b) == .failure(.inUse))
        #expect(Self.refusal(store.forget(orphan)) == .inUse)
        disk.hold()                                                             // the change's own write waits next
        disk.release(.normal)
        #expect(await removal.value == .success(.forgotten))
        await disk.held()
        #expect(store.identityRepair(for: b) == .failure(.inUse))
        #expect(Self.refusal(store.forget(orphan)) == .inUse)
        let restarted = reopen(d)                                               // what a restart reads now
        #expect(restarted.profile(annaA) == nil && restarted.profile(annaB)?.endpoint == b)
        #expect(try HostKeyPinStore.pinned(host: tb) == "bb" && HostKeyPinStore.pinned(host: ta) == nil)
        disk.release(outcome)
        await store.flush()
        if outcome == .normal {
            #expect(reopen(d).profile(annaB)?.endpoint != b)
            #expect(try store.identityRepair(for: b).get().profiles.isEmpty)
            #expect(Self.refusal(store.forget(orphan)) == nil)
            #expect(try HostKeyPinStore.pinned(host: tb) == nil)
        } else {
            #expect(store.identityRepair(for: b) == .failure(.unavailable))
            #expect(Self.refusal(store.forget(orphan)) == .unavailable)
            #expect(try HostKeyPinStore.pinned(host: tb) == "bb")
            if outcome == .fail { #expect(reopen(d).profile(annaB)?.hostTrustIdentifier == tb) }
        }
    }

    /// How a saved profile stops using the identity recorded for it, which its address does not name.
    enum RecordedChange: CaseIterable, Sendable { case edit, connection, repair }

    /// A profile whose recorded identity differs from its address's: moved to
    /// another address, it stops using both; connected again, the recorded
    /// one is replaced; repaired, that record is cleared (and the identity
    /// saved again by a later connection). While the write of the change
    /// fails, no repair forgets an identity the file still names for it, the
    /// address's identity stays repairable while the profile uses it, and a
    /// restart finds the file and the identities intact. Once a later write
    /// succeeds, the repair shows no saved Mac for them.
    @Test(arguments: RecordedChange.allCases)
    func anIdentityRecordedForAProfileIsKeptUntilItsChangeIsOnDisk(_ change: RecordedChange) async throws {
        let d = Directory(), disk = Disk()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let address = Self.endpoint(Self.testHost()), recordedAt = Self.endpoint(Self.testHost())
        let derived = HostTrust.identifier(for: address), recorded = HostTrust.identifier(for: recordedAt)
        let id = UUID()
        try Data("""
        {"schemaVersion":2,"migratedLegacyDefaults":true,"profiles":[{"id":"\(id.uuidString)",
        "endpoint":{"host":"\(address.host)","port":5900},"username":"anna","hostTrustIdentifier":"\(recorded)",
        "preferences":{},"created":"2026-10-01T10:00:00Z"}]}
        """.utf8).write(to: d.url.appending(path: "profiles.json"))
        try HostKeyPinStore.pin(host: derived, fingerprint: "aa")
        try HostKeyPinStore.pin(host: recorded, fingerprint: "bb")
        defer { for t in [derived, recorded] { try? HostKeyPinStore.forget(host: t) } }
        let store = Self.store(d, disk)
        disk.set(.fail)
        switch change {
        case .edit:
            #expect(Self.failure(store.edit(id, endpoint: Self.endpoint(Self.testHost()), username: "anna")) == nil)
        case .connection:
            store.binding(for: id)?.recordSuccessfulConnection()
            #expect(store.profile(id)?.hostTrustIdentifier == derived)
        case .repair:
            let repair = try store.identityRepair(for: recordedAt).get()
            #expect(repair.profiles == [id] && Self.refusal(store.forget(repair)) == nil)
            #expect(store.profile(id)?.hostTrustIdentifier == nil)
            try HostKeyPinStore.pin(host: recorded, fingerprint: "bb")
        }
        await store.flush()
        #expect(store.lastWriteError != nil)
        let kept = change == .edit ? [(address, "aa"), (recordedAt, "bb")] : [(recordedAt, "bb")]
        for (endpoint, fingerprint) in kept {
            let trustID = HostTrust.identifier(for: endpoint)
            let orphan = ProfileStore.IdentityRepair(endpoint: endpoint, trustIdentifier: trustID, profiles: [], fingerprint: fingerprint)
            #expect(store.identityRepair(for: endpoint) == .failure(.unavailable))
            #expect(Self.refusal(store.forget(orphan)) == .unavailable)
            #expect(try HostKeyPinStore.pinned(host: trustID) == fingerprint)
        }
        if change != .edit { #expect(try store.identityRepair(for: address).get().profiles == [id]) }
        let again = reopen(d)
        #expect(again.profile(id)?.endpoint == address && again.profile(id)?.hostTrustIdentifier == recorded)
        #expect(try again.identityRepair(for: recordedAt).get().profiles == [id])
        disk.set(.normal)
        #expect(Self.failure(store.setDefaults(ProfilePreferences(audio: AudioPreference(enabled: false)))) == nil)
        await store.flush()
        for (endpoint, fingerprint) in kept {
            let repair = try store.identityRepair(for: endpoint).get()
            #expect(repair.profiles.isEmpty && repair.fingerprint == fingerprint)
        }
    }

    /// A profile leaves an identity, takes it up again and leaves it again
    /// while the writes are under way. The first write's success settles
    /// nothing later; when the write that takes it up again succeeds and the
    /// last one fails, the file uses the identity, and it is kept. Once a
    /// later write succeeds, a repair shown before forgets it.
    @Test(.timeLimit(.minutes(1))) func anIdentityLeftAgainIsKeptUntilTheNewestChangeIsOnDisk() async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let home = Self.endpoint(Self.testHost()), mac = Self.endpoint(Self.testHost())
        let trustID = HostTrust.identifier(for: mac)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let orphan = try store.identityRepair(for: mac).get()                   // shown while no saved Mac used it
        #expect(orphan.profiles.isEmpty)
        let id = try store.create(endpoint: mac, username: "anna").get()
        await store.flush()
        disk.hold()
        #expect(Self.failure(store.edit(id, endpoint: home, username: "anna")) == nil)     // leaves it
        await disk.held()
        #expect(Self.failure(store.edit(id, endpoint: mac, username: "anna")) == nil)      // takes it up again
        #expect(Self.refusal(store.forget(orphan)) == .changed)
        #expect(Self.failure(store.edit(id, endpoint: home, username: "anna")) == nil)     // leaves it again
        #expect(store.identityRepair(for: mac) == .failure(.inUse) && Self.refusal(store.forget(orphan)) == .inUse)
        disk.hold()                                                             // the second write waits next
        disk.release(.normal)                                                   // the first succeeds
        await disk.held()
        #expect(store.identityRepair(for: mac) == .failure(.inUse) && Self.refusal(store.forget(orphan)) == .inUse)
        disk.release(.normal, then: .fail)                                      // the second succeeds, the last fails
        await store.flush()
        #expect(store.lastWriteError != nil && reopen(d).profile(id)?.endpoint == mac)
        #expect(store.identityRepair(for: mac) == .failure(.unavailable) && Self.refusal(store.forget(orphan)) == .unavailable)
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        disk.set(.normal)
        #expect(Self.failure(store.rename(id, to: "Studio")) == nil)
        await store.flush()
        #expect(reopen(d).profile(id)?.endpoint == home)
        #expect(Self.refusal(store.forget(orphan)) == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
    }

    /// A removal would forget an identity another profile left in a change
    /// that could not be saved: the removal's own write, taken after that
    /// change, decides. If it fails, both profiles and the identity are kept,
    /// also after a restart; once it succeeds, the file uses the identity no
    /// more, so it is forgotten as shown, and that change is settled too.
    @Test func aRemovalForgetsAnIdentityAnotherProfileLeftOnlyOnceItsOwnWriteSucceeds() async throws {
        let d = Directory(), disk = Disk()
        let store = Self.store(d, disk)
        let mac = Self.endpoint(Self.testHost()), trustID = HostTrust.identifier(for: mac)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "aa")
        defer { try? HostKeyPinStore.forget(host: trustID) }
        let anna = try store.create(endpoint: mac, username: "anna").get()
        let bob = try store.create(endpoint: mac, username: "bob").get()
        await store.flush()
        disk.set(.fail)
        #expect(Self.failure(store.edit(bob, endpoint: Self.endpoint(Self.testHost()), username: "bob")) == nil)
        await store.flush()
        #expect(store.identityRepair(for: mac) == .failure(.unavailable))
        let shown = try store.removal(of: anna).get()
        #expect(shown.forgets == [trustID: "aa"] && shown.shared.isEmpty)
        #expect(await store.remove(shown) == .failure(.notSaved))
        await store.flush()
        #expect(try HostKeyPinStore.pinned(host: trustID) == "aa")
        #expect(Set(reopen(d).document.profiles.filter { $0.endpoint == mac }.map(\.id)) == [anna, bob])
        disk.set(.normal)
        let fresh = try store.removal(of: anna).get()
        #expect(await store.remove(fresh) == .success(.forgotten))
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        await store.flush()
        let again = reopen(d)
        #expect(again.document.profiles.map(\.id) == [bob] && again.profile(bob)?.endpoint != mac)
        try HostKeyPinStore.pin(host: trustID, fingerprint: "bb")             // saved again by a later connection
        #expect(try store.identityRepair(for: mac).get().profiles.isEmpty)
    }

    // MARK: schema 2

    @Test func aSchemaOneDocumentIsReadWithoutLossAndWrittenAsSchemaTwo() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        let id = UUID()
        let v1 = Data("""
        {"schemaVersion":1,"migratedLegacyDefaults":true,"profiles":[{"id":"\(id.uuidString)","name":"Studio",
        "endpoint":{"host":"mac.local","port":5900},"username":"anna","hostTrustIdentifier":"mac.local",
        "lastSuccessfulConnection":"2026-11-01T10:00:00Z","preferences":{"audio":{"enabled":false}},
        "created":"2026-10-01T10:00:00Z"}]}
        """.utf8)
        let file = d.url.appending(path: "profiles.json")
        try v1.write(to: file)
        let store = reopen(d)
        #expect(store.loadIssue == nil && store.document.defaults == ProfilePreferences())
        let profile = try #require(store.profile(id))
        #expect(profile.name == "Studio" && profile.username == "anna" && profile.hostTrustIdentifier == "mac.local")
        #expect(profile.preferences.audio?.enabled == false && profile.lastSuccessfulConnection != nil)
        #expect(try Data(contentsOf: file) == v1)                             // reading changes nothing
        #expect(Self.failure(store.setDefaults(ProfilePreferences(clipboard: ClipboardPreference(automaticSync: true)))) == nil)
        await store.flush()
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        #expect(written?["schemaVersion"] as? Int == 2)
        let again = reopen(d)
        #expect(again.profile(id) == profile && again.document.defaults.clipboard?.automaticSync == true)
    }

    /// Profile override, then global default, then the feature's default; the
    /// global default is never copied into a profile.
    @Test func globalDefaultsApplyOnlyWhereAProfileSetsNothing() async throws {
        let store = reopen(Directory())
        #expect(Self.failure(store.setDefaults(ProfilePreferences(audio: AudioPreference(enabled: false),
                                                                  clipboard: ClipboardPreference(automaticSync: true)))) == nil)
        let id = try store.create(endpoint: Self.endpoint("mac.local"), username: "anna").get()
        store.binding(for: id)?.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        let binding = try #require(store.binding(for: id))
        let resolved = binding.preferences.resolved(over: binding.defaults)
        #expect(resolved.audio?.enabled == true)                               // the profile's own choice
        #expect(resolved.clipboard?.automaticSync == true)                     // the global default
        #expect(resolved.display == nil)                                       // the feature's default applies
        #expect(store.profile(id)?.preferences == ProfilePreferences(audio: AudioPreference(enabled: true)))
        await store.flush()
    }

    @Test func storedDocumentHoldsNoSecretFields() throws {
        let profile = ConnectionProfile(id: UUID(), name: "Studio", endpoint: ConnectionEndpoint(host: "mac.local", port: 5900),
                                        username: "anna", credentialReference: "ref-1", hostTrustIdentifier: "pin-1",
                                        lastSuccessfulConnection: nil, preferences: ProfilePreferences(), created: Date())
        let json = String(decoding: try JSONEncoder().encode(profile), as: UTF8.self).lowercased()
        #expect(!json.contains("password") && !json.contains("secret"))
        #expect(!URL.applicationSupportDirectory.path().contains("/Documents"))
        // The app's own store is never opened by tests: that would migrate and write the real container.
        #expect(ProfileStore.defaultDirectory.path(percentEncoded: false).contains("/Library/Application Support/Profiles"))
    }
}
