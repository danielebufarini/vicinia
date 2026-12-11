// Vicinia tests — saved Mac passwords: the one Keychain service and the
// attributes of its items, typed reads, the use recorded on disk before a
// password may sign in (so one the Mac refused, or never answered for, is
// not used again even after a restart with every later write failing, and
// stays recorded until its item is known to be deleted), and the saved
// Macs' references (one item per Mac, deleted only once the change is on disk).
// Each test uses its own directory; a fake Keychain outlives the stores built
// over it, like the device's.
// SPDX-License-Identifier: MIT

import Foundation
import Security
import Synchronization
import Testing
@testable import Vicinia

/// An in-memory Keychain with failure injection and parked operations.
final class FakeKeychain: Sendable {
    struct State {
        /// By service, then reference.
        var items: [String: [String: [UInt8]]] = [:]
        var copyStatus: OSStatus?
        var addStatus: OSStatus?
        var deleteStatus: OSStatus?
        var parkAdds = false
        var parkCopies = false
        var calls: [String] = []
        /// Every deletion, as "<service> <reference>".
        var deletions: [String] = []
    }
    let state = Mutex(State())
    private let arrived = DispatchSemaphore(value: 0)
    private let proceed = DispatchSemaphore(value: 0)

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }
    /// The saved passwords: the items of the one service in use.
    var items: [String: [UInt8]] { state.withLock { $0.items[KeychainAccess.service] ?? [:] } }
    /// Every item, of any service.
    var total: Int { state.withLock { $0.items.values.reduce(0) { $0 + $1.count } } }

    /// Waits until a parked add has started (off the main actor and the task pool).
    func waitForParkedAdd() async -> Bool {
        await withCheckedContinuation { [arrived] c in
            DispatchQueue.global().async { c.resume(returning: arrived.wait(timeout: .now() + 5) == .success) }
        }
    }
    func releaseParkedAdd() { proceed.signal() }

    private let copyArrived = DispatchSemaphore(value: 0)
    private let copyProceed = DispatchSemaphore(value: 0)
    /// Waits until a parked read has started (off the main actor and the task pool).
    func waitForParkedCopy() async -> Bool {
        await withCheckedContinuation { [copyArrived] c in
            DispatchQueue.global().async { c.resume(returning: copyArrived.wait(timeout: .now() + 5) == .success) }
        }
    }
    func releaseParkedCopy() { copyProceed.signal() }

    var access: KeychainAccess {
        KeychainAccess(
            copy: { [self] reference in
                if state.withLock({ $0.parkCopies }) {
                    copyArrived.signal()
                    _ = copyProceed.wait(timeout: .now() + 10)
                }
                return state.withLock { s in
                    s.calls.append("copy")
                    if let status = s.copyStatus { return (status, nil) }
                    guard let bytes = s.items[KeychainAccess.service]?[reference] else { return (errSecItemNotFound, nil) }
                    return (errSecSuccess, Data(bytes))
                }
            },
            add: { [self] reference, bytes in
                let park = state.withLock { s in s.calls.append("add"); return s.parkAdds }
                if park {
                    arrived.signal()
                    _ = proceed.wait(timeout: .now() + 10)
                }
                return state.withLock { s in
                    if let status = s.addStatus { return status }
                    guard s.items[KeychainAccess.service]?[reference] == nil else { return errSecDuplicateItem }
                    s.items[KeychainAccess.service, default: [:]][reference] = bytes
                    return errSecSuccess
                }
            },
            delete: { [self] service, reference in
                state.withLock { s in
                    s.calls.append("delete")
                    s.deletions.append("\(service) \(reference)")
                    if let status = s.deleteStatus { return status }
                    return s.items[service]?.removeValue(forKey: reference) == nil ? errSecItemNotFound : errSecSuccess
                }
            })
    }
}

