// Vicinia — app-scoped single live-session ownership.
// SPDX-License-Identifier: MIT
//
// One live session per app, from connect until its teardown has completed:
// with several scenes, the local pasteboard and the fixed media ports are
// shared, so a second concurrent session could carry one Mac's clipboard to
// another. The claim is taken where the request is made, before any side
// effect (settings, credentials, presentation), and the session controller
// accepts a live source only with a claim this slot still holds. Main-actor
// serial: a claim is a single check-and-set, so two windows cannot both win.
// A request made while the predecessor is tearing down is accepted, but
// connects (and binds media) only after that teardown has completed, and
// gives up after a bounded wait instead of waiting forever. Each claim also
// owns the identity name (trust identifier) of its endpoint until its teardown
// has completed, so that identity is never forgotten while a session for it
// is reserved, connecting, live or closing. A session ended by the background
// leaves one memory-only intent to reconnect when its scene returns; any new
// claim, and Close, revoke it, and nothing survives the process. At most one
// run of automatic reconnections is pursued; a claim that is not one of its
// own attempts ends it, and so does anything that revokes its intent.

import Foundation
import Observation
import UIKit

@MainActor @Observable
final class LiveSessionSlot {
    static let shared = LiveSessionSlot()
    /// The longest a successor waits for its predecessor's teardown.
    let predecessorTimeout: Duration

    init(predecessorTimeout: Duration = .seconds(15)) { self.predecessorTimeout = predecessorTimeout }

    struct Claim: Hashable, Sendable { fileprivate let id = UUID() }

    private var live: Claim?
    private var ending: Set<Claim> = []
    /// The saved profile of each session, until its teardown has completed.
    private var profiles: [Claim: UUID] = [:]
    /// The trust identifier of each session's endpoint, from the claim until
    /// its teardown has completed; it never changes while the claim lasts.
    private var trust: [Claim: String] = [:]
    /// The scene each session was requested in (its session's persistent identifier).
    private var scenes: [Claim: String] = [:]
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Called after a session is reserved, begins closing or has finished
    /// closing (nearby-Mac discovery pauses while any session owns the network).
    var onOwnershipChange: (@MainActor () -> Void)?

    var isLive: Bool { live != nil }
    var isTearingDown: Bool { !ending.isEmpty }
    /// The scene of the session reserved, connecting or live, when known.
    var liveScene: String? { live.flatMap { scenes[$0] } }

    /// A session ended because its scene went to the background (or the
    /// device locked) after its first desktop, to reconnect on return: what it
    /// was connected to, never a password.
    struct ResumeIntent: Equatable, Sendable {
        let id = UUID()
        /// The scene the session was shown in (its session's persistent identifier).
        let scene: String?
        let profileID: UUID
        let endpoint: ConnectionEndpoint
        let account: String
        /// The Mac identity saved for the endpoint when the session ended.
        let identity: ConnectTarget.Identity
    }

    private(set) var resumeIntent: ResumeIntent?
    /// The one reconnection run pursued.
    private(set) var retryRun: RetryRun?

    func recordResume(_ intent: ResumeIntent) { resumeIntent = intent }

    /// Revokes the intent `id` (any intent when nil), synchronously.
    func revokeResume(_ id: UUID? = nil) {
        if id == nil || resumeIntent?.id == id { resumeIntent = nil }
    }

    /// Revokes the intent for `profile` (edited, removed or its saved
    /// password changed), ends a run reconnecting it, and tells a session of it.
    func revokeResume(profile: UUID) {
        if resumeIntent?.profileID == profile { resumeIntent = nil }
        if retryRun?.intent.profileID == profile { endRun() }
        for watcher in profileWatchers.values where watcher.profile == profile { watcher.changed() }
    }

    @ObservationIgnored private var profileWatchers: [Claim: (profile: UUID, changed: @MainActor () -> Void)] = [:]

    /// `changed` is called while `claim` lasts whenever `profile` is edited,
    /// removed or has its saved password changed.
    func onProfileChange(of claim: Claim, profile: UUID, _ changed: @escaping @MainActor () -> Void) {
        guard live == claim else { return }
        profileWatchers[claim] = (profile, changed)
    }

