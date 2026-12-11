// Vicinia tests — reconnecting after a loss. Only a recoverable loss of an
// established session, while its window is in use, starts a run; a first
// connection never does. The run keeps to a 60 s
// monotonic budget: a resume tries at once, then retries follow after 1, 2
// and 4 s, no retry starts when its wait would reach the end of the budget,
// each open is limited to 15 s or what remains, and when the budget ends the
// attempt under way is revoked and torn down, wherever it waits. Close,
// Cancel, another session, a change to the Mac, its window closing, another
// run and a permanent failure end it for good; the background ends it
// leaving one intent. Once it gave up it shows the last
// issue and Try Again starts a new run. Nothing of the lost session is
// carried into an attempt.
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
import UIKit
@testable import Vicinia

/// Monotonic time moved by hand: a sleeper wakes once the time reaches its deadline.
final class ManualClock: Sendable {
    private struct State {
        var now = ContinuousClock.now
        var sleepers: [UUID: (deadline: ContinuousClock.Instant, wake: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UUID> = []
    }
    private let state = Mutex(State())

    var clock: RetryRun.Clock {
        RetryRun.Clock(now: { [self] in now }, sleep: { [self] in try await sleep(until: $0) })
    }

    var now: ContinuousClock.Instant { state.withLock { $0.now } }

    func advance(by duration: Duration) {
        let due = state.withLock { s in
            s.now = s.now + duration
            let due = s.sleepers.filter { $0.value.deadline <= s.now }
            for id in due.keys { s.sleepers[id] = nil }
            return due.values.map(\.wake)
        }
        for wake in due { wake.resume() }
    }

    private func sleep(until deadline: ContinuousClock.Instant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, any Error>) in
                let at: Result<Void, any Error>? = state.withLock { s in
                    if s.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= s.now { return .success(()) }
                    s.sleepers[id] = (deadline, wake)
                    return nil
                }
                if let at { wake.resume(with: at) }
            }
        } onCancel: {
            let wake = state.withLock { s -> CheckedContinuation<Void, any Error>? in
                guard let sleeper = s.sleepers.removeValue(forKey: id) else {
                    s.cancelled.insert(id)
                    return nil
                }
                return sleeper.wake
            }
            wake?.resume(throwing: CancellationError())
        }
    }
}

/// The attempts a run started: when (since `start`), and the open limit each had.
@MainActor final class RetryAttempts {
    private let clock: ManualClock
    private let start: ContinuousClock.Instant
    private(set) var runs: [RetryRun] = []
    private(set) var at: [Duration] = []
    private(set) var openTimeouts: [Duration?] = []

    init(_ clock: ManualClock) {
        self.clock = clock
        start = clock.now
    }

    var reconnect: @MainActor @Sendable (RetryRun) -> Void {
        { [weak self] run in
            guard let self else { return }
            runs.append(run)
            at.append(clock.now - start)
            openTimeouts.append(run.openTimeout)
        }
    }
}

@MainActor
@Suite("Reconnecting after a loss", .serialized)
struct ReconnectionTests {
    private static let pinHost = "127.0.0.74"
    private static let attemptHost = "127.0.0.73"
    private let rigs = SessionControlTests()

    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia reconnection \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    /// Lets woken sleepers and the tasks they resume run.
    private func settle() async { try? await Task.sleep(for: .milliseconds(50)) }

    private func intent(_ profile: UUID = UUID(), scene: String = "S") -> LiveSessionSlot.ResumeIntent {
        LiveSessionSlot.ResumeIntent(scene: scene, profileID: profile, endpoint: ConnectionEndpoint(host: "mac.local", port: 5900),
                                     account: "anna", identity: .saved(fingerprint: "aa"))
    }

    private func savedProfile(_ d: Directory, host: String) throws -> (ProfileStore, UUID) {
        let store = ProfileStore(directory: d.url.appending(path: "Profiles"), legacyDefaults: nil,
                                 inUse: { _ in false }, ownsTrust: { _ in false }, purgeCredential: { _ in true }, revokeResume: { _ in })
        let id = try store.create(endpoint: ConnectionEndpoint(host: host, port: ConnectionEndpoint.defaultPort),
                                  username: "tester").get()
        return (store, id)
    }

