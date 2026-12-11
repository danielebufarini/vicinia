// Vicinia — media pipeline: plaintext RTP → AUs → VideoToolbox → desktop updates.
// SPDX-License-Identifier: MIT
//
// Parameter-set harvesting (VPS/SPS/PPS keyed by pps id, accumulated across
// groups) and IRAP gating use one decoder generation per parameter-set
// change, random access before decode, global DONL decode order across
// stripes (arrival order for a stream of single pictures, which carries no
// DONL) and update membership in decode order. A stream that begins without a
// random-access picture is asked for one. Update finality follows the
// HPSS end declarations once a generation has proved them (`UpdateFinality`);
// otherwise the 5 ms settle rule applies.

import CoreMedia
import Foundation
import Synchronization
import VideoToolbox

/// While a random-access point is awaited after a loss: repeat the recovery
/// request at a bounded rate, and give up after a bounded time.
/// Pure state with injected time; owned by the media queue.
struct RecoveryRetry {
    enum Action: Equatable { case none, request, giveUp }
    static let intervalNanos: UInt64 = 600_000_000
    static let limitNanos: UInt64 = 6_000_000_000
    private(set) var since: UInt64?
    private var lastRequest: UInt64 = 0
    private var gaveUp = false

    /// A loss just requested recovery. Further losses do not extend the bound.
    mutating func begin(now: UInt64) {
        if since == nil { since = now; gaveUp = false }
        lastRequest = now
    }
    /// A random-access point was accepted: returns how long recovery took.
    mutating func end(now: UInt64) -> UInt64? {
        defer { since = nil }
        return since.map { now &- $0 }
    }
    mutating func poll(now: UInt64) -> Action {
        guard let since, !gaveUp else { return .none }
        if now &- since >= Self.limitNanos { gaveUp = true; return .giveUp }
        guard now &- lastRequest >= Self.intervalNanos else { return .none }
        lastRequest = now
        return .request
    }
    /// When `poll` next repeats the request or gives up; nil while it has nothing to do.
    var nextDeadline: UInt64? {
        guard let since, !gaveUp else { return nil }
        return min(since &+ Self.limitNanos, lastRequest &+ Self.intervalNanos)
    }
}

/// What to do about a decoder failure. A random-access picture re-roots a
/// healthy session; it cannot repair a session the system invalidated (for
/// example while the app was in the background) or one that fails on the
/// random-access picture itself: then the decoder is rebuilt from the retained
/// parameter sets — a bounded number of times, never in a loop.
struct DecoderRebuildPolicy {
    enum Action: Equatable { case awaitRandomAccess, rebuild, giveUp }
    static let maxRebuilds = 3
    static let windowNanos: UInt64 = 10_000_000_000
    private var rebuilds: [UInt64] = []

    mutating func onFailure(status: OSStatus, wasRandomAccess: Bool, now: UInt64) -> Action {
        guard status == kVTInvalidSessionErr || wasRandomAccess else { return .awaitRandomAccess }
        rebuilds.removeAll { now &- $0 > Self.windowNanos }
        guard rebuilds.count < Self.maxRebuilds else { return .giveUp }
        rebuilds.append(now)
        return .rebuild
    }
}

/// When an update's membership is final beyond the rules the mailbox applies
/// itself (last stripe index, L; newer timestamp, N). Pure generation-scoped
/// state with injected time; owned by the media queue.
/// - `observing` (start of every generation): an update without the last
///   stripe settles (S) `MediaPipeline.updateSettleNanos` after its last member
///   with nothing of it still arriving. The stream proves its end declarations
///   when an update that L or N closed (complete in decode order; S proves
///   nothing) had a valid trailer on every member and exactly one end
///   declaration, on its final member, no member lost, skipped or settled
///   before, and no other trailer class was seen in the generation.
/// - `established`: every update opened from then on is protected. A valid end
///   declaration makes it final at once (E). It never settles: a later member
///   may still follow a pause. A non-valid trailer, an update closed by L or N
///   without a declaration, or a member after its update was already ended
///   contradicts the proof and revokes it.
/// - `revoked` (until the next generation, never re-established): new updates
///   settle again (S). A protected update keeps waiting for L, N, loss, reset or
///   the horizon — losing trust does not make it complete — and its later end
///   declarations are ignored. A member that arrives after a declaration already
///   ended its update cannot undo a desktop that may have been presented; it
///   commits as a later part of that timestamp, like a member after S.
/// A protected update still open `horizonNanos` after its first submission is
/// abandoned through recovery, never presented incomplete.
struct UpdateFinality {
    enum Mode: Equatable, Sendable { case observing, established, revoked }
    enum Contradiction: Equatable, Sendable { case trailer, missingEnd, lateMember }
    /// What a member just registered in the mailbox leaves to do.
    enum Step: Equatable {
        case closed                         // last stripe: the mailbox made it final (L)
        case ended                          // its end declaration makes it final now (E)
        case open(settles: Bool)            // still open; true: the settle rule applies
    }
    /// Bounds how long a protected update may withhold the previous desktop
    /// before it is abandoned and a random-access picture requested.
    static let horizonNanos: UInt64 = 1_000_000_000

    private(set) var mode = Mode.observing
    private(set) var contradiction: Contradiction?
    private struct Open {
        let timestamp: UInt32
        let firstSubmit: UInt64
        var lastSubmit: UInt64
        let protected: Bool
        /// It began as a whole update: no member before it was lost, skipped, settled or ended.
        let whole: Bool
        var allValid = true
        var ends = 0
        var lastEnds = false
    }
    private var open: Open?
    private var sawNonValid = false
    /// The update last settled, abandoned or partly skipped, and the update last
    /// ended by its declaration: a later member of either begins a trailing part.
    /// One of each suffices because the host numbers pictures (DONL) in (RTP
    /// timestamp, stripe) order and decode order releases them strictly by DONL,
    /// so every member of a timestamp comes before any member of a newer one.
    /// A host that interleaved timestamps would fall outside this precondition.
    private var unfinished: UInt32?
    private var ended: UInt32?