    /// Revokes the intent of `scene` (the scene was disconnected), and ends a run in it.
    func revokeResume(scene: String) {
        if resumeIntent?.scene == scene { resumeIntent = nil }
        if retryRun?.intent.scene == scene { endRun() }
    }

    /// `run` is now the one run pursued; it replaces any intent and ends any earlier run.
    func beginRun(_ run: RetryRun) {
        resumeIntent = nil
        let earlier = retryRun
        retryRun = run
        earlier?.end()
    }

    /// Ends the run pursued (only if it is `run`, when given).
    func endRun(_ run: RetryRun? = nil) {
        guard let current = retryRun, run == nil || current === run else { return }
        retryRun = nil
        current.end()
    }

    /// A window closed for good (its scene disconnected, as posted to
    /// `center`) takes its intent to reconnect with it. Once, at launch.
    @discardableResult
    func observeSceneDisconnections(on center: NotificationCenter = .default) -> any NSObjectProtocol {
        center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] note in
            guard let scene = note.object as? UIScene else { return }
            MainActor.assumeIsolated { self?.revokeResume(scene: scene.session.persistentIdentifier) }
        }
    }

    /// The intent of `scene`, taken once.
    func takeResume(scene: String?) -> ResumeIntent? {
        guard let intent = resumeIntent, intent.scene == scene else { return nil }
        resumeIntent = nil
        return intent
    }

    /// nil: another session is live; refuse without side effects. `trust`
    /// binds the endpoint's trust identifier in the same check-and-set. Any
    /// pending intent to reconnect is revoked, and any reconnection run ends
    /// unless this is one of its own attempts (`run`): a new session replaces
    /// them. `scene`: the scene the session is requested in.
    func claim(trust identifier: String? = nil, run: RetryRun? = nil, scene: String? = nil) -> Claim? {
        guard live == nil else { return nil }
        resumeIntent = nil
        if run == nil || run !== retryRun { endRun() }
        let claim = Claim()
        live = claim
        if let identifier { trust[claim] = identifier }
        if let scene { scenes[claim] = scene }
        onOwnershipChange?()
        return claim
    }

    /// Binds the trust identifier of the live `claim` once; a bound one is kept.
    func bind(trust identifier: String, to claim: Claim) {
        guard live == claim, trust[claim] == nil else { return }
        trust[claim] = identifier
    }

    /// A session for this identity is reserved, connecting, live or still tearing down.
    func ownsTrust(_ identifier: String) -> Bool { trust.values.contains(identifier) }

    /// Whether `claim` is the live one (the session boundary's check).
    func holds(_ claim: Claim) -> Bool { live == claim }

    /// Marks `profile` as used by the live `claim` (set in the same main-actor
    /// turn as the claim, so a removal cannot slip in between).
    func attach(_ profile: UUID, to claim: Claim) {
        guard live == claim else { return }
        profiles[claim] = profile
    }

    /// A session of `profile` is live or still tearing down.
    func isInUse(_ profile: UUID) -> Bool { profiles.values.contains(profile) }

    /// The owner's session is ending: a successor may claim, and waits.
    func beginTeardown(_ claim: Claim) {
        guard live == claim else { return }
        live = nil
        ending.insert(claim)
        onOwnershipChange?()
    }

    /// Teardown completed (or there never was a session). Idempotent.
    func finish(_ claim: Claim) {
        if live == claim { live = nil }
        ending.remove(claim)
        profiles[claim] = nil
        profileWatchers[claim] = nil
        trust[claim] = nil
        scenes[claim] = nil
        defer { onOwnershipChange?() }
        guard ending.isEmpty else { return }
        let resumed = waiters
        waiters.removeAll()
        for waiter in resumed.values { waiter.resume(returning: true) }
    }

    /// true once no predecessor is tearing down; false after `timeout` or when
    /// the waiting task is cancelled (the successor then gives up, explicitly).
    func awaitPredecessors() async -> Bool {
        guard !ending.isEmpty else { return true }
        let id = UUID(), timeout = predecessorTimeout
        let expiry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resolve(id, false)
        }
        defer { expiry.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled { c.resume(returning: false) } else { waiters[id] = c }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(id, false) }
        }
    }

    private func resolve(_ id: UUID, _ value: Bool) {
        waiters.removeValue(forKey: id)?.resume(returning: value)
    }
}
