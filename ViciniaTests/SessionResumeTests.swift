// Vicinia tests — a session that loses its window. An established session
// ends in order when its scene goes to the background: bounded background
// time begins, one intent to reconnect is recorded before the teardown, held
// input is released over the trusted channel, and the single session is free
// only once the teardown completed. When that time runs out the connection is
// cut at once with no release, and the session stays owned until its media
// cleanup completed, so a successor waits. Before its first desktop it is
// cancelled with no intent. The intent lives in memory only, is revoked by
// Close, a new session, a change to its Mac and its scene's disconnection,
// and is taken once, only while its window can connect. A saved password is
// reserved for before it is read, recorded on disk before use, read off the
// main actor and checked again in the turn that hands it to the session,
// which answers for it once. A successor replaces an ended session's view in
// place without stopping itself. Each attempt of a reconnection is admitted
// the same way, afresh; its window going out of use during one ends the
// reconnection leaving one intent, and asking for a password ends it. A
// connection requested in another window brings the session's window forward.
// SPDX-License-Identifier: MIT

import Foundation
import Security
import Synchronization
import Testing
import UIKit
@testable import Vicinia

/// Scripted background execution time: begun and ended explicitly, expired on demand.
@MainActor final class FakeBackgroundTime {
    private(set) var begun = 0
    private(set) var ended: [UIBackgroundTaskIdentifier] = []
    private var expiry: (@MainActor @Sendable () -> Void)?

    var time: BackgroundTime {
        // Weak: a teardown may complete after the test that scripted it.
        BackgroundTime(begin: { [weak self] expired in
            guard let self else { return .invalid }
            begun += 1
            expiry = expired
            return UIBackgroundTaskIdentifier(rawValue: 100 + begun)
        }, end: { [weak self] in self?.ended.append($0) })
    }

    /// The system ends the background time now.
    func expire() {
        let expiry = expiry
        self.expiry = nil
        expiry?()
    }
}

@MainActor
@Suite("A session that loses its window", .serialized)
struct SessionResumeTests {
    private static let pinHost = "127.0.0.76"
    private let rigs = SessionControlTests()

    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia resume \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    @MainActor private final class Flag { var value: Bool; init(_ value: Bool) { self.value = value } }
    @MainActor private final class Presented { var sources: [SessionSource] = [] }
    @MainActor private final class Answers { var values: [SavedCredentialUse.Resolution] = [] }

    /// The Mac identity saved for every endpoint, changeable.
    private final class Pins: Sendable {
        let fingerprint = Mutex<String?>("aa")
        var access: ProfileStore.PinAccess {
            ProfileStore.PinAccess(pinned: { [self] _ in fingerprint.withLock { $0 } }, forget: { _ in })
        }
    }