    var openTimestamp: UInt32? { open?.timestamp }
    var openIsProtected: Bool { open?.protected == true }

    /// A member of update `ts` was registered in the mailbox, in decode order.
    /// A newer timestamp first closes the open update (N), so it is resolved
    /// under its own policy before the new update opens under the current mode.
    mutating func submitted(timestamp ts: UInt32, trailer: UpdateTrailer, lastStripe: Bool, now: UInt64) -> Step {
        var o: Open
        if let current = open, current.timestamp == ts {
            o = current
        } else {
            if let previous = open { close(previous) }
            if ts == ended { revoke(.lateMember) }
            o = Open(timestamp: ts, firstSubmit: now, lastSubmit: now, protected: mode == .established,
                     whole: ts != unfinished && ts != ended)
            unfinished = nil
            ended = nil
        }
        o.lastSubmit = now
        if case .valid(let end, _) = trailer {
            if end { o.ends += 1 }
            o.lastEnds = end
        } else {
            o.allValid = false
            sawNonValid = true
            revoke(.trailer)
        }
        if lastStripe {
            open = nil
            close(o)
            return .closed
        }
        if mode == .established, o.protected, trailer.declaresEnd {
            open = nil
            ended = ts
            return .ended
        }
        open = o
        return .open(settles: !o.protected)
    }

    /// The open update the settle rule may close now, if nothing of it is still arriving.
    func settleCandidate(now: UInt64) -> UInt32? {
        guard let o = open, !o.protected, now &- o.lastSubmit >= MediaPipeline.updateSettleNanos else { return nil }
        return o.timestamp
    }

    /// The open update under the settle rule and when `settleCandidate` names it.
    var settleDeadline: (timestamp: UInt32, due: UInt64)? {
        guard let o = open, !o.protected else { return nil }
        return (o.timestamp, o.lastSubmit &+ MediaPipeline.updateSettleNanos)
    }

    /// When the open update, if protected, reaches its horizon.
    var horizonDeadline: UInt64? {
        guard let o = open, o.protected else { return nil }
        return o.firstSubmit &+ Self.horizonNanos
    }

    /// The settle rule closed the open update (S).
    mutating func settle() {
        unfinished = open?.timestamp
        open = nil
    }

    /// A protected update is still open at or after `horizonNanos` from its first
    /// submission. Later members never extend it, and revocation keeps it.
    func horizonExpired(now: UInt64) -> Bool {
        guard let o = open, o.protected else { return false }
        return now >= o.firstSubmit && now - o.firstSubmit >= Self.horizonNanos
    }

    /// Update `ts` (nil: the open one) lost or skipped a member. Returns the open
    /// update's timestamp when this ended it; a later member is a trailing part.
    mutating func abandon(_ ts: UInt32? = nil) -> UInt32? {
        if let ts { unfinished = ts }
        guard let o = open, ts == nil || o.timestamp == ts else { return nil }
        open = nil
        unfinished = o.timestamp
        return o.timestamp
    }

    /// L or N closed `o`: both prove that no further member of it can follow.
    private mutating func close(_ o: Open) {
        switch mode {
        case .observing:
            if o.whole, o.allValid, o.ends == 1, o.lastEnds, !sawNonValid { mode = .established }
        case .established:
            if o.ends == 0 { revoke(.missingEnd) }  // an end declaration would have ended it (E)
        case .revoked:
            break
        }
    }

    private mutating func revoke(_ reason: Contradiction) {
        guard mode == .established else { return }
        mode = .revoked
        contradiction = reason
    }
}

/// Thread-safe counters (decoder output arrives on VideoToolbox threads).
final class MediaCounters: Sendable {
    struct Values: Sendable {
        var decodeSubmitted = 0, decoded = 0, decodeFailed = 0, lastFailure: OSStatus = 0
        var accessUnits = 0, lostAUs = 0, skippedBeforeRandomAccess = 0, waitingForParameterSets = 0
        var nonVCLSkipped = 0, generations = 0, sourceUpdates = 0, recoveryRequests = 0
        var decodeOrderHeldMax = 0, staleDecoderFailures = 0
        var recoveryRetries = 0, recoveries = 0, recoveryGiveUps = 0, decoderRebuilds = 0
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        /// Loss detected → random-access point accepted, most recent first-in order (bounded).
        var recoveryMs: [Double] = []
        var firstSourceNanos: UInt64 = 0, lastSourceNanos: UInt64 = 0
        /// Previous stripe of an update submitted → first packet of its next
        /// stripe: the gap the settle rule has to bridge. Buckets: already
        /// arriving, ≤0.5, ≤1, ≤2, ≤3, ≤5 ms, and >5 ms (a split commit).
        var stripeGaps = [Int](repeating: 0, count: 7)
        var stripeGapMaxNanos: UInt64 = 0
        #endif
        var lossReasons: [String: Int] = [:]
        var orderSkips: [String: Int] = [:]
    }
    private let v = Mutex(Values())
    func update(_ body: (inout Values) -> Void) { v.withLock { body(&$0) } }
    var snapshot: Values { v.withLock { $0 } }
}