/// A writer that can be made to fail, shared by the stores of one test.
final class FlakyWriter: Sendable {
    let failing = Mutex(false)
    var write: @Sendable (Data, URL) throws -> Void {
        { [self] data, url in
            struct Refused: Error {}
            if failing.withLock({ $0 }) { throw Refused() }
            try data.write(to: url, options: .atomic)
        }
    }
    func fail(_ on: Bool) { failing.withLock { $0 = on } }
}

@MainActor
@Suite("Saved passwords", .serialized)
struct CredentialStoreTests {
    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia credentials \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// The deletions a store asked for, and those whose outcome it has been told.
    @MainActor private final class Purges { var all: [String] = [], told = 0 }

    /// One "process": the saved Macs and the credential store over a
    /// directory and a Keychain that outlive it.
    @MainActor private struct Process {
        let profiles: ProfileStore
        let credentials: CredentialStore
        let purges: Purges
    }

    private static let endpoint = ConnectionEndpoint(host: "mac.local", port: 5900)

    private func process(_ d: Directory, _ keychain: FakeKeychain, writer: FlakyWriter = FlakyWriter()) -> Process {
        let purges = Purges(), credentials = CredentialStore(keychain: keychain.access)
        let profiles = ProfileStore(directory: d.url, legacyDefaults: nil, write: writer.write,
                                    inUse: { _ in false }, ownsTrust: { _ in false },
                                    pins: ProfileStore.PinAccess(pinned: { _ in nil }, forget: { _ in }),
                                    purgeCredential: { [purges] reference in
                                        purges.all.append(reference)
                                        let gone = await credentials.purge(reference: reference)
                                        purges.told += 1
                                        return gone
                                    }, revokeResume: { _ in })
        return Process(profiles: profiles, credentials: credentials, purges: purges)
    }