    nonisolated static let issues: [ConnectionIssue] = [.cancelled, .localNetworkDenied, .resolutionFailed, .unreachable, .timedOut,
                                            .authenticationFailed, .identityMismatch(beforeSignIn: true),
                                            .identityMismatch(beforeSignIn: false), .verificationFailed, .unsupportedHost,
                                            .otherConsoleUser, .mediaPathFailed, .sessionBusy(.otherWindow),
                                            .sessionBusy(.previousClosing), .connectionClosed, .other]

    // MARK: what is retried

    /// A run goes on only after an unreachable Mac, a timeout, a closed
    /// connection, a failed media path or (within a run) a failed name
    /// resolution; anything else ends it at once. A run starts only for an
    /// established session lost while its window is in use, and never for a
    /// failed name resolution.
    @Test(arguments: issues)
    func onlyARecoverableLossIsRetried(_ issue: ConnectionIssue) async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(), attempts = RetryAttempts(clock)
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        defer { run.end() }
        let recoverable: [ConnectionIssue] = [.unreachable, .timedOut, .connectionClosed, .mediaPathFailed, .resolutionFailed]
        run.failed(issue)
        #expect(run.lastIssue == issue)
        #expect(run.isActive == recoverable.contains(issue) && (slot.retryRun === run) == recoverable.contains(issue))
        clock.advance(by: .seconds(1))
        if recoverable.contains(issue) {
            #expect(await eventually { attempts.runs.count == 1 })
        } else {
            await settle()
            #expect(attempts.runs.isEmpty && run.state == .ended)
        }
        let starts = recoverable.contains(issue) && issue != .resolutionFailed
        #expect(SessionController.startsRetryRun(established: true, issue: issue, sceneActive: true) == starts)
        #expect(!SessionController.startsRetryRun(established: false, issue: issue, sceneActive: true))
        #expect(!SessionController.startsRetryRun(established: true, issue: issue, sceneActive: false))
    }

    // MARK: the schedule and the budget

    /// After a loss (the budget starts with it) retries follow 1, 2 and 4 s
    /// after each failure, each opening within 15 s; the third failed retry
    /// gives up with its issue, and nothing more is tried.
    @Test func aLossIsRetriedAfterOneTwoAndFourSecondsThenGivesUp() async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(), attempts = RetryAttempts(clock)
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        #expect(run.deadline == clock.now + .seconds(60) && slot.retryRun === run)
        run.failed(.connectionClosed)
        for (n, wait) in [1, 2, 4].enumerated() {
            #expect(run.state == .waiting)
            clock.advance(by: .seconds(wait) - .milliseconds(1))
            await settle()
            #expect(attempts.runs.count == n)
            clock.advance(by: .milliseconds(1))
            #expect(await eventually { attempts.runs.count == n + 1 })
            #expect(run.state == .connecting && attempts.runs.last === run)
            run.failed(n == 2 ? .mediaPathFailed : .unreachable)
        }
        #expect(run.state == .exhausted && run.lastIssue == .mediaPathFailed && slot.retryRun == nil)
        #expect(attempts.at == [.seconds(1), .seconds(3), .seconds(7)])
        #expect(attempts.openTimeouts == [.seconds(15), .seconds(15), .seconds(15)])
        clock.advance(by: .seconds(60))
        await settle()
        #expect(attempts.runs.count == 3 && run.state == .exhausted)
    }

    /// A resume makes its first attempt at once, then retries after 1, 2 and 4 s.
    @Test func aResumeTriesAtOnceThenBacksOff() async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(), attempts = RetryAttempts(clock)
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        run.start()
        #expect(attempts.runs.count == 1 && attempts.at == [.zero] && run.state == .connecting)
        for (n, wait) in [1, 2, 4].enumerated() {
            run.failed(.timedOut)
            clock.advance(by: .seconds(wait))
            #expect(await eventually { attempts.runs.count == n + 2 })
        }
        run.failed(.timedOut)
        #expect(attempts.at == [.zero, .seconds(1), .seconds(3), .seconds(7)] && run.state == .exhausted)
    }

    /// Each open is limited to what remains (at most 15 s); a retry whose wait
    /// would reach the end of the budget is not waited for; an attempt still
    /// under way when the budget ends is given up, and a retry not yet begun
    /// then is never made.
    @Test func theBudgetLimitsEachOpenAndNoRetryStartsTooLate() async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(), attempts = RetryAttempts(clock)
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        run.start()
        clock.advance(by: .seconds(57))
        run.failed(.timedOut)                                   // 1 s wait: retry at 58 s
        clock.advance(by: .seconds(1))
        #expect(await eventually { attempts.runs.count == 2 })
        #expect(attempts.openTimeouts == [.seconds(15), .seconds(2)])
        run.failed(.unreachable)                                // a 2 s wait would reach 60 s
        #expect(run.state == .exhausted && run.lastIssue == .unreachable && attempts.runs.count == 2)

        let hung = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        hung.start()
        clock.advance(by: .seconds(60) - .milliseconds(1))
        await settle()
        #expect(hung.state == .connecting && hung.openTimeout == .milliseconds(1))
        clock.advance(by: .milliseconds(1))
        #expect(await eventually { hung.state == .exhausted })
        #expect(hung.lastIssue == .timedOut && hung.openTimeout == nil && slot.retryRun == nil)

        let late = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        late.failed(.connectionClosed)                          // retry due at 1 s
        clock.advance(by: .seconds(120))                        // the budget ended first
        #expect(await eventually { late.state == .exhausted })
        await settle()
        #expect(attempts.runs.count == 3 && late.attempts == 0)
    }

    // MARK: what ends a run

    enum Ending: String, CaseIterable, Sendable {
        case cancelled, anotherSession, macChanged, windowClosed, anotherRun, permanentFailure, interrupted
    }

    /// Whatever ends a run, it makes no further attempt and its budget no
    /// longer counts; only the background (interrupted) leaves an intent to
    /// reconnect, exactly one.
    @Test(arguments: Ending.allCases)
    func eachEndingStopsTheRunForGood(_ ending: Ending) async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(), attempts = RetryAttempts(clock)
        let profile = UUID()
        let run = RetryRun(intent: intent(profile), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        run.failed(.connectionClosed)
        var other: RetryRun?
        switch ending {
        case .cancelled: run.end()
        case .anotherSession: slot.finish(try #require(slot.claim()))
        case .macChanged: slot.revokeResume(profile: profile)
        case .windowClosed: slot.revokeResume(scene: "S")
        case .anotherRun: other = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: { _ in })
        case .permanentFailure: run.failed(.authenticationFailed)
        case .interrupted: #expect(run.interrupt() == run.intent.id)
        }
        #expect(run.state == .ended && !run.isActive && slot.retryRun === other)
        #expect(slot.resumeIntent == (ending == .interrupted ? run.intent : nil))
        #expect(run.interrupt() == nil)
        clock.advance(by: .seconds(120))
        await settle()
        #expect(attempts.runs.isEmpty && run.state == .ended)
        other?.end()
        // Something unrelated ends nothing.
        let kept = RetryRun(intent: intent(profile), slot: slot, clock: clock.clock, reconnect: { _ in })
        slot.revokeResume(profile: UUID())
        slot.revokeResume(scene: "T")
        #expect(kept.isActive && slot.retryRun === kept)
        kept.end()
    }

    // MARK: a session's loss

    /// An established session lost while its window is in use starts a run
    /// for the same Mac and account; the run carries nothing else, and input
    /// held in the lost session reaches no one. Once the retries are spent the
    /// last issue is shown and Try Again starts a new run with its own
    /// budget, at once; Close ends it.
    @Test func anEstablishedSessionLostWhileInUseIsReconnectedUntilItGivesUpThenTriesAgain() async throws {
        let d = Directory(), clock = ManualClock(), attempts = RetryAttempts(clock)
        let (store, id) = try savedProfile(d, host: Self.pinHost)
        try await rigs.withController(pinHost: Self.pinHost, profile: store.binding(for: id), retryClock: clock.clock,
                                      reconnect: attempts.reconnect) { rig in
            let c = rig.controller, slot = c.slot
            rig.view.onInput?(.key(0x61, true))
            try #require(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)] })
            await rig.peer.hangUp()
            try #require(await eventually { c.phase == .failed })
            let run = try #require(c.retryRun)
            #expect(slot.retryRun === run && run.state == .waiting && run.lastIssue == .connectionClosed)
            #expect(run.intent.profileID == id && run.intent.account == "tester" && run.intent.scene == nil)
            #expect(run.intent.endpoint == ConnectionEndpoint(host: Self.pinHost, port: ConnectionEndpoint.defaultPort))
            #expect(c.hasEnded && !c.inputReady && c.lifetime?.ended == true)
            #expect(await eventually { !slot.isTearingDown && !slot.isLive })
            for (n, wait) in [1, 2, 4].enumerated() {
                clock.advance(by: .seconds(wait))
                #expect(await eventually { attempts.runs.count == n + 1 })
                run.failed(.unreachable)
            }
            #expect(run.state == .exhausted && run.lastIssue == .unreachable && c.retryRun === run)
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)])
            c.tryAgain()
            let again = try #require(c.retryRun)
            #expect(again !== run && slot.retryRun === again && attempts.runs.last === again)
            #expect(again.state == .connecting && again.intent == run.intent && again.deadline == clock.now + .seconds(60))
            c.stop()
            #expect(again.state == .ended && slot.retryRun == nil)
        }
    }

    /// Losing the window to the background while a reconnection waits ends
    /// it, leaving one intent; more signals change nothing. Nothing of the
    /// lost session keeps running in the background while the intent waits:
    /// its timer, its observers, its renderer and its session are let go.
    @Test func theBackgroundDuringAReconnectionLeavesOneIntent() async throws {
        let d = Directory(), clock = ManualClock(), attempts = RetryAttempts(clock)
        let (store, id) = try savedProfile(d, host: Self.pinHost)
        try await rigs.withController(pinHost: Self.pinHost, profile: store.binding(for: id), retryClock: clock.clock,
                                      reconnect: attempts.reconnect) { rig in
            let c = rig.controller, slot = c.slot
            await rig.peer.hangUp()
            try #require(await eventually { c.phase == .failed })
            let run = try #require(c.retryRun)
            #expect(c.timer?.isValid == true && !c.lifecycleObservers.isEmpty && !c.sceneObservers.isEmpty)
            #expect(c.session != nil && c.renderer?.shown != nil)       // the lost session's last desktop, while it waits in front
            c.sceneObserved(.didEnterBackground)
            #expect(run.state == .ended && slot.retryRun == nil)
            #expect(slot.resumeIntent == run.intent && c.resumePending)
            #expect(c.timer == nil && c.lifecycleObservers.isEmpty && c.sceneObservers.isEmpty)
            #expect(c.session == nil && c.renderer?.shown == nil)
            c.sceneObserved(.didEnterBackground)
            c.sceneObserved(.protectedDataWillBecomeUnavailable)
            #expect(slot.resumeIntent == run.intent && c.resumePending)
            clock.advance(by: .seconds(120))
            await settle()
            #expect(attempts.runs.isEmpty)
        }
    }

    /// A Mac the person chose not to save is never reconnected.
    @Test func aMacNotSavedIsNeverReconnected() async throws {
        let d = Directory(), clock = ManualClock(), attempts = RetryAttempts(clock)
        let (store, _) = try savedProfile(d, host: Self.pinHost)
        try await rigs.withController(pinHost: Self.pinHost, profile: store.unsavedBinding(), retryClock: clock.clock,
                                      reconnect: attempts.reconnect) { rig in
            let c = rig.controller
            await rig.peer.hangUp()
            try #require(await eventually { c.phase == .failed })
            #expect(c.issue == .connectionClosed && c.retryRun == nil && c.slot.retryRun == nil && c.slot.resumeIntent == nil)
            clock.advance(by: .seconds(120))
            await settle()
            #expect(attempts.runs.isEmpty)
        }
    }

    /// A session that never showed its first desktop is not reconnected.
    @Test func aFirstConnectionIsNeverRetried() async throws {
        let d = Directory(), clock = ManualClock(), attempts = RetryAttempts(clock)
        let (store, id) = try savedProfile(d, host: Self.pinHost)
        try await rigs.withController(presentingFirstDesktop: false, pinHost: Self.pinHost, profile: store.binding(for: id),
                                      retryClock: clock.clock, reconnect: attempts.reconnect) { rig in
            let c = rig.controller
            await rig.peer.hangUp()
            try #require(await eventually { c.phase == .failed })
            #expect(c.issue == .connectionClosed && c.retryRun == nil && c.slot.retryRun == nil)
            clock.advance(by: .seconds(120))
            await settle()
            #expect(attempts.runs.isEmpty)
        }
    }

    // MARK: an attempt cut off by the budget

    /// An attempt that waits for its predecessor's teardown, which never
    /// completes: the end of the budget gives it up, releases its reservation
    /// and shows that the reconnection gave up.
    @Test func theBudgetCutsOffAnAttemptWaitingForItsPredecessor() async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(predecessorTimeout: .seconds(600))
        let predecessor = try #require(slot.claim())
        slot.beginTeardown(predecessor)                         // never finishes
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock) { _ in }
        run.start()
        let defaults = TestDefaults()
        defer { defaults.remove() }
        let c = SessionController(evidence: EvidenceLog(), toolbar: SessionToolbar(
            defaults: defaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            slot: slot, retryClock: clock.clock)
        let view = landscapeView(for: c)
        _ = view
        let claim = try #require(slot.claim(run: run))
        #expect(slot.retryRun === run)
        c.start(SessionSource(id: "attempt", clipURL: nil,
                              live: LiveRequest(endpoint: ConnectionEndpoint(host: Self.attemptHost, port: 5900), username: "tester",
                                                password: SecretBytes("pw"), claim: claim, retryRun: run)), window: nil)
        #expect(c.retryRun === run && c.phase == .connecting)
        try await Task.sleep(for: .milliseconds(200))
        #expect(c.session == nil && slot.holds(claim) && !c.hasEnded)
        clock.advance(by: .seconds(60))
        #expect(await eventually { run.state == .exhausted })
        #expect(run.lastIssue == .timedOut && c.hasEnded && c.session == nil)
        #expect(!slot.holds(claim) && !slot.isLive && c.retryRun === run)
        slot.finish(predecessor)
    }

    /// An attempt whose run's budget is already spent when it would open, before the end of the budget
    /// was handled: it never opens a connection, and is given up at once.
    @Test func anAttemptWhoseBudgetIsSpentWhenItWouldOpenNeverConnects() async throws {
        let manual = ManualClock(), skew = Mutex(Duration.zero), slot = LiveSessionSlot(), log = EvidenceLog()
        let base = manual.clock
        let clock = RetryRun.Clock(now: { base.now() + skew.withLock { $0 } }, sleep: base.sleep)
        let run = RetryRun(intent: intent(), slot: slot, clock: clock) { _ in }
        run.start()
        let claim = try #require(slot.claim(run: run))
        skew.withLock { $0 = RetryRun.budget }                 // spent; its end not handled yet
        #expect(run.isActive && run.openTimeout == nil)
        let defaults = TestDefaults()
        defer { defaults.remove() }
        let c = SessionController(evidence: log, toolbar: SessionToolbar(
            defaults: defaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            slot: slot, retryClock: clock)
        let view = landscapeView(for: c)
        _ = view
        let password = SecretBytes("pw")
        c.start(SessionSource(id: "attempt", clipURL: nil,
                              live: LiveRequest(endpoint: ConnectionEndpoint(host: Self.attemptHost, port: 5900), username: "tester",
                                                password: password, claim: claim, retryRun: run)), window: nil)
        #expect(await eventually { c.hasEnded })
        #expect(log.value("session.request") == nil && c.session == nil && !slot.holds(claim) && !slot.isLive)
        #expect(password.consume { _ in true } == nil)
        run.end()
    }

    /// While a reconnection waits or tries, it shows which of its three retries this is; a resume's first
    /// attempt, made at once, is none of them.
    @Test func aReconnectionShowsWhichOfItsRetriesThisIs() async throws {
        let clock = ManualClock(), slot = LiveSessionSlot(), attempts = RetryAttempts(clock)
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        defer { run.end() }
        run.start()
        #expect(SessionView.reconnecting(run) == "Reconnecting…")
        for (n, wait) in [1, 2, 4].enumerated() {
            run.failed(.unreachable)
            #expect(SessionView.reconnecting(run) == "Reconnecting… \(n + 1) of 3")
            clock.advance(by: .seconds(wait))
            #expect(await eventually { attempts.runs.count == n + 2 })
            #expect(SessionView.reconnecting(run) == "Reconnecting… \(n + 1) of 3")
        }
    }

    /// An attempt presented just before the budget ended, whose session would
    /// start after it: it never connects; its password is wiped, its
    /// reservation released, and its view shows that the reconnection gave up.
    @Test func anAttemptWhoseRunGaveUpBeforeItStartedNeverConnects() async throws {
        let clock = ManualClock(), slot = LiveSessionSlot()
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock) { _ in }
        run.start()
        let claim = try #require(slot.claim(run: run))
        clock.advance(by: .seconds(60))
        #expect(await eventually { run.state == .exhausted })
        let password = SecretBytes("pw")
        let c = SessionController(slot: slot)
        c.start(SessionSource(id: "attempt", clipURL: nil,
                              live: LiveRequest(endpoint: ConnectionEndpoint(host: Self.attemptHost, port: 5900), username: "tester",
                                                password: password, claim: claim, retryRun: run)), window: nil)
        #expect(c.session == nil && c.phase != .connecting && !slot.holds(claim) && !slot.isLive)
        #expect(password.consume { _ in true } == nil)
        #expect(c.retryRun === run && c.hasEnded && c.terminalTitle == "Session ended")
    }

    /// An attempt stuck negotiating with the Mac: the end of the budget
    /// revokes it (no identity is saved after that), tears it down and frees
    /// the session. Lost before its first desktop instead, it is retried.
    @Test(arguments: [false, true])
    func anAttemptStuckBeforeItsDesktopIsCutOffByTheBudgetOrRetriedWhenLost(_ macHangsUp: Bool) async throws {
        let clock = ManualClock(), attempts = RetryAttempts(clock), slot = LiveSessionSlot()
        try? HostKeyPinStore.forget(host: Self.attemptHost)
        let peer = FakeControlPeer(stall: .beforeRekey)
        let host = try FakeHost(behavior: .valid)
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        let defaults = TestDefaults(), audioSession = FakeAudioSession()
        defer {
            defaults.remove()
            host.stop()
            try? HostKeyPinStore.forget(host: Self.attemptHost)
        }
        let c = SessionController(channel: channel, evidence: EvidenceLog(), toolbar: SessionToolbar(
            defaults: defaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline) },
            slot: slot, retryClock: clock.clock)
        let view = landscapeView(for: c)
        _ = view
        let run = RetryRun(intent: intent(), slot: slot, clock: clock.clock, reconnect: attempts.reconnect)
        run.start()
        let claim = try #require(slot.claim(run: run))
        c.start(SessionSource(id: "attempt", clipURL: nil,
                              live: LiveRequest(endpoint: ConnectionEndpoint(host: Self.attemptHost, port: ConnectionEndpoint.defaultPort),
                                                username: "tester", password: SecretBytes("correct horse"), claim: claim,
                                                retryRun: run)), window: nil)
        try #require(await eventually { c.phase == .virtualDisplayReady })
        let session = try #require(c.session)
        if macHangsUp {
            await peer.hangUp()
            #expect(await eventually { run.state == .waiting })
            #expect(run.lastIssue == .connectionClosed && run.retries == 1 && slot.retryRun === run)
            clock.advance(by: .seconds(1))
            #expect(await eventually { attempts.runs.count == 2 })
            run.end()
        } else {
            clock.advance(by: .seconds(60))
            #expect(await eventually { run.state == .exhausted })
            #expect(session.trustGate.isRevoked && c.hasEnded && c.session == nil)
            #expect(run.lastIssue == .timedOut && c.retryRun === run)
        }
        #expect(await eventually { await peer.closed })
        #expect(await eventually { !slot.isLive && !slot.isTearingDown })
        c.stop()
        await channel.close()
    }

    /// A view for `controller`, in landscape, so its session starts at once.
    private func landscapeView(for controller: SessionController) -> DesktopView {
        let view = DesktopView(frame: .zero)
        controller.attach(view)
        view.onGeometry?(ViewportGeometry(boundsPoints: CGSize(width: 1164, height: 600), displayScale: 2, safeArea: .zero,
                                          drawablePixels: CGSize(width: 2328, height: 1200),
                                          interfaceOrientation: "landscapeRight", maximumFramesPerSecond: 60))
        return view
    }
}