/// Owned by one serial queue; replay and live network receive both
/// call `ingest` on that queue.
/// Invariant (why @unchecked Sendable is sound): every stored `var` is read and
/// written only on `queue`; the class is shared across threads only to enqueue
/// work there. Thread-crossing outputs go through Sendable `mailbox`/`counters`.
final class MediaPipeline: @unchecked Sendable {
    let queue = DispatchQueue(label: "it.danielebufarini.vicinia.media", qos: .userInteractive)
    let counters = MediaCounters()
    private let mailbox: DesktopUpdateMailbox
    private let evidence: EvidenceLog
    private let avClock: AVClockCorrelator?
    private var stripeCount: Int
    private var canvas: (width: Int, height: Int)?
    private var geometry: DesktopGeometry?
    private var offerID: UInt64 = 0
    private var ssrcToStripe: [UInt32: Int]
    private let ruleOverride: StripeLayout.Rule?
    /// Live source (MediaTransport) asks the host for a new random-access point.
    var onRecoveryNeeded: ((Int) -> Void)?
    /// One notification if the first picture of this offer needs recovery.
    var onInitialRecovery: (() -> Void)?
    /// Recovery was given up (bounded): the session must end with this readable reason.
    var onFailure: ((String) -> Void)?
    /// Live transport callback: sends the LTRP acknowledgment for this stripe-0 DONL.
    var onReferenceAcknowledgment: ((UInt16) -> Void)?
    private var referenceAcknowledgment = ReferenceAcknowledgment()
    private var recovery = RecoveryRetry()
    /// Session-wide. Loss, a new offer and a decoder rebuild must not
    /// reintroduce the longer initial reorder wait after video has started.
    private var hasAcquiredPicture = false
    /// From a stream reset until the stream's first random-access picture
    /// arrives or one is requested: the stream may have begun without one,
    /// because the host sent it before this side could receive it.
    private var startPending = true
    /// When the first dependent picture of a stream that is still
    /// `startPending` arrived. Once `startWaitNanos` have passed without a
    /// random-access picture, one is requested like after a loss (`poll`).
    /// The wait lets a random-access picture that is still arriving, or was
    /// overtaken by a smaller picture, come first: a stream that starts in
    /// order asks for nothing.
    private var dependentSince: UInt64?
    static let startWaitNanos: UInt64 = 250_000_000
    private var rebuildPolicy = DecoderRebuildPolicy()
    private var lastRandomAccessTimestamp: UInt32?
    /// The session is kept while nothing of it can be shown (its scene is in
    /// the background): packets are dropped on arrival, nothing is decoded and
    /// nothing is asked of the Mac (`setHeld`).
    private(set) var isHeld = false
    /// The stream was taken up again and its decoder could not be made (the
    /// hardware decoder can be unavailable for a moment as the app comes
    /// back). No picture can end the recovery begun then, so each repeat of
    /// its request first makes the decoder again, and the recovery's own
    /// bound ends the attempts, saying what failed.
    private var decoderOwed = false
    /// What the last making of a decoder tried, for a failure that says why.
    private var creationAttempts = "nothing tried"
    private var assembler: HEVCAssembler
    /// Whether the stream's payloads carry a DONL (`ConnectionMode.decodingOrderNumbers`).
    private var decodingOrderNumbers = true
    private var order = DecodeOrderBuffer()
    private var decoder: HEVCDecoder?
    private var vps: Data?, sps: Data?
    private var pps: [UInt64: Data] = [:]
    /// Media/display generation: bumped by every stream reset and decoder rebuild.
    private var generation: UInt64 = 0
    private var awaitingRandomAccess = true
    private var lastSourceTimestamp: UInt32?
    /// When the newest coded picture (an access unit with VCL data) arrived:
    /// from then on a presentation is owed (media-stall check).
    private(set) var lastPictureNanos: UInt64 = 0
    /// When the current run of arriving pictures began. A picture that follows
    /// `MediaTransport.stallIndicatorNanos` without any picture starts a new
    /// run: the static desktop before it is not outstanding video work.
    private(set) var pictureRunNanos: UInt64 = 0
    var presentationProgress: (last: UInt64, displayActive: Bool) { mailbox.presentationProgress }
    func notePicture(now: UInt64) {
        if lastPictureNanos == 0 || now >= lastPictureNanos + MediaTransport.stallIndicatorNanos { pictureRunNanos = now }
        lastPictureNanos = now
    }
    /// The update (RTP timestamp) whose stripes are being submitted. The mailbox
    /// makes it final when its last stripe index or a newer timestamp is
    /// submitted; `finality` adds end declarations, the settle rule and the
    /// horizon of a protected update. Generation-scoped.
    private var finality = UpdateFinality()
    /// `pic_height_in_luma_samples` of the SPS this generation's layout and
    /// decoder were built from: trailer origins count rows of coded pictures.
    private var codedStripeHeight: Int?
    /// The update closed last (whatever closed it), to measure a stripe that still arrives for it.
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    private var lastSubmitted: (timestamp: UInt32, lastSubmit: UInt64)?
    #endif
    /// Live path: one timer drives `poll`. It is armed for the earliest pending
    /// deadline and idle when nothing is pending.
    private var deadlineTimer: DispatchSourceTimer?
    /// The time the timer is armed for; nil when it is idle.
    private var armedDeadline: UInt64?
    /// Settle wait (5 ms) before finalizing an open desktop update when no further stripes arrive.
    static let updateSettleNanos: UInt64 = 5_000_000

    init(ssrcToStripe: [UInt32: Int], canvas: (width: Int, height: Int)?,
         ruleOverride: StripeLayout.Rule?, mailbox: DesktopUpdateMailbox, evidence: EvidenceLog,
         avClock: AVClockCorrelator? = nil) {
        let map = ssrcToStripe
        self.stripeCount = (map.values.max() ?? 0) + 1
        self.canvas = canvas
        self.ssrcToStripe = map
        self.ruleOverride = ruleOverride
        self.mailbox = mailbox
        self.evidence = evidence
        self.avClock = avClock
        assembler = HEVCAssembler(stripeForSSRC: { map[$0] })
    }