    @MainActor private struct World {
        let credentials: CredentialStore
        let profiles: ProfileStore
        let slot: LiveSessionSlot
        let keychain: FakeKeychain
        let pins: Pins
    }

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    /// Stores and a slot of their own.
    private func world(_ d: Directory) -> World {
        let keychain = FakeKeychain(), pins = Pins()
        let credentials = CredentialStore(keychain: keychain.access)
        let slot = LiveSessionSlot()
        let profiles = ProfileStore(directory: d.url.appending(path: "Profiles"), legacyDefaults: nil,
                                    inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) }, pins: pins.access,
                                    purgeCredential: { await credentials.purge(reference: $0) },
                                    revokeResume: { slot.revokeResume(profile: $0) })
        return World(credentials: credentials, profiles: profiles, slot: slot, keychain: keychain, pins: pins)
    }

    private static let endpoint = ConnectionEndpoint(host: "mac.local", port: 5900)

    /// A saved Mac for "anna", with a saved password unless `password` is false.
    private func saveMac(_ w: World, password: Bool = true) async throws -> (UUID, String?) {
        let id = try w.profiles.create(endpoint: Self.endpoint, username: "anna").get()
        guard password else { return (id, nil) }
        let reference = UUID().uuidString
        w.keychain.set { $0.items[KeychainAccess.service, default: [:]][reference] = Array("pw".utf8) }
        try #require(await w.profiles.attachCredential(reference, to: id, endpoint: Self.endpoint, account: "anna"))
        return (id, reference)
    }

    private func intent(_ id: UUID, scene: String = "S") -> LiveSessionSlot.ResumeIntent {
        LiveSessionSlot.ResumeIntent(scene: scene, profileID: id, endpoint: Self.endpoint, account: "anna",
                                     identity: .saved(fingerprint: "aa"))
    }

    private func resumption(_ w: World, scene: String = "S", canConnect: Bool = true) -> RootView.Resumption? {
        RootView.resumption(scene: scene, canConnect: canConnect, store: w.profiles, slot: w.slot, pins: w.pins.access)
    }

    private func makeWindow() throws -> UIWindow {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        return window
    }

    private func connect(_ w: World, _ id: UUID, in window: UIWindow, canConnect: Flag = Flag(true),
                         presented: Presented, run: RetryRun? = nil,
                         onRejected: @escaping @MainActor @Sendable () -> Void = {}) async throws -> RootView.SavedConnection {
        let target = ConnectTarget.saved(try #require(w.profiles.profile(id)), pins: w.pins.access)
        return await RootView.connectSaved(target, in: window, store: w.profiles, credentials: w.credentials,
                                           slot: w.slot, pins: w.pins.access, run: run, canConnect: { canConnect.value },
                                           onExit: { _ in }, onRejected: onRejected,
                                           present: { presented.sources.append($0); return true })
    }

    private func reads(_ keychain: FakeKeychain) -> Int { keychain.state.withLock { $0.calls.filter { $0 == "copy" }.count } }

    /// Keys pressed on the Mac and not released.
    private func held(_ keys: [FakeControlPeer.KeyEvent]) -> Set<UInt32> {
        var held: Set<UInt32> = []
        for key in keys { if key.down { held.insert(key.key) } else { held.remove(key.key) } }
        return held
    }

    private func savedProfile(_ d: Directory) throws -> (ProfileStore, UUID) {
        let store = ProfileStore(directory: d.url.appending(path: "Profiles"), legacyDefaults: nil,
                                 inUse: { _ in false }, ownsTrust: { _ in false }, purgeCredential: { _ in true }, revokeResume: { _ in })
        let id = try store.create(endpoint: ConnectionEndpoint(host: Self.pinHost, port: ConnectionEndpoint.defaultPort),
                                  username: "tester").get()
        return (store, id)
    }

    // MARK: the background ends an established session

    /// The intent is recorded before the teardown begins; held keys and a
    /// locked modifier are released over the trusted channel; the session is
    /// free only once the teardown completed, and the background time ends
    /// then, once. Transient inactivity ends nothing, more background or lock
    /// signals change nothing, and Close revokes the intent.
    @Test func anEstablishedSessionEndsInOrderInTheBackgroundAndLeavesOneIntent() async throws {
        let d = Directory(), background = FakeBackgroundTime()
        let (store, id) = try savedProfile(d)
        try await rigs.withController(pinHost: Self.pinHost, profile: store.binding(for: id),
                                      backgroundTime: background.time) { rig in
            let c = rig.controller, slot = c.slot, view = rig.view
            view.onInput?(.key(0x61, true))
            view.lockModifier(.command)
            let press = view.beginKeyRepeat(0xff51)
            await c.inputTask?.value
            try #require(await eventually { held(await rig.peer.keyEvents(from: rig.base)) == [0xffeb, 0x61] })
            var intentAtTeardown: [Bool] = []
            slot.onOwnershipChange = { intentAtTeardown.append(slot.resumeIntent != nil) }
            c.sceneObserved(.willDeactivate)
            #expect(slot.resumeIntent == nil && background.begun == 0 && !c.hasEnded)
            c.sceneObserved(.didEnterBackground)
            let intent = try #require(slot.resumeIntent)
            #expect(intent.profileID == id && intent.account == "tester" && intent.scene == nil)
            #expect(intent.endpoint == ConnectionEndpoint(host: Self.pinHost, port: ConnectionEndpoint.defaultPort))
            #expect(intentAtTeardown.first == true)
            #expect(background.begun == 1 && slot.isTearingDown && !slot.isLive)
            #expect(c.lifetime?.ended == true && c.lifetime?.lastRevocation == .background)
            #expect(c.hasEnded && c.resumePending && !c.inputReady)
            c.sceneObserved(.didEnterBackground)
            c.sceneObserved(.protectedDataWillBecomeUnavailable)
            #expect(background.begun == 1 && slot.resumeIntent?.id == intent.id)
            #expect(await eventually { !slot.isTearingDown })
            #expect(await eventually { await rig.peer.closed })
            #expect(background.ended == [UIBackgroundTaskIdentifier(rawValue: 101)])
            let keys = await rig.peer.keyEvents(from: rig.base)
            #expect(held(keys).isEmpty && keys.contains(.init(key: 0xffeb, down: false)))
            #expect(c.terminalTitle == "Session paused")
            view.endKeyRepeat(press)
            c.stop()
            #expect(slot.resumeIntent == nil && !c.resumePending && c.terminalTitle == "Session ended")
        }
    }

    /// A Mac the person chose not to save leaves no intent: its session ends in the background shown as
    /// ended, not paused.
    @Test func aMacNotSavedLeavesNoIntentInTheBackground() async throws {
        let d = Directory(), background = FakeBackgroundTime()
        let (store, _) = try savedProfile(d)
        try await rigs.withController(pinHost: Self.pinHost, profile: store.unsavedBinding(), backgroundTime: background.time) { rig in
            let c = rig.controller, slot = c.slot
            c.sceneObserved(.didEnterBackground)
            #expect(c.hasEnded && background.begun == 1 && slot.resumeIntent == nil && !c.resumePending)
            #expect(await eventually { !slot.isTearingDown })
            #expect(c.terminalTitle == "Session ended")
        }
    }

    /// Out of background time while the trusted release is still waiting to
    /// be written: the connection is cut at once and the release never
    /// reaches the Mac; the expiry ends the background time but releases
    /// nothing, and the session is free only once its teardown completed.
    @Test func outOfBackgroundTimeTheTeardownFailsClosedAndTheSessionStaysOwnedUntilItCompletes() async throws {
        let background = FakeBackgroundTime()
        try await rigs.withController(pinHost: Self.pinHost, backgroundTime: background.time) { rig in
            let c = rig.controller, slot = c.slot
            rig.view.onInput?(.key(0x61, true))
            try #require(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)] })
            rig.gate.close()
            c.sceneObserved(.didEnterBackground)
            try #require(await eventually { rig.gate.waiting > 0 })     // the release is parked at the writer
            background.expire()
            #expect(slot.isTearingDown && !slot.isLive)
            #expect(background.ended.count == 1)
            #expect(await eventually { await rig.peer.closed })         // cut at once
            #expect(slot.isTearingDown)
            rig.gate.open()
            #expect(await eventually { !slot.isTearingDown })
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)])
            background.expire()
            #expect(background.ended.count == 1)
        }
    }

    /// A teardown whose media cleanup outlasts the background time: after the
    /// expiry the connection is cut, yet the session stays owned, and a
    /// successor's wait ends only once that cleanup completed.
    @Test func aSuccessorWaitsForAPredecessorWhoseMediaCleanupOutlastsBackgroundTime() async throws {
        let background = FakeBackgroundTime()
        try await rigs.withController(pinHost: Self.pinHost, backgroundTime: background.time) { rig in
            let c = rig.controller, slot = c.slot
            rig.view.onInput?(.key(0x61, true))
            try #require(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)] })
            let entered = DispatchSemaphore(value: 0), parked = DispatchSemaphore(value: 0)
            rig.session.pipeline.queue.async {
                entered.signal()
                _ = parked.wait(timeout: .now() + 10)
            }
            let started = await withCheckedContinuation { c in
                DispatchQueue.global().async { c.resume(returning: entered.wait(timeout: .now() + 5) == .success) }
            }
            try #require(started)
            c.sceneObserved(.didEnterBackground)
            // The release went out over the trusted channel; the teardown then waits on media.
            try #require(await eventually { held(await rig.peer.keyEvents(from: rig.base)).isEmpty })
            background.expire()
            #expect(await eventually { await rig.peer.closed })
            let successor = try #require(slot.claim())
            let waited = Flag(false)
            let wait = Task { @MainActor in
                let done = await slot.awaitPredecessors()
                waited.value = true
                return done
            }
            try await Task.sleep(for: .milliseconds(300))
            #expect(slot.isTearingDown && !waited.value)
            parked.signal()
            #expect(await wait.value)
            #expect(!slot.isTearingDown && background.ended.count == 1)
            slot.finish(successor)
        }
    }

    /// Before its first desktop the attempt is cancelled like Cancel: no
    /// intent, no background time.
    @Test func theBackgroundCancelsAConnectionStillUnderWayWithNoIntent() async throws {
        let d = Directory(), background = FakeBackgroundTime()
        let (store, id) = try savedProfile(d)
        try await rigs.withController(presentingFirstDesktop: false, pinHost: Self.pinHost, profile: store.binding(for: id),
                                      backgroundTime: background.time) { rig in
            let c = rig.controller, slot = c.slot
            c.sceneObserved(.didEnterBackground)
            #expect(slot.resumeIntent == nil && !c.resumePending && background.begun == 0)
            #expect(c.hasEnded && c.lifetime?.lastRevocation == .voluntaryClose)
            #expect(await eventually { !slot.isTearingDown && !slot.isLive })
        }
    }

    // MARK: the successor's view

    /// A session view still in use is never replaced; an ended one is
    /// replaced in place, and the old content's disappearance stops only the
    /// old controller, never its successor.
    @Test func aSuccessorReplacesAnEndedSessionViewWithoutStoppingItself() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 700)
        let old = SessionController()
        let host = SessionHostingController(rootView: SessionView(source: SessionSource(id: "ended", clipURL: nil),
                                                                  controller: old, onClose: {}))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        #expect(!SessionPresenter.present(SessionSource(id: "successor", clipURL: nil), in: window))
        #expect(!old.hasEnded)
        old.stop()
        #expect(SessionPresenter.present(SessionSource(id: "successor", clipURL: nil), in: window))
        #expect(window.rootViewController === host && host.rootView.source.id == "successor")
        for _ in 0..<10 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!host.rootView.hasEnded)
        #expect(!SessionPresenter.present(SessionSource(id: "another", clipURL: nil), in: window))
    }

    // MARK: the intent

    /// It lives in memory only, is never taken by another window, stays
    /// pending while the window cannot connect (not active, or protected data
    /// unavailable), and is taken once.
    @Test func theIntentIsTakenOnceAndOnlyWhenItsWindowCanConnect() async throws {
        let d = Directory()
        let w = world(d)
        let (id, _) = try await saveMac(w)
        #expect(LiveSessionSlot().resumeIntent == nil)
        w.slot.recordResume(intent(id))
        #expect(resumption(w, scene: "T") == nil && w.slot.resumeIntent != nil)
        #expect(resumption(w, canConnect: false) == nil && w.slot.resumeIntent != nil)
        guard case .connectSaved(let target)? = resumption(w) else {
            Issue.record("not taken once its window can connect")
            return
        }
        #expect(target.savedID == id && target.account == "anna" && target.identity == .saved(fingerprint: "aa"))
        #expect(resumption(w) == nil && w.slot.resumeIntent == nil)
        #expect(reads(w.keychain) == 0 && !w.slot.isLive)
    }

    /// A window closed for good takes its own intent with it, no other.
    @Test func aDisconnectedSceneTakesItsIntentWithIt() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.first)
        let center = NotificationCenter(), slot = LiveSessionSlot()
        let observer = slot.observeSceneDisconnections(on: center)
        defer { center.removeObserver(observer) }
        slot.recordResume(intent(UUID(), scene: "another window"))
        center.post(name: UIScene.didDisconnectNotification, object: scene)
        #expect(slot.resumeIntent != nil)
        slot.recordResume(intent(UUID(), scene: scene.session.persistentIdentifier))
        center.post(name: UIScene.didDisconnectNotification, object: scene)
        #expect(slot.resumeIntent == nil)
    }

    /// Without a saved password the same Mac's password is asked for, with
    /// the account it used; nothing is read or reserved.
    @Test func withoutASavedPasswordTheSameMacAsksForIt() async throws {
        let d = Directory()
        let w = world(d)
        let (id, _) = try await saveMac(w, password: false)
        w.slot.recordResume(intent(id))
        guard case .askPassword(let target)? = resumption(w) else {
            Issue.record("no password sheet")
            return
        }
        #expect(target.savedID == id && target.account == "anna" && target.address == Self.endpoint.inputText)
        #expect(reads(w.keychain) == 0 && !w.slot.isLive && w.slot.resumeIntent == nil)
    }

    enum Change: String, CaseIterable, Sendable {
        case renamed, otherSceneDisconnected
        case endpointEdited, accountEdited, removed, passwordReplaced, passwordForgotten, passwordDiscarded
        case newSession, sceneDisconnected, identityReplaced

        var keepsIntent: Bool { self == .renamed || self == .otherSceneDisconnected }
    }

    /// What the intent names changing revokes it synchronously (a changed
    /// Mac identity is refused when it would be taken); a rename or another
    /// window closing does not.
    @Test(arguments: Change.allCases)
    func anIntentIsRevokedWhenWhatItNamesChanges(_ change: Change) async throws {
        let d = Directory()
        let w = world(d)
        let (id, reference) = try await saveMac(w)
        w.slot.recordResume(intent(id))
        switch change {
        case .renamed: _ = w.profiles.rename(id, to: "Studio")
        case .otherSceneDisconnected: w.slot.revokeResume(scene: "T")
        case .endpointEdited: _ = w.profiles.edit(id, endpoint: ConnectionEndpoint(host: "other.local", port: 5900), username: "anna")
        case .accountEdited: _ = w.profiles.edit(id, endpoint: Self.endpoint, username: "bruno")
        case .removed:
            guard case .success(let confirmation) = w.profiles.removal(of: id) else {
                Issue.record("removal refused")
                return
            }
            Task { _ = await w.profiles.remove(confirmation) }
            #expect(await eventually { w.slot.resumeIntent == nil })
        case .passwordReplaced:
            #expect(await w.profiles.attachCredential(UUID().uuidString, to: id, endpoint: Self.endpoint, account: "anna"))
        case .passwordForgotten: #expect(await w.profiles.forgetCredential(of: id) == .forgotten)
        case .passwordDiscarded:
            #expect(await w.profiles.beginCredentialUse(try #require(reference)))
            w.profiles.endCredentialUse(try #require(reference), discard: true)
        case .newSession: w.slot.finish(try #require(w.slot.claim()))
        case .sceneDisconnected: w.slot.revokeResume(scene: "S")
        case .identityReplaced: w.pins.fingerprint.withLock { $0 = "bb" }
        }
        if change != .identityReplaced { #expect((w.slot.resumeIntent != nil) == change.keepsIntent) }
        let taken = resumption(w)
        #expect((taken != nil) == change.keepsIntent)
        #expect(reads(w.keychain) == 0 && !w.slot.isLive)
    }

    // MARK: a saved password

    enum Interleaving: String, CaseIterable, Sendable {
        case none, removalAttempted, edited, windowOutOfUse, cancelled
    }

    /// The session is reserved and the use recorded on disk before the
    /// password is read, off the main actor. Whatever changes while it is
    /// read (the Mac edited, the window no longer active or protected data
    /// gone, the request cancelled) refuses it in the turn after: nothing is
    /// presented, the reservation is released and the use ended. A reserved
    /// Mac cannot be removed meanwhile. Otherwise the session gets it.
    @Test(arguments: Interleaving.allCases)
    func aSavedPasswordIsReadOnlyForAReservedSessionAndCheckedAgainBeforeUse(_ interleaving: Interleaving) async throws {
        let d = Directory()
        let w = world(d)
        let (id, saved) = try await saveMac(w)
        let reference = try #require(saved)
        let window = try makeWindow(), canConnect = Flag(true), presented = Presented()
        w.keychain.set { $0.parkCopies = true }
        let attempt = Task { try await connect(w, id, in: window, canConnect: canConnect, presented: presented) }
        try #require(await w.keychain.waitForParkedCopy())
        #expect(w.slot.isLive && w.slot.isInUse(id))
        let onDisk = try ProfileStore.decode(Data(contentsOf: w.profiles.fileURL)).get()
        #expect(onDisk.credentialInUse == reference && w.profiles.document.credentialInUse == reference)
        switch interleaving {
        case .none: break
        case .removalAttempted:
            if case .success = w.profiles.removal(of: id) { Issue.record("a reserved Mac offered for removal") }
        case .edited:
            #expect((try? w.profiles.edit(id, endpoint: ConnectionEndpoint(host: "other.local", port: 5900), username: "anna").get()) != nil)
        case .windowOutOfUse: canConnect.value = false
        case .cancelled: attempt.cancel()
        }
        w.keychain.releaseParkedCopy()
        let result = try await attempt.value
        #expect(reads(w.keychain) == 1)
        if interleaving == .none || interleaving == .removalAttempted {
            #expect(result == .presented)
            let live = try #require(presented.sources.first?.live)
            let claim = try #require(live.claim)
            #expect(live.savedCredential != nil && w.slot.holds(claim))
            #expect(live.endpoint == Self.endpoint && live.username == "anna")
            #expect(live.password.consume { $0 } == Array("pw".utf8))
            #expect(w.profiles.document.credentialInUse == reference)            // until the Mac answers
            live.savedCredential?.resolve(.accepted)
            #expect(w.profiles.document.credentialInUse == nil && w.profiles.savedCredential(of: id) == reference)
            w.slot.finish(claim)
        } else {
            #expect(result == .stopped(nil))
            #expect(presented.sources.isEmpty && !w.slot.isLive && !w.slot.isTearingDown && !w.slot.isInUse(id))
            #expect(w.profiles.document.credentialInUse == nil)
            // Kept when only this request ended: it never reached the Mac.
            if interleaving != .edited { #expect(w.keychain.items[reference] != nil && w.profiles.savedCredential(of: id) == reference) }
        }
    }

    enum Unreadable: String, CaseIterable, Sendable { case absent, deviceLocked, unavailable }

    /// A saved password that cannot be read is asked for instead, by why: one found gone (also one an
    /// earlier protection stored, which is never looked for) stops being referred to; any other failure
    /// changes nothing. The Mac is still connected to with the password typed.
    @Test(arguments: Unreadable.allCases)
    func aSavedPasswordThatCannotBeReadIsAskedForAndHandledByWhy(_ unreadable: Unreadable) async throws {
        let d = Directory()
        let w = world(d)
        let (id, saved) = try await saveMac(w)
        let reference = try #require(saved)
        let status: OSStatus = switch unreadable {
        case .absent: errSecItemNotFound
        case .deviceLocked: errSecInteractionNotAllowed
        case .unavailable: errSecNotAvailable
        }
        w.keychain.set { $0.copyStatus = status }
        let presented = Presented()
        #expect(try await connect(w, id, in: try makeWindow(), presented: presented) == .askPassword)
        #expect(presented.sources.isEmpty && !w.slot.isLive && reads(w.keychain) == 1)
        #expect((w.profiles.savedCredential(of: id) == nil) == (unreadable == .absent))
        // One found gone stays recorded in use until its item is known to be deleted; any other failure ends the use at once.
        if unreadable == .absent {
            #expect(await eventually { w.profiles.document.credentialInUse == nil })
        } else {
            #expect(w.profiles.document.credentialInUse == nil)
        }
        await w.profiles.flush()
        if unreadable != .absent {
            #expect(w.keychain.items[reference] != nil && !w.keychain.state.withLock { $0.calls.contains("delete") })
        }
        #expect(w.profiles.profile(id)?.endpoint == Self.endpoint && w.profiles.profile(id)?.username == "anna")
    }

    /// While another window's session is live nothing is read or recorded.
    @Test func aSavedPasswordIsNeverReadWhileAnotherSessionIsLive() async throws {
        let d = Directory()
        let w = world(d)
        let (id, _) = try await saveMac(w)
        let other = try #require(w.slot.claim())
        let presented = Presented()
        let result = try await connect(w, id, in: try makeWindow(), presented: presented)
        guard case .stopped(let notice?) = result else {
            Issue.record("not refused: \(result)")
            return
        }
        #expect(!notice.isEmpty)
        #expect(reads(w.keychain) == 0 && w.profiles.document.credentialInUse == nil)
        #expect(presented.sources.isEmpty && w.slot.holds(other))
        w.slot.finish(other)
    }

    /// A request whose reconnection ended before its session starts is wiped
    /// and released, and its saved password counts as unanswered.
    @Test func aRequestWhoseReconnectionEndedBeforeItsSessionStartsIsWipedAndReleased() async throws {
        let d = Directory()
        let w = world(d)
        let run = RetryRun(intent: intent(UUID()), slot: w.slot, clock: ManualClock().clock) { _ in }
        run.start()
        let claim = try #require(w.slot.claim(run: run))
        let answers = Answers(), password = SecretBytes("pw")
        let use = SavedCredentialUse { answers.values.append($0) }
        let request = LiveRequest(endpoint: Self.endpoint, username: "anna", password: password, claim: claim,
                                  savedCredential: use, retryRun: run)
        run.end()
        let controller = SessionController(slot: w.slot)
        controller.start(SessionSource(id: "stale", clipURL: nil, live: request), window: nil)
        #expect(password.consume { _ in } == nil)
        #expect(!w.slot.isLive && !w.slot.isTearingDown)
        #expect(answers.values == [.unanswered])
        #expect(controller.hasEnded && !controller.inputReady)
        controller.stop()
        #expect(answers.values == [.unanswered])
    }

    /// A request whose reservation another session took meanwhile fails without starting and keeps
    /// nothing: its password and the copy to save are wiped, its saved password counts as unanswered,
    /// and the reconnection it is an attempt of ends.
    @Test func aRequestWhoseReservationWasTakenFailsKeepingNothing() async throws {
        let d = Directory()
        let w = world(d)
        let id = try w.profiles.create(endpoint: Self.endpoint, username: "anna").get()
        let stale = try #require(w.slot.claim())
        w.slot.finish(stale)
        let other = try #require(w.slot.claim())
        let clock = ManualClock()
        let run = RetryRun(intent: intent(id), slot: w.slot, clock: clock.clock) { _ in }
        run.start()
        let answers = Answers(), password = SecretBytes("pw")
        let use = SavedCredentialUse { answers.values.append($0) }
        let binding = try #require(w.profiles.binding(for: id))
        let save = PendingCredentialSave(SecretBytes("pw"), binding: binding, credentials: w.credentials)
        let request = LiveRequest(endpoint: Self.endpoint, username: "anna", password: password, profile: binding, claim: stale,
                                  savedCredential: use, retryRun: run, pendingSave: save)
        let controller = SessionController(slot: w.slot)
        controller.start(SessionSource(id: "stale", clipURL: nil, live: request), window: nil)
        #expect(controller.issue == .sessionBusy(.otherWindow) && controller.phase == .failed)
        #expect(password.consume { _ in true } == nil && save.isWiped && answers.values == [.unanswered])
        #expect(run.state == .ended && w.slot.holds(other))
        controller.stop()
        #expect(answers.values == [.unanswered])
        w.slot.finish(other)
    }

    enum Answer: String, CaseIterable, Sendable { case accepted, refused, notVerified, closedWhileAuthenticating }

    /// The session answers for its saved password once: accepted at the
    /// first phase after authentication (never while authenticating), refused
    /// only when the Mac rejected the password, and unanswered when the
    /// session ended otherwise or was closed first.
    @Test(arguments: Answer.allCases)
    func theSessionAnswersForItsSavedPasswordOnce(_ answer: Answer) async throws {
        let pinHost = "127.0.0.75"
        try? HostKeyPinStore.forget(host: pinHost)
        defer { try? HostKeyPinStore.forget(host: pinHost) }
        let behavior: FakeHost.Behavior = switch answer {
        case .refused: .wrongPassword
        case .notVerified: .corruptM2
        case .accepted, .closedWhileAuthenticating: .valid
        }
        let host = try FakeHost(behavior: behavior)
        let peer = FakeControlPeer()
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        defer { host.stop() }
        let gate = SendGate()
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        await channel.gateSends { await gate.pass() }
        let defaults = TestDefaults()
        defer { defaults.remove() }
        let audioSession = FakeAudioSession()
        let controller = SessionController(
            channel: channel, evidence: EvidenceLog(),
            toolbar: SessionToolbar(defaults: defaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline) },
            slot: LiveSessionSlot())
        let view = DesktopView(frame: .zero)
        controller.attach(view)
        view.onGeometry?(ViewportGeometry(boundsPoints: CGSize(width: 1164, height: 600), displayScale: 2, safeArea: .zero,
                                          drawablePixels: CGSize(width: 2328, height: 1200),
                                          interfaceOrientation: "landscapeRight", maximumFramesPerSecond: 60))
        let answers = Answers()
        let use = SavedCredentialUse { answers.values.append($0) }
        gate.close()
        controller.start(SessionSource(id: "answer", clipURL: nil, live: LiveRequest(
            endpoint: ConnectionEndpoint(host: pinHost, port: ConnectionEndpoint.defaultPort), username: "tester",
            password: SecretBytes("correct horse"), savedCredential: use)), window: nil)
        try #require(await eventually { gate.waiting > 0 })        // the first authentication send is parked
        #expect(answers.values.isEmpty)
        let session = controller.session
        switch answer {
        case .closedWhileAuthenticating:
            controller.stop()
            #expect(answers.values == [.unanswered])
            gate.open()
        case .accepted:
            gate.open()
            #expect(await eventually { answers.values == [.accepted] })
            #expect(host.proofs.all == [true])
            #expect(await eventually { controller.phase == .awaitingRandomAccess })
            controller.stop()
        case .refused:
            gate.open()
            #expect(await eventually { answers.values == [.rejected] })
            #expect(controller.issue == .authenticationFailed)
            controller.stop()
        case .notVerified:
            gate.open()
            #expect(await eventually { answers.values == [.unanswered] })
            #expect(controller.issue == .verificationFailed)
            controller.stop()
        }
        await session?.awaitTeardown()
        #expect(answers.values.count == 1)
        await channel.close()
    }

    // MARK: reconnection attempts

    @MainActor private final class Outcomes { var values: [RootView.SavedConnection] = [] }

    /// Each attempt of a reconnection is a new session admitted like any
    /// saved-password connection: its own reservation, which leaves the run
    /// pursued while any other ends it, and a fresh read of the saved
    /// password. An attempt of a run that ended is refused before anything
    /// is reserved or read.
    @Test func eachReconnectionAttemptIsANewSessionAdmittedAfresh() async throws {
        let d = Directory()
        let w = world(d)
        let (id, _) = try await saveMac(w)
        let window = try makeWindow(), presented = Presented(), clock = ManualClock(), outcomes = Outcomes()
        let run = RetryRun(intent: intent(id), slot: w.slot, clock: clock.clock) { run in
            Task { @MainActor in
                if let outcome = try? await connect(w, id, in: window, presented: presented, run: run) { outcomes.values.append(outcome) }
            }
        }
        run.start()
        #expect(await eventually { outcomes.values.count == 1 })
        let first = try #require(presented.sources.last?.live)
        let firstClaim = try #require(first.claim)
        #expect(outcomes.values == [.presented] && reads(w.keychain) == 1)
        #expect(first.retryRun === run && w.slot.holds(firstClaim))
        #expect(first.endpoint == Self.endpoint && first.username == "anna" && first.savedCredential != nil)
        #expect(w.slot.retryRun === run && run.isActive)
        // The attempt is lost before its first desktop: its use ends, so the next attempt may read again.
        first.savedCredential?.resolve(.unanswered)
        first.password.wipe()
        w.slot.finish(firstClaim)
        run.failed(.unreachable)
        #expect(w.profiles.document.credentialInUse == nil)
        clock.advance(by: .seconds(1))
        #expect(await eventually { outcomes.values.count == 2 })
        let second = try #require(presented.sources.last?.live)
        let secondClaim = try #require(second.claim)
        #expect(outcomes.values == [.presented, .presented] && reads(w.keychain) == 2)
        #expect(secondClaim != firstClaim && second.retryRun === run && w.slot.retryRun === run)
        second.savedCredential?.resolve(.unanswered)
        second.password.wipe()
        w.slot.finish(secondClaim)
        run.failed(.timedOut)
        let manual = try #require(w.slot.claim())
        #expect(run.state == .ended && w.slot.retryRun == nil)
        clock.advance(by: .seconds(10))
        try await Task.sleep(for: .milliseconds(50))
        #expect(outcomes.values.count == 2 && reads(w.keychain) == 2)
        w.slot.finish(manual)
        #expect(try await connect(w, id, in: window, presented: presented, run: run) == .stopped(nil))
        #expect(reads(w.keychain) == 2 && !w.slot.isLive && presented.sources.count == 2)
        #expect(w.profiles.document.credentialInUse == nil)
    }

    /// The window going out of use while an attempt reads the saved
    /// password: what was read is discarded, the reservation released, and
    /// the run ends leaving one intent, which stays until the window can
    /// connect again and is then taken once (a fresh run, whose budget
    /// starts then).
    @Test func theWindowGoingOutOfUseDuringAnAttemptEndsTheRunLeavingOneIntent() async throws {
        let d = Directory()
        let w = world(d)
        let (id, _) = try await saveMac(w)
        let window = try makeWindow(), presented = Presented(), clock = ManualClock(), canConnect = Flag(true)
        let run = RetryRun(intent: intent(id), slot: w.slot, clock: clock.clock) { _ in }
        run.start()
        w.keychain.set { $0.parkCopies = true }
        let attempt = Task { try await connect(w, id, in: window, canConnect: canConnect, presented: presented, run: run) }
        try #require(await w.keychain.waitForParkedCopy())
        canConnect.value = false
        w.keychain.releaseParkedCopy()
        #expect(try await attempt.value == .stopped(nil))
        #expect(presented.sources.isEmpty)
        #expect(run.state == .ended && w.slot.retryRun == nil && w.slot.resumeIntent == run.intent)
        #expect(!w.slot.isLive && !w.slot.isTearingDown && !w.slot.isInUse(id))
        #expect(w.profiles.document.credentialInUse == nil)
        clock.advance(by: .seconds(120))
        #expect(resumption(w, canConnect: false) == nil && w.slot.resumeIntent == run.intent)
        guard case .connectSaved(let target)? = resumption(w) else {
            Issue.record("not taken once its window can connect")
            return
        }
        #expect(target.savedID == id && w.slot.resumeIntent == nil)
        let fresh = RetryRun(intent: intent(id), slot: w.slot, clock: clock.clock) { _ in }
        #expect(fresh.deadline == clock.now + .seconds(60) && fresh.isActive)
        fresh.end()
    }

    /// A saved password the Mac refused is never used again: no saved Mac
    /// refers to it, any intent to reconnect is revoked and its item is
    /// deleted, its use staying recorded until then, and the password is
    /// asked for, once.
    @Test func aRefusedSavedPasswordIsRemovedThenAskedFor() async throws {
        let d = Directory()
        let w = world(d)
        let (id, saved) = try await saveMac(w)
        let reference = try #require(saved)
        let window = try makeWindow(), presented = Presented(), asked = Answers()
        #expect(try await connect(w, id, in: window, presented: presented,
                                  onRejected: { asked.values.append(.rejected) }) == .presented)
        let live = try #require(presented.sources.first?.live)
        w.slot.recordResume(intent(id))
        live.savedCredential?.resolve(.rejected)
        #expect(w.slot.resumeIntent == nil && w.profiles.savedCredential(of: id) == nil)
        #expect(w.profiles.document.credentialInUse == reference)             // until its item is known to be gone
        #expect(await eventually { asked.values.count == 1 })
        #expect(await eventually { w.keychain.items[reference] == nil && w.profiles.document.credentialInUse == nil })
        #expect(w.keychain.state.withLock { $0.deletions } == ["\(KeychainAccess.service) \(reference)"])
        await w.profiles.flush()
        let reread = ProfileStore(directory: d.url.appending(path: "Profiles"), legacyDefaults: nil, inUse: { _ in false },
                                  ownsTrust: { _ in false }, purgeCredential: { _ in true }, revokeResume: { _ in })
        #expect(reread.profile(id)?.credentialReference == nil && reread.document.credentialInUse == nil)
        // Connecting again asks for the password without reading anything.
        #expect(try await connect(w, id, in: window, presented: presented) == .askPassword)
        #expect(reads(w.keychain) == 1 && asked.values.count == 1)
        live.password.wipe()
        if let claim = live.claim { w.slot.finish(claim) }
    }

    /// An attempt with no saved password to use asks for it, which ends the
    /// reconnection: the time spent typing it is never counted.
    @Test func askingForThePasswordEndsTheReconnection() async throws {
        let d = Directory()
        let w = world(d)
        let (id, _) = try await saveMac(w, password: false)
        let window = try makeWindow(), presented = Presented(), clock = ManualClock()
        let run = RetryRun(intent: intent(id), slot: w.slot, clock: clock.clock) { _ in }
        run.start()
        #expect(try await connect(w, id, in: window, presented: presented, run: run) == .askPassword)
        #expect(run.state == .ended && w.slot.retryRun == nil && w.slot.resumeIntent == nil)
        #expect(presented.sources.isEmpty && reads(w.keychain) == 0 && !w.slot.isLive)
    }

    // MARK: launch

    /// The app as it launched in this process: nothing is put over its
    /// windows or hides them from assistive technologies (protecting the app
    /// is the system's), and nothing connected or waits to reconnect.
    @Test func aLaunchPutsNothingOverTheCatalogAndConnectsNothing() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        try #require(!scenes.isEmpty)
        for window in scenes.flatMap(\.windows) {
            #expect(window.windowLevel < .alert && !window.accessibilityElementsHidden)
        }
        #expect(!LiveSessionSlot.shared.isLive && LiveSessionSlot.shared.resumeIntent == nil)
    }

    // MARK: a connection requested in another window

    /// Requested in one window while another window's session is reserved,
    /// connecting or live: that window is brought forward, and nothing here
    /// is reserved (nor read: the decision needs only the slot).
    @Test func aRequestInAnotherWindowBringsTheSessionsWindowForward() throws {
        let slot = LiveSessionSlot()
        let window = try makeWindow()
        let claim = try #require(slot.claim(trust: "t", scene: "A"))
        var activated: [String] = []
        #expect(RootView.redirect(from: window, slot: slot) { activated.append($0); return true } == RootView.redirectedNotice)
        #expect(activated == ["A"] && slot.holds(claim) && slot.liveScene == "A" && slot.ownsTrust("t"))
        // A window that cannot be brought forward: the refusal stays.
        #expect(RootView.redirect(from: window, slot: slot) { _ in false } == RootView.busyNotice)
        // A session closing does not hold the request: it connects once that closing has completed.
        slot.beginTeardown(claim)
        #expect(RootView.redirect(from: window, slot: slot) { _ in Issue.record("activated"); return true } == nil)
        slot.finish(claim)
    }

    /// A session whose window is not known, or that is this window's own, is
    /// never brought forward.
    @Test func onlyAnotherKnownWindowIsBroughtForward() throws {
        let slot = LiveSessionSlot()
        let window = try makeWindow()
        let unknown = try #require(slot.claim())
        #expect(RootView.redirect(from: window, slot: slot) { _ in Issue.record("activated"); return true } == RootView.busyNotice)
        slot.finish(unknown)
        guard case .reserved(let own) = RootView.reserveLiveSession(in: window, slot: slot) else {
            Issue.record("not reserved")
            return
        }
        #expect(slot.liveScene == window.windowScene?.session.persistentIdentifier)
        #expect(RootView.redirect(from: window, slot: slot) { _ in Issue.record("activated"); return true } == nil)
        slot.finish(own)
        #expect(slot.liveScene == nil)
    }

    /// A window's intent to reconnect does not hold a request made in
    /// another: that connection goes ahead and revokes the intent.
    @Test func anIntentInAnotherWindowDoesNotHoldARequest() throws {
        let slot = LiveSessionSlot()
        let window = try makeWindow()
        slot.recordResume(LiveSessionSlot.ResumeIntent(
            scene: "A", profileID: UUID(), endpoint: ConnectionEndpoint(host: "127.0.0.73", port: ConnectionEndpoint.defaultPort),
            account: "anna", identity: .saved(fingerprint: "aa")))
        #expect(RootView.redirect(from: window, slot: slot) { _ in Issue.record("activated"); return true } == nil)
        guard case .reserved(let claim) = RootView.reserveLiveSession(in: window, slot: slot) else {
            Issue.record("not reserved")
            return
        }
        #expect(slot.resumeIntent == nil && slot.liveScene == window.windowScene?.session.persistentIdentifier)
        slot.finish(claim)
    }

    /// The catalog takes its window's intent to reconnect when the scene is
    /// active again while a full-screen session view still covers it, as an
    /// ended session's view does (UIKit then keeps the catalog's own view
    /// out of the window). The app's own catalog and scene; an intent that
    /// names no saved Mac is taken and dropped, so nothing connects.
    @Test func theCoveredCatalogTakesItsIntentWhenItsSceneIsActiveAgain() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = try #require(scene.windows.first { $0.rootViewController?.view.window != nil })
        let root = try #require(SessionPresenter.presenter(in: window))
        #expect(root === window.rootViewController)
        let slot = LiveSessionSlot.shared
        #expect(slot.resumeIntent == nil && !slot.isLive)
        func activate() async {
            NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
            for _ in 0..<5 { await Task.yield() }
        }
        // Uncovered, the catalog takes it (the test reaches the app's catalog).
        slot.recordResume(intent(UUID(), scene: scene.session.persistentIdentifier))
        await activate()
        #expect(slot.resumeIntent == nil)
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { done in root.present(cover, animated: false) { done.resume() } }
        #expect(root.view.window == nil)
        let covered = intent(UUID(), scene: scene.session.persistentIdentifier)
        slot.recordResume(covered)
        await activate()
        #expect(slot.resumeIntent == nil)
        slot.revokeResume(covered.id)
        await withCheckedContinuation { done in cover.dismiss(animated: false) { done.resume() } }
        #expect(!slot.isLive && slot.resumeIntent == nil)
    }
}
