// Vicinia tests — saving a password the person typed. Off by default; only
// for a Mac that is saved or will be, while saved Macs can be written. The
// copy to save is never stored before the session's first desktop, and is
// wiped by whatever ends that session first: a Close, a failure, the
// background, an edit of the Mac. It is stored once, and attached only while
// the session and the Mac are still as they were; a write that completes
// after one of them changed is deleted again, exactly the item written. A
// password that cannot be stored leaves the connection and the Mac as they
// are. A new Mac is saved with its password in one change, or without it
// when the password is not saved.
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
import UIKit
@testable import Vicinia

@MainActor
@Suite("Saving a typed password", .serialized)
struct PasswordSavingTests {
    private static let pinHost = "127.0.0.72"
    private static let endpoint = ConnectionEndpoint(host: "mac.local", port: 5900)
    private let rigs = SessionControlTests()

    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia saving \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    @MainActor private final class Flag { var value: Bool; init(_ value: Bool) { self.value = value } }

    /// Profile document writes, counted.
    private final class Writes: Sendable {
        let count = Mutex(0)
        var write: @Sendable (Data, URL) throws -> Void {
            { [self] data, url in
                count.withLock { $0 += 1 }
                try data.write(to: url, options: .atomic)
            }
        }
    }

    @MainActor private struct World {
        let directory: Directory
        let credentials: CredentialStore
        let profiles: ProfileStore
        let slot: LiveSessionSlot
        let keychain: FakeKeychain
        let writes: Writes
    }

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func world() -> World {
        let d = Directory(), keychain = FakeKeychain(), writes = Writes()
        let slot = LiveSessionSlot(), credentials = CredentialStore(keychain: keychain.access)
        let profiles = ProfileStore(directory: d.url.appending(path: "Profiles"), legacyDefaults: nil, write: writes.write,
                                    inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) },
                                    purgeCredential: { await credentials.purge(reference: $0) },
                                    revokeResume: { slot.revokeResume(profile: $0) })
        return World(directory: d, credentials: credentials, profiles: profiles, slot: slot, keychain: keychain, writes: writes)
    }

    private func saveMac(_ w: World) throws -> UUID {
        try w.profiles.create(endpoint: Self.endpoint, username: "anna").get()
    }

    private func pending(_ w: World, _ binding: ProfileBinding, _ password: String = "pw") -> PendingCredentialSave {
        PendingCredentialSave(SecretBytes(password), binding: binding, credentials: w.credentials)
    }

    private func adds(_ keychain: FakeKeychain) -> Int { keychain.state.withLock { $0.calls.filter { $0 == "add" }.count } }

    // MARK: stored once, while everything still holds

    enum Interference: String, CaseIterable, Sendable { case none, sessionEnded, macEdited, macRemoved }

    /// The write starts only while the session holds; if anything changed by
    /// the time it completes, exactly the item written is deleted again and
    /// nothing refers to it.
    @Test(arguments: Interference.allCases)
    func aSaveIsAttachedOnlyWhileEverythingStillHolds(_ interference: Interference) async throws {
        let w = world()
        let id = try saveMac(w)
        let save = pending(w, try #require(w.profiles.binding(for: id)))
        #expect(!save.isWiped)
        let session = Flag(true)
        w.keychain.set { $0.parkAdds = true }
        let writing = Task { await save.save { session.value } }
        try #require(await w.keychain.waitForParkedAdd())
        #expect(save.isWiped)
        switch interference {
        case .none: break
        case .sessionEnded: session.value = false
        case .macEdited:
            #expect((try? w.profiles.edit(id, endpoint: ConnectionEndpoint(host: "other.local", port: 5900),
                                          username: "anna").get()) != nil)
        case .macRemoved:
            _ = await w.profiles.remove(try w.profiles.removal(of: id).get())
        }
        w.keychain.releaseParkedAdd()
        let outcome = await writing.value
        if interference == .none {
            guard case .saved(let reference) = outcome else { Issue.record("not saved: \(outcome)"); return }
            #expect(w.keychain.items[reference] == Array("pw".utf8))
            #expect(w.profiles.profile(id)?.credentialReference == reference && w.keychain.total == 1)
        } else {
            guard case .withdrawn(let reference, let status) = outcome else { Issue.record("not withdrawn: \(outcome)"); return }
            #expect(status == errSecSuccess && w.keychain.total == 0)
            #expect(w.keychain.state.withLock { $0.deletions } == ["\(KeychainAccess.service) \(reference)"])
            #expect(w.profiles.profile(id)?.credentialReference == nil)
        }
    }

    /// Wiped, or with the session over before the write: nothing is written
    /// or attached. A password the Keychain will not store as required (no
    /// device passcode, for one) is not stored at all, and the Mac stays as
    /// it is saved, to be connected to with a typed password.
    @Test func nothingIsWrittenOnceTheCopyIsWipedTheSessionEndedOrItCannotBeStored() async throws {
        let w = world()
        let id = try saveMac(w)
        let binding = try #require(w.profiles.binding(for: id))
        let wiped = pending(w, binding)
        wiped.wipe()
        #expect(await wiped.save { true } == .notSaved)
        let ended = pending(w, binding)
        #expect(await ended.save { false } == .notSaved && ended.isWiped)
        #expect(adds(w.keychain) == 0)
        w.keychain.set { $0.addStatus = errSecNotAvailable }
        let refused = pending(w, binding)
        #expect(await refused.save { true } == .notSaved && refused.isWiped)
        #expect(adds(w.keychain) == 1 && w.keychain.total == 0 && w.profiles.profile(id)?.credentialReference == nil)
        #expect(w.profiles.profile(id)?.endpoint == Self.endpoint)
    }

    // MARK: a new Mac

    /// A new Mac whose password is saved is written once, with it; the
    /// access and its identity association are recorded in the same change.
    @Test func aNewMacIsSavedWithItsPasswordInOneChange() async throws {
        let w = world()
        let binding = w.profiles.binding(host: "new.local", username: "anna", name: "New")
        #expect(binding.isNew && w.profiles.document.profiles.isEmpty)
        await w.profiles.flush()                        // the store's own first write is not this change's
        let before = w.writes.count.withLock { $0 }
        #expect(await binding.attachCredential("ref-1"))
        #expect(w.writes.count.withLock { $0 } == before + 1)
        let saved = try #require(w.profiles.profile(binding.profileID))
        #expect(saved.credentialReference == "ref-1" && saved.name == "New" && saved.lastSuccessfulConnection != nil)
        #expect(saved.hostTrustIdentifier == HostTrust.identifier(for: ConnectionEndpoint(host: "new.local", port: 5900)))
        let reread = ProfileStore(directory: w.directory.url.appending(path: "Profiles"), legacyDefaults: nil,
                                  inUse: { _ in false }, ownsTrust: { _ in false }, purgeCredential: { _ in true },
                                  revokeResume: { _ in })
        #expect(reread.profile(binding.profileID)?.credentialReference == "ref-1")
        #expect(w.profiles.document.profiles.filter { $0.id == binding.profileID }.count == 1)
        // Never beside an identical Mac saved meanwhile.
        let other = w.profiles.binding(host: "twin.local", username: "anna")
        _ = try w.profiles.create(endpoint: ConnectionEndpoint(host: "twin.local", port: 5900), username: "anna").get()
        #expect(await other.attachCredential("ref-3") == false)
        #expect(!w.profiles.document.profiles.contains { $0.credentialReference == "ref-3" })
    }

    // MARK: a session's copy

    enum Ending: String, CaseIterable, Sendable { case closed, macHangsUp, background, macEdited }

    /// Before the first desktop nothing is written; whatever ends the session
    /// or changes its Mac first wipes the copy at once.
    @Test(arguments: Ending.allCases)
    func theCopyIsWipedByWhateverEndsTheSessionBeforeItsFirstDesktop(_ ending: Ending) async throws {
        let w = world()
        let id = try saveMac(w)
        let binding = try #require(w.profiles.binding(for: id))
        let save = pending(w, binding)
        try await rigs.withController(presentingFirstDesktop: false, pinHost: Self.pinHost, profile: binding,
                                      pendingSave: save) { rig in
            let c = rig.controller
            #expect(!save.isWiped && adds(w.keychain) == 0)
            switch ending {
            case .closed: c.stop()
            case .macHangsUp:
                await rig.peer.hangUp()
                try #require(await eventually { c.phase == .failed })
            case .background: c.sceneObserved(.didEnterBackground)
            case .macEdited: c.slot.revokeResume(profile: id)       // as the profile store reports an edit
            }
            #expect(save.isWiped)
            #expect(adds(w.keychain) == 0 && c.passwordSave == nil)
        }
        #expect(adds(w.keychain) == 0 && w.profiles.profile(id)?.credentialReference == nil)
    }

    enum Session: String, CaseIterable, Sendable { case savedMac, newMac, newMacWriteFails, closedWhileWriting }

    /// At the first desktop the password is stored and attached; a new Mac is
    /// then saved once, with it (or without it when it could not be stored);
    /// a session closed while the write is under way has it deleted again.
    @Test(arguments: Session.allCases)
    func theFirstDesktopSavesThePassword(_ kind: Session) async throws {
        let w = world()
        let binding: ProfileBinding
        switch kind {
        case .savedMac, .closedWhileWriting:
            binding = try #require(w.profiles.binding(for: try saveMac(w)))
        case .newMac, .newMacWriteFails:
            binding = w.profiles.binding(host: Self.pinHost, username: "tester", name: "New")
        }
        if kind == .newMacWriteFails { w.keychain.set { $0.addStatus = errSecNotAvailable } }
        if kind == .closedWhileWriting { w.keychain.set { $0.parkAdds = true } }
        await w.profiles.flush()
        let before = w.writes.count.withLock { $0 }
        let save = pending(w, binding, "correct horse")
        try await rigs.withController(pinHost: Self.pinHost, profile: binding, pendingSave: save) { rig in
            let c = rig.controller
            if kind == .closedWhileWriting {
                try #require(await w.keychain.waitForParkedAdd())
                c.stop()
                w.keychain.releaseParkedAdd()
            }
            try #require(await eventually { c.passwordSave != nil })
            #expect(save.isWiped)
            let profile = w.profiles.profile(binding.profileID)
            switch (kind, c.passwordSave) {
            case (.savedMac, .saved(let reference)?), (.newMac, .saved(let reference)?):
                #expect(w.keychain.items[reference] == Array("correct horse".utf8))
                #expect(profile?.credentialReference == reference)
            case (.newMacWriteFails, .notSaved?):
                // The session goes on, and the Mac is saved without a password.
                #expect(profile != nil && profile?.credentialReference == nil && w.keychain.total == 0)
                #expect(c.phase == .streaming && !c.hasEnded)
            case (.closedWhileWriting, .withdrawn(_, let status)?):
                #expect(status == errSecSuccess && w.keychain.total == 0 && profile?.credentialReference == nil)
            default:
                Issue.record("\(kind): \(String(describing: c.passwordSave))")
            }
            await w.profiles.flush()
            if kind == .newMac { #expect(w.writes.count.withLock { $0 } == before + 1) }
        }
    }

    // MARK: the sheet's choices

    /// The copy is kept only for a Mac that is saved or will be, while saved
    /// Macs can be written; anything that refuses the connection wipes both
    /// copies.
    @Test func theCopyIsKeptOnlyForAMacThatIsOrWillBeSaved() async throws {
        let w = world()
        let id = try saveMac(w)
        let profile = try #require(w.profiles.profile(id))
        func connection(_ target: ConnectTarget, save: Bool) -> PendingConnection {
            PendingConnection(target: target, account: "anna", password: SecretBytes("pw"), save: save,
                              savePassword: SecretBytes("pw"))
        }
        let unsaved = ConnectTarget.unsaved(ConnectionEndpoint(host: "new.local", port: 5900), name: nil, account: "anna")
        let notSaving = connection(unsaved, save: false)
        #expect(RootView.passwordSave(for: notSaving, binding: w.profiles.unsavedBinding(), store: w.profiles,
                                      credentials: w.credentials) == nil)
        #expect(notSaving.savePassword?.consume { _ in true } == nil)
        let saving = connection(unsaved, save: true)
        let kept = try #require(RootView.passwordSave(
            for: saving, binding: w.profiles.binding(host: "new.local", username: "anna"), store: w.profiles,
            credentials: w.credentials))
        #expect(!kept.isWiped)
        kept.wipe()
        let target = ConnectTarget.saved(profile, pins: .init(pinned: { _ in nil }, forget: { _ in }))
        let held = connection(target, save: false)
        let handoff = CredentialHandoff()
        handoff.hold(held)
        handoff.abandon()
        #expect(held.password.consume { _ in true } == nil && held.savePassword?.consume { _ in true } == nil)
        let refused = connection(target, save: false)
        _ = try w.profiles.edit(id, endpoint: ConnectionEndpoint(host: "other.local", port: 5900), username: "anna").get()
        guard case .refused = RootView.admit(refused, in: nil, store: w.profiles, slot: w.slot) else {
            Issue.record("admitted a changed Mac")
            return
        }
        #expect(refused.password.consume { _ in true } == nil && refused.savePassword?.consume { _ in true } == nil)
    }

    /// A password saved for a Mac saved without an account is saved for the account typed, with a
    /// saved Mac of its own, so it is used the next time; the Mac without an account is unchanged.
    @Test func aPasswordSavedForAMacSavedWithoutAnAccountBelongsToTheAccountTyped() async throws {
        let w = world()
        let accountless = try w.profiles.create(endpoint: Self.endpoint, username: nil).get()
        let profile = try #require(w.profiles.profile(accountless))
        let pins = ProfileStore.PinAccess(pinned: { _ in nil }, forget: { _ in })
        let connection = PendingConnection(target: ConnectTarget.saved(profile, pins: pins), account: "anna",
                                           password: SecretBytes("pw"), save: false, savePassword: SecretBytes("pw"))
        let binding = RootView.binding(for: connection, endpoint: Self.endpoint, in: w.profiles)
        #expect(binding.profileID != accountless && binding.isNew)
        let save = try #require(RootView.passwordSave(for: connection, binding: binding, store: w.profiles,
                                                      credentials: w.credentials))
        binding.recordSuccessfulConnection()                                      // the first desktop
        guard case .saved = await save.save(session: { true }) else {
            Issue.record("not saved")
            return
        }
        let saved = try #require(w.profiles.profile(binding.profileID))
        #expect(saved.username == "anna" && saved.endpoint == Self.endpoint && w.profiles.savedCredential(of: saved.id) != nil)
        guard case .saved(_, _, let account?) = ConnectTarget.saved(saved, pins: pins).destination else {
            Issue.record("not usable: no account")
            return
        }
        #expect(account == "anna" && w.keychain.items.count == 1)
        #expect(w.profiles.profile(accountless)?.username == nil && w.profiles.savedCredential(of: accountless) == nil)
        connection.password.wipe()
    }

    /// One Mac's saved password is forgotten, as the person asked from its menu or editor; what is
    /// told says what happened: forgotten only once its item is gone, the change written or not.
    @Test func oneMacsSavedPasswordIsForgottenAsAsked() async throws {
        let w = world()
        let id = try saveMac(w)
        func reread() -> ProfileStore {
            ProfileStore(directory: w.directory.url.appending(path: "Profiles"), legacyDefaults: nil,
                         inUse: { _ in false }, ownsTrust: { _ in false }, purgeCredential: { _ in true }, revokeResume: { _ in })
        }
        // Deleted, or no longer there (the second time): told forgotten, with the item gone.
        for stored in [true, false] {
            if stored { #expect(await w.credentials.add(SecretBytes("pw"), as: "saved") == errSecSuccess) }
            #expect(await w.profiles.attachCredential("saved", to: id, endpoint: Self.endpoint, account: "anna"))
            let told = await RootView.forgetSavedPassword(of: id, name: "Studio", in: w.profiles)
            #expect(told == RootView.forgetPasswordNotice(.forgotten, name: "Studio") && told?.contains("was forgotten") == true)
            #expect(w.profiles.savedCredential(of: id) == nil && w.keychain.items.isEmpty)
            #expect(reread().profile(id)?.credentialReference == nil)
        }
        #expect(await RootView.forgetSavedPassword(of: id, name: "Studio", in: w.profiles) == nil)  // nothing left
        // The item cannot be deleted: Vicinia stops using the password, on disk too, and never says it was forgotten.
        #expect(await w.credentials.add(SecretBytes("pw"), as: "kept") == errSecSuccess)
        #expect(await w.profiles.attachCredential("kept", to: id, endpoint: Self.endpoint, account: "anna"))
        w.keychain.set { $0.deleteStatus = errSecNotAvailable }
        let kept = await RootView.forgetSavedPassword(of: id, name: "Studio", in: w.profiles)
        #expect(kept == RootView.forgetPasswordNotice(.notDeleted, name: "Studio") && kept?.contains("was forgotten") == false)
        #expect(w.profiles.savedCredential(of: id) == nil && w.keychain.items["kept"] != nil)
        #expect(reread().profile(id)?.credentialReference == nil)
        // The change cannot be written: told so, never that it was forgotten.
        let d = Directory(), writer = FlakyWriter()
        let failing = ProfileStore(directory: d.url, legacyDefaults: nil, write: writer.write, inUse: { _ in false },
                                   ownsTrust: { _ in false }, purgeCredential: { _ in true }, revokeResume: { _ in })
        let other = try failing.create(endpoint: Self.endpoint, username: "anna").get()
        #expect(await failing.attachCredential("other", to: other, endpoint: Self.endpoint, account: "anna"))
        writer.fail(true)
        let unsaved = await RootView.forgetSavedPassword(of: other, name: "Studio", in: failing)
        #expect(unsaved == RootView.forgetPasswordNotice(.notSaved, name: "Studio"))
        #expect(unsaved?.contains("was forgotten") == false && failing.savedCredential(of: other) == nil)
    }
}