    /// Live session: geometry from the media answer/layout, stripes from the
    /// observed SSRC group. Resets the stream for the new configuration.
    func configureStream(canvas: (Int, Int), stripeCount: Int, ssrcToStripe: [UInt32: Int],
                         decodingOrderNumbers: Bool = true, geometry: DesktopGeometry? = nil, offerID: UInt64 = 0) {
        dispatchPrecondition(condition: .onQueue(queue))
        self.offerID = offerID
        resetStream()
        self.canvas = (canvas.0, canvas.1)
        self.geometry = geometry
        self.stripeCount = stripeCount
        if decodingOrderNumbers != self.decodingOrderNumbers {
            self.decodingOrderNumbers = decodingOrderNumbers
            assembler = makeAssembler()
        }
        updateStripeMap(ssrcToStripe)
        evidence.set("media.canvas", "\(canvas.0)x\(canvas.1) stripes \(stripeCount)")
    }

    func updateStripeMap(_ map: [UInt32: Int]) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard map != ssrcToStripe else { return }
        resetStream()                           // another SSRC group is another stream
        ssrcToStripe = map
        assembler = makeAssembler()
    }

    private func makeAssembler() -> HEVCAssembler {
        let map = ssrcToStripe
        let assembler = HEVCAssembler(decodingOrderNumbers: decodingOrderNumbers, stripeForSSRC: { map[$0] })
        assembler.acquiringFirstPicture = !decodingOrderNumbers && !hasAcquiredPicture
        return assembler
    }

    // MARK: queue-confined API

    /// Mailbox state is locked; also safe from the session owner when accepting
    /// an asynchronous presentation notification.
    func isCurrent(generation: UInt64) -> Bool { mailbox.isCurrent(generation: generation) }

    func ingest(_ packet: Data, arrival: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isHeld else { return }
        finishBatch(assembler.ingest(packet, arrivalNanos: arrival), now: arrival)
    }

    /// A packet that is already parsed (the live path parses each datagram once).
    func ingest(_ packet: RTPPacket, arrival: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isHeld else { return }
        finishBatch(assembler.ingest(packet, arrivalNanos: arrival), now: arrival)
    }

    /// Holds the stream while nothing of it can be shown, and takes it up
    /// again. Held, the stream is treated as lost from here on: what was being
    /// assembled or awaited is dropped, the hardware decoder is released, and
    /// no recovery is requested or pursued, so nothing is decoded and no
    /// bounded wait ends the session meanwhile. Taken up again, the decoder is
    /// rebuilt from the parameter sets the stream gave (the system may have
    /// invalidated the earlier one) and one random-access picture is asked
    /// for, exactly as after a loss: the desktop shown stays until it arrives,
    /// and the usual bounds apply if it does not. A decoder that cannot be
    /// made then is made again at each repeat of that request (`decoderOwed`).
    /// The stream itself (its parameter sets, its stripe group, its keys) is
    /// kept: the same session goes on.
    func setHeld(_ held: Bool, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard held != isHeld else { return }
        isHeld = held
        if held {
            awaitingRandomAccess = true
            startPending = false
            dependentSince = nil
            referenceAcknowledgment.drop()
            abandonOpenUpdate()
            assembler.reset()
            order.reset()
            recovery = RecoveryRetry()
            decoder?.invalidate()
            decoder = nil
            decoderOwed = false
        } else {
            if let vps, let sps, !pps.isEmpty {
                rebuildDecoder(vps: vps, sps: sps)
                decoderOwed = decoder == nil
            }
            beginRecovery(stripe: 0, now: now)
            armDeadline()
        }
    }

    /// Makes again the decoder a stream taken up again still owes, before
    /// the random-access picture that is about to be asked for.
    private func makeOwedDecoder() {
        guard decoderOwed, let vps, let sps else { return }
        counters.update { $0.decoderRebuilds += 1 }
        rebuildDecoder(vps: vps, sps: sps)
        decoderOwed = decoder == nil
    }

    private func finishBatch(_ outputs: [AssemblerOutput], now: UInt64) {
        for output in outputs { handle(output, now: now) }
        flushReferenceAcknowledgment()
        armDeadline()
    }

    /// LTRP acknowledgments for the current offer, as negotiated by the transport.
    /// Applying the decision drops any pending acknowledgment.
    func setReferenceAcknowledgments(active: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        referenceAcknowledgment.activate(active)
    }

    #if DEBUG || VICINIA_MEASUREMENT_TOOLS
    var referenceAcknowledgmentState: (active: Bool, counters: ReferenceAcknowledgment.Counters) {
        dispatchPrecondition(condition: .onQueue(queue))
        return (referenceAcknowledgment.active, referenceAcknowledgment.counters)
    }

    var updateFinalityState: (generation: UInt64, codedStripeHeight: Int?, mode: UpdateFinality.Mode,
                              contradiction: UpdateFinality.Contradiction?, open: UInt32?, protected: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        return (generation, codedStripeHeight, finality.mode, finality.contradiction,
                finality.openTimestamp, finality.openIsProtected)
    }
    #endif

    /// An access unit handed to the decoder (`submit`): only stripe 0 with a DONL can be confirmed.
    func noteHandedToDecoding(stripe: Int, donl: UInt16?) {
        dispatchPrecondition(condition: .onQueue(queue))
        referenceAcknowledgment.handedToDecoding(stripe: stripe, donl: donl)
    }

    /// End of one batch of media work (one datagram, one poll): at most one acknowledgment, the newest.
    private func flushReferenceAcknowledgment() {
        guard let donl = referenceAcknowledgment.take() else { return }
        onReferenceAcknowledgment?(donl)
    }

    /// Expires assembler gaps/markers and decode-order gaps, closes settled
    /// updates and abandons a protected update at its horizon when no packet
    /// arrives (replay pump, live deadline timer).
    func poll(now: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isHeld else { return }                   // nothing is pending while the stream is held
        for output in assembler.poll(now: now) { handle(output, now: now) }
        for event in order.poll(now: now) { handle(event, now: now) }
        if let ts = finality.settleCandidate(now: now),
           !assembler.isAssembling(timestamp: ts), !order.holds(timestamp: ts) {
            finality.settle()
            mailbox.noteFinal(rtpTimestamp: ts, generation: generation)
        }
        if finality.horizonExpired(now: now) {
            // Never presented incomplete: abandoned (`abandonOpenUpdate`) and
            // re-rooted at a random-access picture, which comes on the first stripe.
            // As after any other loss, decode order drops its anchor: the DONL it
            // still awaits belongs to the abandoned update, and the random-access
            // picture must be released on arrival, not after another gap.
            beginRecovery(stripe: 0, now: now)
            for event in order.realign(now: now) { handle(event, now: now) }
        }
        if let since = dependentSince, now &- since >= Self.startWaitNanos {
            // The stream began without a random-access picture and none came
            // by itself. Whatever decode order still holds precedes the one
            // that is asked for now.
            beginRecovery(stripe: 0, now: now)
        }
        switch recovery.poll(now: now) {
        case .none: break
        case .request:                                  // the earlier request or its answer was lost
            counters.update { $0.recoveryRetries += 1 }
            makeOwedDecoder()
            onRecoveryNeeded?(0)                        // the random-access picture comes on the first stripe
        case .giveUp:
            counters.update { $0.recoveryGiveUps += 1 }
            let seconds = RecoveryRetry.limitNanos / 1_000_000_000
            onFailure?(decoderOwed
                ? "the hardware decoder could not be made again for \(seconds) s after the stream was held (\(creationAttempts))"
                : "no random-access picture from the Mac for \(seconds) s after a media loss")
        }
        flushReferenceAcknowledgment()
        armDeadline()
    }

    /// The earliest time at which `poll` has something to do; nil when nothing
    /// is pending. Every deadline at or before `now` is one that `poll(now:)`
    /// resolves, so a timer armed for it always makes progress.
    var nextDeadline: UInt64? {
        dispatchPrecondition(condition: .onQueue(queue))
        var earliest = min(min(assembler.nextDeadline ?? .max, order.nextDeadline ?? .max),
                           min(finality.horizonDeadline ?? .max, recovery.nextDeadline ?? .max))
        if let dependentSince { earliest = min(earliest, dependentSince &+ Self.startWaitNanos) }
        // An update settles only once nothing of it is still arriving. Until
        // then its stripe waits on a deadline of the assembler or of the decode
        // order, or on a packet: each of them is followed by this evaluation.
        if let settle = finality.settleDeadline,
           !assembler.isAssembling(timestamp: settle.timestamp), !order.holds(timestamp: settle.timestamp) {
            earliest = min(earliest, settle.due)
        }
        return earliest == .max ? nil : earliest
    }

    /// Live path: drives `poll` on this serial queue when no packet arrives, at
    /// the pending deadlines only (gap, marker and decode-order waits, the
    /// settle rule, the horizon of a protected update, the wait for a stream's
    /// first random-access picture, recovery retries).
    func startPolling() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard deadlineTimer == nil else { return }
        // Strict: the settle rule gates presentation and is checked when it falls due.
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            armedDeadline = nil
            poll(now: DispatchTime.now().uptimeNanoseconds)
        }
        t.schedule(deadline: .distantFuture)
        t.resume()
        deadlineTimer = t
        armDeadline()
    }

    func stopPolling() {
        dispatchPrecondition(condition: .onQueue(queue))
        deadlineTimer?.cancel()
        deadlineTimer = nil
        armedDeadline = nil
    }

    /// Runs after every batch of media work. The timer is re-armed only for a
    /// deadline earlier than the one it already waits for: packets push
    /// deadlines back far more often than a deadline falls due, and a timer
    /// that fires with nothing due just arms itself for the next deadline.
    private func armDeadline() {
        guard let deadlineTimer else { return }             // live path only; replay is pumped
        guard let next = nextDeadline, next < armedDeadline ?? .max else { return }
        armedDeadline = next
        deadlineTimer.schedule(deadline: DispatchTime(uptimeNanoseconds: next), leeway: .microseconds(100))
    }

    /// Ends the current stream: decoder drained and invalidated off MainActor;
    /// a new generation makes every older callback and committed update obsolete.
    func resetStream() {
        dispatchPrecondition(condition: .onQueue(queue))
        retireGeneration()
        decoder?.invalidate()
        decoder = nil
        decoderOwed = false
        vps = nil; sps = nil; pps = [:]
        assembler.reset()
        order.reset()
        referenceAcknowledgment.drop()
        finality = UpdateFinality()
        codedStripeHeight = nil
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        lastSubmitted = nil
        #endif
        awaitingRandomAccess = true
        lastSourceTimestamp = nil
        lastPictureNanos = 0; pictureRunNanos = 0
        recovery = RecoveryRetry()
        startPending = true
        dependentSince = nil
        rebuildPolicy = DecoderRebuildPolicy()
        lastRandomAccessTimestamp = nil
    }

    /// Media queue: takes value snapshots only; the strings are built on the
    /// evidence queue (nothing diagnostic runs per packet or on this queue).
    func publishEvidence() {
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        dispatchPrecondition(condition: .onQueue(queue))
        let c = counters.snapshot
        let a = assembler.counters
        evidence.deferred { log in
        var rate = "n/a"
        if c.sourceUpdates > 1, c.lastSourceNanos > c.firstSourceNanos {
            rate = String(format: "%.2f", Double(c.sourceUpdates - 1) / (Double(c.lastSourceNanos - c.firstSourceNanos) / 1e9))
        }
        log.set([
            "media.rtpPackets": "\(a.packets)", "media.rtpMalformed": "\(a.malformed)",
            "media.rtpDuplicates": "\(a.duplicates)", "media.rtpUnknownSSRC": "\(a.unknownSSRC)",
            "media.rtpForeignPT": "\(a.foreignPayloadType)", "media.lateAfterFlush": "\(a.late)",
            "media.accessUnits": "\(c.accessUnits)", "media.lostAUs": "\(c.lostAUs)",
            "media.lossReasons": "\(c.lossReasons)",
            "media.skippedBeforeRandomAccess": "\(c.skippedBeforeRandomAccess)",
            "media.decodeOrderSkips": "\(c.orderSkips)",
            "media.decodeOrderHeldMax": "\(c.decodeOrderHeldMax)",
            "media.waitingForParameterSets": "\(c.waitingForParameterSets)",
            "media.nonVCLSkipped": "\(c.nonVCLSkipped)",
            "media.recoveryRequests": "\(c.recoveryRequests)",
            "media.recoveryRetries": "\(c.recoveryRetries)", "media.recoveryGiveUps": "\(c.recoveryGiveUps)",
            "media.recoveries": "\(c.recoveries)",
            "media.recoveryMs": c.recoveryMs.map { String(format: "%.1f", $0) }.joined(separator: ","),
            "decoder.rebuilds": "\(c.decoderRebuilds)",
            "decoder.submitted": "\(c.decodeSubmitted)", "decoder.decoded": "\(c.decoded)",
            "decoder.failed": "\(c.decodeFailed)", "decoder.lastFailureStatus": "\(c.lastFailure)",
            "decoder.staleGenerationFailures": "\(c.staleDecoderFailures)",
            "decoder.generations": "\(c.generations)",
            "source.desktopUpdates": "\(c.sourceUpdates)", "source.desktopUpdatesPerSecond": rate,
            "updates.interStripeGapMs": zip(["arriving", "≤0.5", "≤1", "≤2", "≤3", "≤5", ">5"], c.stripeGaps)
                .map { "\($0)=\($1)" }.joined(separator: " ") + String(format: " max=%.2f", Double(c.stripeGapMaxNanos) / 1e6),
        ])
        }
        #endif
    }

    // MARK: -

    private func handle(_ output: AssemblerOutput, now: UInt64) {
        switch output {
        case .lost(let ssrc, let timestamp, let reason):
            counters.update { $0.lostAUs += 1; $0.lossReasons[reason, default: 0] += 1 }
            // Irreversible compressed loss: realign at the next random-access
            // point instead of feeding a broken reference chain; request one.
            mailbox.noteAbandoned(rtpTimestamp: timestamp, generation: generation)
            beginRecovery(stripe: ssrcToStripe[ssrc] ?? 0, now: now)
            for event in order.realign(now: now) { handle(event, now: now) }
        case .accessUnit(let au):
            counters.update { $0.accessUnits += 1 }
            if startPending {
                if au.containsIRAP {
                    startPending = false
                    dependentSince = nil
                } else if dependentSince == nil, au.isDependentPicture {
                    dependentSince = now                // the wait for the first random-access picture starts
                }
            }
            let events = order.push(au, now: now)
            let held = order.heldCount
            counters.update { $0.decodeOrderHeldMax = max($0.decodeOrderHeldMax, held) }
            for event in events { handle(event, now: now) }
        }
    }

    private func handle(_ event: DecodeOrderBuffer.Event, now: UInt64) {
        switch event {
        case .decode(let au):
            submit(au, now: now)
        case .skip(let au, let reason):
            counters.update { $0.orderSkips[reason, default: 0] += 1 }
            if reason == "before random access" {
                mailbox.noteAbandoned(rtpTimestamp: au.rtpTimestamp, generation: generation)
                _ = finality.abandon(au.rtpTimestamp)
            }
        case .gap:
            // A whole picture is missing in decode order (the order buffer has
            // already realigned). The IDR comes on the first stripe.
            counters.update { $0.lostAUs += 1; $0.lossReasons["decode-order gap", default: 0] += 1 }
            beginRecovery(stripe: 0, now: now)
        }
    }

    /// Shared DPB is broken: no non-IRAP picture is fed until the next random
    /// access point; the update being submitted can no longer be coherent.
    private func beginRecovery(stripe: Int, now: UInt64) {
        awaitingRandomAccess = true
        startPending = false
        dependentSince = nil
        referenceAcknowledgment.drop()          // the host must not keep a reference the client lost
        abandonOpenUpdate()
        counters.update { $0.recoveryRequests += 1 }
        recovery.begin(now: now)
        if let onInitialRecovery {
            self.onInitialRecovery = nil
            onInitialRecovery()
        }
        onRecoveryNeeded?(stripe)
    }

    private func abandonOpenUpdate() {
        guard let ts = finality.abandon() else { return }
        mailbox.noteAbandoned(rtpTimestamp: ts, generation: generation)
    }

    /// Decoder output failure (VideoToolbox thread → queue). Only the current
    /// generation's decoder matters; the shared session is kept and re-rooted by
    /// the next IRAP, never rebuilt per stripe.
    private func decoderFailed(stripe: Int, rtpTimestamp: UInt32, status: OSStatus, generation gen: UInt64, now: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard gen == generation, decoder != nil else {
            counters.update { $0.staleDecoderFailures += 1 }
            return
        }
        switch rebuildPolicy.onFailure(status: status, wasRandomAccess: rtpTimestamp == lastRandomAccessTimestamp, now: now) {
        case .awaitRandomAccess:
            beginRecovery(stripe: stripe, now: now)
        case .rebuild:
            // New generation from the retained parameter sets; later callbacks
            // of the dead session are stale. It still needs a random-access picture.
            counters.update { $0.decoderRebuilds += 1 }
            evidence.set("decoder.rebuild.gen\(generation)", "status \(status) at ts \(rtpTimestamp)")
            if let vps, let sps { rebuildDecoder(vps: vps, sps: sps) }
            beginRecovery(stripe: 0, now: now)
        case .giveUp:
            onFailure?("the hardware decoder kept failing (status \(status)) after \(DecoderRebuildPolicy.maxRebuilds) rebuilds")
            return
        }
        for event in order.realign(now: now) { handle(event, now: now) }
        flushReferenceAcknowledgment()
        armDeadline()
    }

    private func submit(_ au: AccessUnit, now: UInt64) {
        var vcl: [Data] = []
        var changed = false
        for nal in au.nalUnits {
            let type = HEVCNAL.type(nal[nal.startIndex])
            switch type {
            case HEVCNAL.vps: if vps != nal { vps = nal; changed = true }
            case HEVCNAL.sps: if sps != nal { sps = nal; changed = true }
            case HEVCNAL.pps:
                var r = BitReader(hevcRBSP(nal.dropFirst(2)))
                if let id = try? r.ue(), pps[id] != nal { pps[id] = nal; changed = true }
            default:
                if HEVCNAL.isVCL(type) { vcl.append(nal) } else { counters.update { $0.nonVCLSkipped += 1 } }
            }
        }
        if changed, let vps, let sps, !pps.isEmpty {
            rebuildDecoder(vps: vps, sps: sps)
            if decoderOwed { decoderOwed = decoder == nil }
        }
        if !vcl.isEmpty { notePicture(now: now) }
        guard let decoder, !vcl.isEmpty else {
            if !vcl.isEmpty { counters.update { $0.waitingForParameterSets += 1 } }
            return
        }
        if awaitingRandomAccess {
            guard au.containsIRAP else {
                counters.update { $0.skippedBeforeRandomAccess += 1 }
                if finality.abandon(au.rtpTimestamp) != nil {
                    mailbox.noteAbandoned(rtpTimestamp: au.rtpTimestamp, generation: generation)
                }
                return
            }
            awaitingRandomAccess = false
            onInitialRecovery = nil
            hasAcquiredPicture = true
            assembler.acquiringFirstPicture = false
            let recoveryTime = recovery.end(now: now)
            if recoveryTime != nil {
                counters.update {
                    $0.recoveries += 1
                    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                    if let recoveryTime, $0.recoveryMs.count < 64 { $0.recoveryMs.append(Double(recoveryTime) / 1e6) }
                    #endif
                }
            }
            evidence.set("media.randomAccess.gen\(generation)", "stripe \(au.stripe) ts \(au.rtpTimestamp) donl \(au.donl.map(String.init) ?? "-")")
        }
        if au.containsIRAP { lastRandomAccessTimestamp = au.rtpTimestamp }
        if lastSourceTimestamp != au.rtpTimestamp {
            lastSourceTimestamp = au.rtpTimestamp
            counters.update {
                $0.sourceUpdates += 1
                #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                if $0.firstSourceNanos == 0 { $0.firstSourceNanos = au.completedNanos }
                $0.lastSourceNanos = au.completedNanos
                #endif
            }
        }
        counters.update {
            $0.decodeSubmitted += 1
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            if let previous = lastSubmitted, previous.timestamp == au.rtpTimestamp {
                let gap = au.firstArrivalNanos > previous.lastSubmit ? au.firstArrivalNanos - previous.lastSubmit : 0
                let limits: [UInt64] = [0, 500_000, 1_000_000, 2_000_000, 3_000_000, 5_000_000]
                $0.stripeGaps[limits.firstIndex { gap <= $0 } ?? limits.count] += 1
                $0.stripeGapMaxNanos = max($0.stripeGapMaxNanos, gap)
            }
            #endif
        }
        // Update membership in decode order, recorded before the (possibly
        // synchronous) failure report of `decode`.
        noteSubmitted(au, vclNALs: vcl, now: now)
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        lastSubmitted = (au.rtpTimestamp, now)
        #endif
        // Confirmed on hand-over to the decoder; a decode failure
        // arrives later on this queue and begins recovery (FIR) as for any other loss.
        noteHandedToDecoding(stripe: au.stripe, donl: au.donl)
        decoder.decode(au, vclNALs: vcl, now: DispatchTime.now().uptimeNanoseconds)
    }

    /// Membership and finality of a picture handed to the decoder (`submit`), in
    /// decode order: its trailer is classified against the SPS in effect, it is
    /// registered in the mailbox, and only then can its end declaration make the
    /// update final. Kept apart from the hand-over so it can run without a
    /// hardware decoder.
    func noteSubmitted(_ au: AccessUnit, vclNALs vcl: [Data], now: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        let trailer = UpdateTrailer(vclNALs: vcl, stripe: au.stripe, stripeCount: stripeCount, codedHeight: codedStripeHeight)
        guard mailbox.noteSubmitted(stripe: au.stripe, rtpTimestamp: au.rtpTimestamp, generation: generation) else {
            _ = finality.abandon(au.rtpTimestamp)       // its update was already abandoned: not a member
            return
        }
        let step = finality.submitted(timestamp: au.rtpTimestamp, trailer: trailer,
                                      lastStripe: au.stripe == stripeCount - 1, now: now)
        switch step {
        case .ended: mailbox.noteFinal(rtpTimestamp: au.rtpTimestamp, generation: generation, how: .endOfUpdate)
        case .open, .closed: break                      // an open update closes at a deadline (`poll`)
        }
    }

    private func retireGeneration() {
        generation += 1
        // Retire timing first so a callback that already passed the
        // mailbox check cannot restore the previous local offset.
        avClock?.videoGenerationChanged(offer: offerID, generation: generation)
        mailbox.reset(generation: generation, layout: nil)
    }

    private func rebuildDecoder(vps: Data, sps: Data) {
        retireGeneration()
        decoder?.invalidate()
        decoder = nil
        creationAttempts = "nothing tried"
        awaitingRandomAccess = true
        referenceAcknowledgment.drop()          // a unit handed to the retired decoder generation is not confirmed
        finality = UpdateFinality()
        codedStripeHeight = nil
        let sets = [vps, sps] + pps.keys.sorted().compactMap { pps[$0] }
        let parsed: HEVCSequenceParameters
        do { parsed = try HEVCSequenceParameters(spsNAL: sps) } catch {
            evidence.set("sps.parseError.gen\(generation)", "\(error)")
            return
        }
        let rule = ruleOverride ?? (parsed.hasConformanceWindow ? .conformanceWindow : .codedStack)
        let perStripe = rule == .conformanceWindow ? parsed.visibleHeight : parsed.codedHeight
        let layout = StripeLayout(
            rule: rule, stripeCount: stripeCount,
            canvasWidth: canvas?.width ?? parsed.visibleWidth,
            canvasHeight: canvas?.height ?? perStripe * stripeCount,
            pictureWidth: parsed.codedWidth, pictureHeight: parsed.codedHeight,
            cropTop: parsed.cropTop, visibleHeight: parsed.visibleHeight, geometry: geometry, offerID: offerID)
        // Stripes are exactly as wide as the canvas and cover its height; the last
        // may reach below it. A single picture may be padded at the right and at
        // the bottom by less than `ConnectionMode.paddingLimit`: the canvas is its
        // top left part, and the layout clips the rest.
        let padding = stripeCount == 1 ? ConnectionMode.paddingLimit : 1
        guard (layout.canvasWidth ..< layout.canvasWidth + padding).contains(parsed.visibleWidth),
              (0..<stripeCount).allSatisfy({ layout.placement(stripe: $0).rows > 0 }),
              perStripe * stripeCount >= layout.canvasHeight,
              stripeCount > 1 || perStripe < layout.canvasHeight + padding else {
            evidence.set("media.geometryMismatch", "offer \(offerID): \(layout.summary); SPS \(parsed.summary)")
            return
        }
        codedStripeHeight = parsed.codedHeight
        mailbox.reset(generation: generation, layout: layout)
        let counters = self.counters, mailbox = self.mailbox, queue = self.queue
        let sink: @Sendable (DecoderEvent) -> Void = { [weak self] event in
            switch event {
            case .decoded(let d):
                counters.update { $0.decoded += 1 }
                mailbox.deliver(d)
            case .failed(let stripe, let ts, let gen, let status):
                counters.update { $0.decodeFailed += 1; $0.lastFailure = status }
                mailbox.noteFailed(stripe: stripe, rtpTimestamp: ts, generation: gen)
                if let pipeline = self {
                    queue.async {
                        pipeline.decoderFailed(stripe: stripe, rtpTimestamp: ts, status: status, generation: gen,
                                               now: DispatchTime.now().uptimeNanoseconds)
                    }
                }
            }
        }
        var attempts: [String] = []
        // Full-range output in the stream's own chroma resolution, so that no
        // conversion runs between the decoder and the display.
        let preferred = parsed.chromaFormatIDC == 1 ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                                    : kCVPixelFormatType_444YpCbCr8BiPlanarFullRange
        for format in [preferred, nil] as [OSType?] {
            do {
                let d = try HEVCDecoder(parameterSets: sets, generation: generation, pixelFormat: format, sink: sink)
                decoder = d
                attempts.append("\(d.facts.requestedPixelFormat): created")
                evidence.set([
                    "decoder.requireHardwareAcceleratedVideoDecoder": "true",
                    "decoder.usingHardwareAcceleratedVideoDecoder":
                        d.facts.usingHardware.map(String.init) ?? "property unavailable",
                    "decoder.requestedOutput": d.facts.requestedPixelFormat,
                ])
                break
            } catch {
                attempts.append("\(format.map(fourCC) ?? "native"): \(error)")
            }
        }
        counters.update { $0.generations += 1 }
        creationAttempts = attempts.joined(separator: " | ")
        evidence.set([
            "decoder.creationAttempts.gen\(generation)": attempts.joined(separator: " | "),
            "sps.gen\(generation)": parsed.summary,
            "parameterSets.gen\(generation)": "VPS \(vps.count)B, SPS \(sps.count)B, PPS×\(pps.count)",
            "layout.gen\(generation)": layout.summary,
            "media.offerForGeneration.\(generation)": "\(offerID)",
        ])
        print("[vicinia] gen \(generation) SPS \(parsed.summary) decoder \(attempts) hw=\(decoder?.facts.usingHardware.map(String.init) ?? "n/a")")
    }
}