    /// Waits until the store has been told the outcome of `count` deletions
    /// and has written what it then changed; false if it never was.
    private func deletions(_ count: Int, toldTo p: Process) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while p.purges.told < count, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        await p.profiles.flush()
        return p.purges.told == count
    }

    /// A saved Mac with a stored password; its profile and the password's reference.
    private func saved(_ p: Process, host: String = "mac.local") async throws -> (UUID, String) {
        let endpoint = ConnectionEndpoint(host: host, port: 5900)
        let id = try p.profiles.create(endpoint: endpoint, username: "anna").get()
        let reference = UUID().uuidString
        #expect(await p.credentials.add(SecretBytes("pw"), as: reference) == errSecSuccess)
        #expect(await p.profiles.attachCredential(reference, to: id, endpoint: endpoint, account: "anna"))
        return (id, reference)
    }

    /// What the profile file holds now.
    private func onDisk(_ d: Directory) throws -> ProfileDocument {
        try ProfileStore.decode(Data(contentsOf: d.url.appending(path: "profiles.json"))).get()
    }

    // MARK: the service, its attributes and reads

    @Test func itemsStayOnThisDeviceNeedItsPasscodeAndCarryNoMacDetails() {
        let reference = UUID().uuidString
        let attributes = KeychainAccess.attributes(for: reference)
        #expect(attributes[kSecAttrService] as? String == "it.danielebufarini.vicinia.mac-password")
        #expect(attributes[kSecAttrAccount] as? String == reference)
        #expect(attributes[kSecAttrSynchronizable] as? Bool == false)
        #expect(attributes[kSecUseDataProtectionKeychain] as? Bool == true)
        #expect(attributes[kSecAttrAccessible] as? String == kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String)
        // Only the class, service, reference, sync, keychain and accessibility: no access control that
        // would ask for anyone's presence, and no address, account or name.
        #expect(Set(attributes.keys.map { $0 as String }) == Set([kSecClass, kSecAttrService, kSecAttrAccount, kSecAttrSynchronizable,
            kSecUseDataProtectionKeychain, kSecAttrAccessible].map { $0 as String }))
        // Vicinia authenticates no one itself: it declares no use of Face ID.
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription") == nil)
    }

    @Test func everyReadOutcomeIsTyped() async throws {
        let d = Directory(), keychain = FakeKeychain()
        let p = process(d, keychain)
        let (_, reference) = try await saved(p)
        guard case .secret(let secret) = await p.credentials.read(reference) else {
            Issue.record("expected the secret"); return
        }
        #expect(secret.consume { $0 } == Array("pw".utf8))
        // A locked device and any other failure keep the item; only a missing item is absent.
        let cases: [(OSStatus, String)] = [(errSecItemNotFound, "absent"), (errSecInteractionNotAllowed, "unavailable"),
                                           (errSecAuthFailed, "unavailable"), (errSecNotAvailable, "unavailable")]
        for (status, expected) in cases {
            keychain.set { $0.copyStatus = status }
            let outcome: String = switch await p.credentials.read(reference) {
            case .secret: "secret"
            case .absent: "absent"
            case .unavailable(let s): s == status ? "unavailable" : "other"
            }
            #expect(outcome == expected, "\(status)")
        }
    }

    /// The system Keychain itself: an item is stored with the protection
    /// asked for and read back with no authentication of any kind.
    @Test func anItemRoundTripsInTheSystemKeychainWithItsProtection() async throws {
        let store = CredentialStore(keychain: .system)
        let reference = "test-\(UUID().uuidString)"
        defer { _ = KeychainAccess.system.delete(KeychainAccess.service, reference) }
        try #require(await store.add(SecretBytes("secret"), as: reference) == errSecSuccess)
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: KeychainAccess.service,
                                      kSecAttrAccount: reference, kSecUseDataProtectionKeychain: true,
                                      kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitOne]
        var found: CFTypeRef?
        try #require(SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess)
        let stored = try #require(found as? [String: Any])
        #expect(stored[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String)
        #expect(stored[kSecAttrSynchronizable as String] as? Bool != true)
        guard case .secret(let secret) = await store.read(reference) else {
            Issue.record("expected the secret"); return
        }
        #expect(secret.consume { $0 } == Array("secret".utf8))
        #expect(await store.delete(reference) == errSecSuccess)
        #expect(await store.delete(reference) == errSecItemNotFound)
        if case .absent = await store.read(reference) {} else { Issue.record("expected absent") }
    }

    // MARK: the use recorded before a password signs in

    @Test func aUseIsOnDiskBeforeThePasswordIsReadAndItsEndClearsIt() async throws {
        let d = Directory(), keychain = FakeKeychain()
        let p = process(d, keychain)
        let (id, reference) = try await saved(p)
        #expect(await p.profiles.beginCredentialUse(reference))
        #expect(try onDisk(d).credentialInUse == reference)
        #expect(keychain.state.withLock { $0.calls.contains("copy") } == false)
        #expect(await p.profiles.beginCredentialUse(reference) == false)       // one use at a time
        p.profiles.endCredentialUse("another", discard: true)                   // not the use that is open
        #expect(p.profiles.document.credentialInUse == reference)
        p.profiles.endCredentialUse(reference, discard: false)                  // accepted, or ended without a refusal
        await p.profiles.flush()
        #expect(try onDisk(d).credentialInUse == nil)
        #expect(p.profiles.savedCredential(of: id) == reference && p.purges.all.isEmpty && keychain.items[reference] != nil)
        #expect(process(d, keychain).profiles.savedCredential(of: id) == reference)
    }

    @Test func aUseThatCannotBeRecordedIsRefused() async throws {
        let d = Directory(), keychain = FakeKeychain(), writer = FlakyWriter()
        let p = process(d, keychain, writer: writer)
        let (id, reference) = try await saved(p)
        writer.fail(true)
        #expect(await p.profiles.beginCredentialUse(reference) == false)
        #expect(p.profiles.document.credentialInUse == nil && p.profiles.savedCredential(of: id) == reference)
        writer.fail(false)
        #expect(await p.profiles.beginCredentialUse(reference))
        p.profiles.endCredentialUse(reference, discard: false)
    }

    /// `itemGone`: the item is no longer there when the use ends (a read found none).
    @Test(arguments: [false, true])
    func aRefusedPasswordIsNoLongerReferredToAndIsDeletedOnceThatIsOnDisk(itemGone: Bool) async throws {
        let d = Directory(), keychain = FakeKeychain()
        let p = process(d, keychain)
        let (id, reference) = try await saved(p)
        #expect(await p.profiles.beginCredentialUse(reference))
        if itemGone { keychain.set { $0.items = [:] } }
        p.profiles.endCredentialUse(reference, discard: true)
        #expect(p.profiles.savedCredential(of: id) == nil && p.purges.all.isEmpty)   // the file may still refer to it
        #expect(p.profiles.document.credentialInUse == reference)                    // until its item is known to be gone
        #expect(await p.profiles.beginCredentialUse("another") == false)
        #expect(await deletions(1, toldTo: p))
        #expect(p.purges.all == [reference] && keychain.items.isEmpty)
        #expect(try p.profiles.document.credentialInUse == nil && onDisk(d).credentialInUse == nil)
        let restarted = process(d, keychain)
        await restarted.profiles.flush()
        #expect(restarted.profiles.profile(id)?.credentialReference == nil && restarted.purges.all.isEmpty)
        #expect(try onDisk(d).credentialInUse == nil)
    }

    /// The combined failure: every write after the refusal fails.
    @Test func aRefusalThatCannotBeWrittenStaysUnusableNowAndAfterARestart() async throws {
        let d = Directory(), keychain = FakeKeychain(), writer = FlakyWriter()
        let p = process(d, keychain, writer: writer)
        let (id, reference) = try await saved(p)
        #expect(await p.profiles.beginCredentialUse(reference))
        writer.fail(true)
        p.profiles.endCredentialUse(reference, discard: true)
        await p.profiles.flush()
        #expect(p.profiles.savedCredential(of: id) == nil)                      // in this process
        #expect(p.purges.all.isEmpty && keychain.items[reference] != nil)
        // A new process over the same file and Keychain: the use written before the read is still there.
        #expect(try onDisk(d).credentialInUse == reference && onDisk(d).profiles.first?.credentialReference == reference)
        let restarted = process(d, keychain)
        #expect(restarted.profiles.savedCredential(of: id) == nil)
        #expect(await restarted.profiles.beginCredentialUse(reference) == false)
        #expect(await deletions(1, toldTo: restarted))
        #expect(restarted.purges.all == [reference] && keychain.items.isEmpty)
        #expect(try onDisk(d).credentialInUse == nil && onDisk(d).profiles.first?.credentialReference == nil)
    }

    /// The refused password's item cannot be deleted while every write
    /// succeeds: its use stays recorded, here and on disk, through a password
    /// typed and saved in its place, and each launch tries again until the
    /// item is gone. Until then no saved password signs in.
    @Test func aRefusalWhoseDeletionFailsKeepsItsMarkerEvenWhenWritesSucceed() async throws {
        let d = Directory(), keychain = FakeKeychain()
        let p = process(d, keychain)
        let (id, reference) = try await saved(p)
        #expect(await p.profiles.beginCredentialUse(reference))
        keychain.set { $0.deleteStatus = errSecNotAvailable }
        p.profiles.endCredentialUse(reference, discard: true)
        #expect(p.profiles.savedCredential(of: id) == nil)                      // at once
        #expect(await deletions(1, toldTo: p))
        #expect(keychain.items[reference] != nil && p.profiles.document.credentialInUse == reference)
        #expect(try onDisk(d).credentialInUse == reference && onDisk(d).profiles.first?.credentialReference == nil)
        // The password is typed, accepted and saved again: the record of the refused one is untouched.
        let typed = UUID().uuidString
        #expect(await p.credentials.add(SecretBytes("new"), as: typed) == errSecSuccess)
        #expect(await p.profiles.attachCredential(typed, to: id, endpoint: Self.endpoint, account: "anna"))
        #expect(await p.profiles.beginCredentialUse(typed) == false)
        #expect(try onDisk(d).credentialInUse == reference && onDisk(d).profiles.first?.credentialReference == typed)
        // A launch tries again; while the deletion still fails, nothing changes.
        let restarted = process(d, keychain)
        #expect(await deletions(1, toldTo: restarted))
        #expect(restarted.purges.all == [reference] && keychain.items[reference] != nil)
        #expect(try onDisk(d).credentialInUse == reference && restarted.profiles.savedCredential(of: id) == typed)
        #expect(await restarted.profiles.beginCredentialUse(typed) == false)
        // Once it can be deleted, the next launch does, and only then is the record cleared.
        keychain.set { $0.deleteStatus = nil }
        let later = process(d, keychain)
        #expect(await deletions(1, toldTo: later))
        #expect(try keychain.items == [typed: Array("new".utf8)] && onDisk(d).credentialInUse == nil)
        #expect(later.profiles.savedCredential(of: id) == typed)
        #expect(await later.profiles.beginCredentialUse(typed))
        later.profiles.endCredentialUse(typed, discard: false)
    }

    /// The process ends after the use was written and before the Mac's answer was.
    @Test func aProcessEndingDuringAUseNeverUsesThatPasswordAgain() async throws {
        let d = Directory(), keychain = FakeKeychain()
        var p: Process? = process(d, keychain)
        let (id, reference) = try await saved(p!)
        #expect(await p!.profiles.beginCredentialUse(reference))
        p = nil                                                                 // terminated
        let restarted = process(d, keychain)
        #expect(restarted.profiles.savedCredential(of: id) == nil)
        #expect(await deletions(1, toldTo: restarted))
        #expect(restarted.purges.all == [reference] && keychain.items.isEmpty)
        // The Mac, its settings and its identity association are kept.
        #expect(restarted.profiles.profile(id)?.endpoint == Self.endpoint && restarted.profiles.profile(id)?.username == "anna")
        let again = process(d, keychain)
        await again.profiles.flush()
        #expect(again.purges.all.isEmpty && again.profiles.document.credentialInUse == nil)
    }

    @Test func anAnswerForAPasswordReplacedMeanwhileLeavesTheNewOneAlone() async throws {
        let d = Directory(), keychain = FakeKeychain()
        let p = process(d, keychain)
        let (id, old) = try await saved(p)
        #expect(await p.profiles.beginCredentialUse(old))
        #expect(await p.profiles.attachCredential("replacement", to: id, endpoint: Self.endpoint, account: "anna"))
        p.profiles.endCredentialUse(old, discard: true)
        #expect(await deletions(2, toldTo: p))                              // as replaced, and as refused
        #expect(p.profiles.savedCredential(of: id) == "replacement" && Set(p.purges.all) == [old])
        #expect(try keychain.items.isEmpty && onDisk(d).credentialInUse == nil)
    }

    @Test func savedMacsThatCannotBeWrittenNeverUseASavedPassword() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 99}"#.utf8).write(to: d.url.appending(path: "profiles.json"))
        let p = process(d, FakeKeychain())
        #expect(p.profiles.isReadOnly)
        #expect(await p.profiles.beginCredentialUse("any") == false)
    }

    // MARK: saved Macs' references

    @Test func aReferenceSharedByTwoProfilesIsUsableByNeither() async throws {
        let d = Directory()
        try FileManager.default.createDirectory(at: d.url, withIntermediateDirectories: true)
        func profile(_ host: String, _ reference: String?) -> ConnectionProfile {
            ConnectionProfile(id: UUID(), name: nil, endpoint: ConnectionEndpoint(host: host, port: 5900), username: "anna",
                              credentialReference: reference, hostTrustIdentifier: nil, lastSuccessfulConnection: nil,
                              preferences: ProfilePreferences(), created: Date(timeIntervalSince1970: 0))
        }
        let a = profile("a.local", "shared"), b = profile("b.local", "shared"), c = profile("c.local", "own")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(ProfileDocument(profiles: [a, b, c], migratedLegacyDefaults: true)).write(to: d.url.appending(path: "profiles.json"))
        let store = process(d, FakeKeychain()).profiles
        #expect(store.loadIssue == nil && store.document.profiles.count == 3)
        #expect(store.savedCredential(of: a.id) == nil && store.savedCredential(of: b.id) == nil)
        #expect(store.savedCredential(of: c.id) == "own")
    }

    @Test func anAddressOrAccountChangeDropsThePasswordAndDeletesItOnlyOnceOnDisk() async throws {
        let d = Directory(), keychain = FakeKeychain(), writer = FlakyWriter()
        let p = process(d, keychain, writer: writer)
        let (id, reference) = try await saved(p)
        // A rename, preferences, or an edit to the same address and account keep it.
        #expect((try? p.profiles.rename(id, to: "Studio").get()) != nil)
        #expect((try? p.profiles.setPreferences(id, ProfilePreferences(audio: AudioPreference(enabled: false))).get()) != nil)
        #expect((try? p.profiles.edit(id, endpoint: Self.endpoint, username: "anna").get()) != nil)
        await p.profiles.flush()
        #expect(p.profiles.savedCredential(of: id) == reference && p.purges.all.isEmpty)
        // Another account: the reference leaves in the same change; the item is deleted only once that is on disk.
        writer.fail(true)
        #expect((try? p.profiles.edit(id, endpoint: Self.endpoint, username: "bob").get()) != nil)
        await p.profiles.flush()
        #expect(p.profiles.profile(id)?.credentialReference == nil && p.purges.all.isEmpty)   // the file may still refer to it
        writer.fail(false)
        #expect((try? p.profiles.rename(id, to: "Studio 2").get()) != nil)
        await p.profiles.flush()
        #expect(p.purges.all == [reference])
    }

    @Test func attachingRefusesARetargetedProfileAndRevertsWhenTheWriteFails() async throws {
        let d = Directory(), keychain = FakeKeychain(), writer = FlakyWriter()
        let p = process(d, keychain, writer: writer)
        let (id, reference) = try await saved(p)
        #expect(await p.profiles.attachCredential("other", to: id, endpoint: Self.endpoint, account: "bob") == false)
        #expect(await p.profiles.attachCredential("other", to: id, endpoint: ConnectionEndpoint(host: "x.local", port: 5900),
                                                  account: "anna") == false)
        writer.fail(true)
        #expect(await p.profiles.attachCredential("newer", to: id, endpoint: Self.endpoint, account: "anna") == false)
        #expect(p.profiles.savedCredential(of: id) == reference)            // the previous one stays
        writer.fail(false)
        await p.profiles.flush()
        #expect(p.purges.all.isEmpty)
        // A replacement deletes the previous item once the change is on disk.
        #expect(await p.profiles.attachCredential("newest", to: id, endpoint: Self.endpoint, account: "anna"))
        #expect(await deletions(1, toldTo: p))
        #expect(p.purges.all == [reference] && keychain.items.isEmpty)
    }

    @Test func removingAProfileOrForgettingItsPasswordDeletesTheItemOnceOnDisk() async throws {
        let d = Directory(), keychain = FakeKeychain(), writer = FlakyWriter()
        let p = process(d, keychain, writer: writer)
        let (a, ra) = try await saved(p, host: "a.local")
        let (b, rb) = try await saved(p, host: "b.local")
        writer.fail(true)
        #expect(await p.profiles.forgetCredential(of: a) == .notSaved)
        #expect(p.purges.all.isEmpty && p.profiles.profile(a)?.credentialReference == nil)
        writer.fail(false)
        let confirmation = try #require(try? p.profiles.removal(of: b).get())
        #expect((try? await p.profiles.remove(confirmation).get()) != nil)
        #expect(await deletions(2, toldTo: p))
        #expect(Set(p.purges.all) == [ra, rb] && keychain.items.isEmpty)      // both written now
    }
}
