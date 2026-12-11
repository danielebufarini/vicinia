// Vicinia — a finite run of automatic reconnections to one saved Mac in one
// window: after an established session was lost, or when a session that
// ended in the background resumes. Each attempt is a new session admitted
// like any saved-password connection (its own reservation and a fresh read of
// the saved password); nothing of an earlier session is carried over. The run
// has a monotonic budget of 60 s from its start. A resume makes its first
// attempt at once; then up to three retries follow after 1, 2 and 4 s, and a
// retry that could not start before the budget ends is not made. Each attempt
// may take at most 15 s (or what remains) to open the control connection, and
// when the budget is spent whatever attempt is under way is revoked and torn
// down. Nothing pauses a run: Close, Cancel, another session, a change to the
// Mac, its window closing or a permanent failure end it; the background ends
// it too, leaving one intent to reconnect afresh when the window is in use
// again.
// SPDX-License-Identifier: MIT

import Foundation
import Observation

@MainActor @Observable
final class RetryRun {
    static let budget: Duration = .seconds(60)
    static let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]
    static let openLimit: Duration = .seconds(15)

    /// Monotonic time; injectable.
    struct Clock: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant
        var sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
        static let continuous = Clock(now: { .now }, sleep: { try await Task.sleep(until: $0, clock: .continuous) })
    }

    enum State: Equatable, Sendable {
        /// Waiting before the next attempt.
        case waiting
        /// An attempt is under way.
        case connecting
        /// An attempt presented its first desktop.
        case connected
        /// The budget or the retries are spent; `lastIssue` says what failed last.
        case exhausted
        /// Cancelled, superseded, interrupted or ended by a permanent failure.
        case ended
    }

    /// What it reconnects: the same Mac and account, in the same window.
    let intent: LiveSessionSlot.ResumeIntent
    let deadline: ContinuousClock.Instant
    private(set) var state = State.waiting
    /// Attempts started so far.
    private(set) var attempts = 0
    /// Retries scheduled after a failure (at most `backoff.count`).
    private(set) var retries = 0
    private(set) var lastIssue: ConnectionIssue?
    @ObservationIgnored private let clock: Clock
    @ObservationIgnored private let slot: LiveSessionSlot
    /// Starts one attempt in the window the run belongs to.
    @ObservationIgnored private let reconnect: @MainActor (RetryRun) -> Void
    @ObservationIgnored private var wait: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    /// The session of the attempt under way: revoked when the budget runs out.
    @ObservationIgnored private weak var current: SessionController?

    /// Begins a run (the budget starts now); it is the slot's one run, and
    /// any earlier run or intent is superseded.
    init(intent: LiveSessionSlot.ResumeIntent, slot: LiveSessionSlot, clock: Clock = .continuous,
         reconnect: @escaping @MainActor (RetryRun) -> Void) {
        self.intent = intent
        self.slot = slot
        self.clock = clock
        self.reconnect = reconnect
        deadline = clock.now() + Self.budget
        slot.beginRun(self)
        watchdog = Task { [weak self, clock, deadline] in
            do { try await clock.sleep(deadline) } catch { return }
            self?.budgetSpent()
        }
    }

    /// Still pursued: nothing ended, superseded or exhausted it.
    var isActive: Bool { state == .waiting || state == .connecting }

    /// How long the control connection of an attempt starting now may take
    /// to open; nil once the budget is spent.
    var openTimeout: Duration? {
        let remaining = deadline - clock.now()
        return remaining > .zero ? min(Self.openLimit, remaining) : nil
    }

    /// The first attempt, now (a resume, or Try Again).
    func start() { attemptNow() }

    /// The established session or the attempt under way failed with `issue`:
    /// a permanent issue ends the run; a recoverable one schedules the next
    /// retry if one is left and could start before the budget ends.
    func failed(_ issue: ConnectionIssue) {
        guard isActive else { return }
        lastIssue = issue
        current = nil
        guard issue.isRecoverable(inRetryRun: true) else { return end() }
        guard retries < Self.backoff.count else { return exhaust() }
        let at = clock.now() + Self.backoff[retries]
        guard at < deadline else { return exhaust() }
        retries += 1
        state = .waiting
        wait = Task { [weak self, clock] in
            do { try await clock.sleep(at) } catch { return }
            self?.attemptNow()
        }
    }

    /// The attempt's session started; it is revoked if the budget runs out first.
    func attach(_ session: SessionController) {
        if isActive { current = session }
    }

    /// The attempt presented its first desktop.
    func connected() {
        guard isActive else { return }
        state = .connected
        finish()
    }

    /// Close, Cancel, a password asked for instead, an attempt refused, or
    /// superseded (another session, a change to the Mac, its window closed).
    func end() {
        guard state == .waiting || state == .connecting else { return }
        state = .ended
        finish()
    }

    /// The window went to the background: the run ends now (never paused),
    /// leaving one intent to reconnect afresh. The
    /// intent's id; nil when the run was no longer pursued.
    func interrupt() -> UUID? {
        guard isActive else { return nil }
        state = .ended
        finish()
        slot.recordResume(intent)
        return intent.id
    }

    private func attemptNow() {
        guard isActive else { return }
        guard openTimeout != nil else { return exhaust() }
        attempts += 1
        state = .connecting
        reconnect(self)
    }

    private func budgetSpent() {
        guard isActive else { return }
        let attempt = current
        current = nil
        exhaust()
        attempt?.abandonRetryAttempt()
    }

    private func exhaust() {
        if lastIssue == nil { lastIssue = .timedOut }
        state = .exhausted
        finish()
    }

    private func finish() {
        wait?.cancel()
        watchdog?.cancel()
        current = nil
        slot.endRun(self)
    }
}
