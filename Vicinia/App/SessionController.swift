// Vicinia — session controller (MainActor): wires source → pipeline → renderer.
// SPDX-License-Identifier: MIT
//
// Sources: recorded HPSS clip replay or the live protected HPSS session;
// both feed the same pipeline, decoder and renderer.

import Foundation
import Observation
import QuartzCore
import UIKit

struct LiveRequest: Sendable {
    let endpoint: ConnectionEndpoint
    let username: String
    let password: SecretBytes
    /// The saved profile this connection belongs to (nil: a transient identity).
    var profile: ProfileBinding? = nil
    /// The single-session claim taken where the request was made.
    /// nil: the controller claims at start (tests and local tools).
    var claim: LiveSessionSlot.Claim? = nil
    /// Told how the session view was left, once it has been dismissed.
    var onExit: (@MainActor @Sendable (SessionExit) -> Void)? = nil
    /// The saved password this request carries, if it was read from the Keychain.
    var savedCredential: SavedCredentialUse? = nil
    /// The reconnection run this request is an attempt of.
    var retryRun: RetryRun? = nil
    /// Starts one reconnection attempt in the window that asked for this
    /// session (nil: it is never reconnected automatically).
    var reconnect: (@MainActor @Sendable (RetryRun) -> Void)? = nil
    /// The password the person asked to save, stored only after this
    /// session's first desktop (never used to sign in).
    var pendingSave: PendingCredentialSave? = nil
}

/// A saved password handed to one session: told once whether the Mac
/// accepted it, refused it, or never answered (the attempt ended first).
struct SavedCredentialUse: Sendable {
    enum Resolution: Equatable, Sendable { case accepted, rejected, unanswered }
    let resolve: @MainActor @Sendable (Resolution) -> Void
}

/// Bounded background execution time: for a session kept while its scene is
/// in the background, and for the teardown that ends it there.
struct BackgroundTime {
    /// Begins it; `expired` runs on the main actor if the system ends it first.
    var begin: @MainActor (_ expired: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    var end: @MainActor (UIBackgroundTaskIdentifier) -> Void

    @MainActor static let system = BackgroundTime(
        begin: { expired in
            UIApplication.shared.beginBackgroundTask(withName: "Vicinia session") {
                MainActor.assumeIsolated { expired() }
            }
        },
        end: { UIApplication.shared.endBackgroundTask($0) })
}

/// How a live session view was left, for the window that asked for it.
enum SessionExit: Equatable, Sendable {
    /// Closed or cancelled; `issue`: why the session had failed, if it had.
    case closed(ConnectionIssue?)
    /// Review the Mac identity that did not match the one saved for
    /// `endpoint`; `presented`: the fingerprint the Mac presented, when known.
    case reviewIdentity(ConnectionEndpoint, presented: String?)
}

struct SessionSource: Identifiable, Hashable {
    let id: String
    let clipURL: URL?            // nil and no `live` = viewport measurement only
    var live: LiveRequest? = nil

    static func == (a: SessionSource, b: SessionSource) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

enum DeviceInfo {
    static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    static var osBuild: String {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("kern.osversion", &buf, &size, nil, 0)
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Physical memory footprint of this process (what the system's memory limit is applied to).
    static var footprintMB: Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : nil
    }
    #endif

    static var osVersion: (Int, Int, Int) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return (v.majorVersion, v.minorVersion, v.patchVersion)
    }
}

@MainActor
@Observable
final class SessionController {
    private(set) var status = "idle"
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    private(set) var hud: [String] = []
    #endif

    private(set) var phase: SessionPhase = .idle
    /// True once a live session was started (the end-of-session box applies only then).
    private(set) var wasLive = false
    /// The first desktop of this session was presented (Cancel is offered until then).
    private(set) var hasPresentedDesktop = false

    var connectionProgress: String? {
        switch phase {
        case .idle: wasLive ? nil : "Preparing the session…"
        case .connecting, .rfbHandshake: "Connecting to the Mac…"
        case .authenticating: "Authenticating with the Mac…"
        case .virtualDisplayReady, .encryptedControl, .awaitingMediaInit, .mediaNegotiating:
            hasPresentedDesktop ? "Updating display… Last complete desktop retained" : "Negotiating the remote display…"
        case .awaitingRandomAccess:
            hasPresentedDesktop ? "Updating display… Last complete desktop retained" : "Waiting for the first desktop picture…"
        case .resizing, .hostReconfiguring:
            // The host can reconfigure while the first desktop is still awaited.
            hasPresentedDesktop ? "Updating display… Last complete desktop retained" : "Negotiating the remote display…"
        case .streaming, .disconnecting, .failed: nil
        }
    }

    var terminalTitle: String? {
        switch phase {
        case .failed: resumePending ? "Session paused" : "Session failed"
        case .disconnecting where wasLive, .idle where wasLive: resumePending ? "Session paused" : "Session ended"
        default: nil
        }
    }

    /// Closed, suspended, or ended by itself: nothing more starts in this controller.
    var hasEnded: Bool { stopped || terminalTitle != nil }

    /// This session ended or was lost in the background and reconnects when
    /// its window is in use again (the intent it left is still pending).
    var resumePending: Bool { resumeIntentID != nil && slot.resumeIntent?.id == resumeIntentID }
    /// The intent to reconnect this session left when it ended in the background.
    private(set) var resumeIntentID: UUID?
    private(set) var profile: DisplayProfile = .retina
    /// Seconds without any media from the Mac while streaming (nil: flowing).
    private(set) var mediaStalledSeconds: Double?
    enum InputOverflowNotice: Equatable {
        case recovering, recovered

        var message: String {
            switch self {
            case .recovering: "Pending input was discarded. Recovering input…"
            case .recovered: "Pending input was discarded. Input is available again."
            }
        }
    }
    private(set) var inputOverflowNotice: InputOverflowNotice?
    /// Mac audio of a live session (nil for local sources).
    private(set) var audioState: AudioPipeline.State?
    private(set) var audioEnabled = AudioPipeline.defaultEnabled
    private(set) var audioMuted = false
    @ObservationIgnored private(set) var audio: AudioPipeline?
    /// Shared clipboard of a live session (nil for local sources).
    private(set) var clipboard: ClipboardBridge?
    /// The explicit Send panel (system paste control) is shown.
    var clipboardSendShown = false
    /// Native file copy of a live session (nil for local sources).
    private(set) var files: FileTransfers?
    /// The system document picker for sending files is shown.
    var filePickerShown = false
    /// The list of file transfers is shown.
    var transfersShown = false
    @ObservationIgnored private let pasteboard: any LocalPasteboard
    /// The app's single-session owner (`.shared` unless a test injects its own).
    @ObservationIgnored let slot: LiveSessionSlot
    @ObservationIgnored private var liveClaim: LiveSessionSlot.Claim?
    /// An HPSSSession exists for `liveClaim`: its teardown, not the phase, frees the slot.
    @ObservationIgnored private var liveSessionCreated = false
    /// This controller keeps the screen awake: from its start until its
    /// session ends or is closed (a refused request never does).
    @ObservationIgnored private(set) var holdsIdleTimer = false
    /// The controller that kept the screen awake last. The setting is the
    /// app's, so only that controller lets the screen sleep again: a session
    /// that ended earlier never undoes the setting of a later one.
    private static weak var idleTimerOwner: SessionController?
    @ObservationIgnored private(set) var lifetime: SessionLifetime?
    @ObservationIgnored private var profileBinding: ProfileBinding?
    /// The session's preference snapshot; saved explicitly for its own profile only.
    @ObservationIgnored private(set) var preferences = ProfilePreferences()
    /// The global defaults when the session started; `preferences` wins where set.
    @ObservationIgnored private var defaultPreferences = ProfilePreferences()
    @ObservationIgnored private(set) var sceneState = SceneState()
    /// The owning scene's background or the device lock revoked ordinary
    /// input, until the scene is active again. Distinct from `inputReady`,
    /// which only says the transport takes input.
    @ObservationIgnored private var sceneRevokedInput = false
    @ObservationIgnored private weak var windowScene: UIWindowScene?
    @ObservationIgnored private var hasAttachedScene = false
    @ObservationIgnored private(set) var sceneObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private(set) var lifecycleObservers: [any NSObjectProtocol] = []
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    @ObservationIgnored private var lifecycleEvents: [String] = []
    #endif

    /// The view that shows this session asked the system for landscape and
    /// has no answer yet. The start then waits for the rotation, bounded, so
    /// that the Mac's display is not negotiated for portrait and again for
    /// landscape a moment later. False once the system refused the request,
    /// and for a view that asked for nothing: the start does not wait for a
    /// rotation that is not coming.
    @ObservationIgnored var awaitsLandscape = false
    var panEnabled = false
    /// The view needs more pixels than the Mac's display can have, so the
    /// desktop is asked for smaller, in the same proportions, and scaled to fit.
    private(set) var displayLimited = false
    var trackpad = true
    /// The tracking speed chosen for this Mac or for every Mac: 1 is Normal.
    /// It scales relative pointer movement only, which is the movement Vicinia
    /// itself turns into pointer motion.
    @ObservationIgnored private var trackingGain: CGFloat = 1
    var keyboardShown = false
    /// Presentation state of the on-demand session toolbar (one per session).
    let toolbar: SessionToolbar
    @ObservationIgnored private weak var inputView: DesktopView?
    /// Live desktop surface currently attached to this session, used to
    /// coordinate radial overlay gesture dependencies with `DesktopView`.
    var desktopView: DesktopView? { inputView }
    @ObservationIgnored private(set) var inputEpoch: UInt64 = 0
    @ObservationIgnored private(set) var inputReady = false
    private struct QueuedInput {
        let event: RemoteInput
        let epoch: UInt64
        /// The paste this keystroke belongs to, when it waits for a clipboard.
        let paste: PendingPaste?
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let time: TimeInterval
        #endif
        /// Its paste's clipboard is still on its way.
        @MainActor var waits: Bool { paste.map { $0.allowed == nil } ?? false }
    }
    /// A paste whose keystroke waits in the queue, in its place among the
    /// other input, for the clipboard it pastes. While `allowed` is nil the
    /// queue stops at the keystroke, so input queued behind it keeps its
    /// order. True: the keystroke is sent. False: it is dropped, because the
    /// transfer did not go through.
    @MainActor private final class PendingPaste { var allowed: Bool? }
    @ObservationIgnored private var inputQueue: [QueuedInput] = []
    /// The paste whose keystroke is being queued right now (see `paste`).
    @ObservationIgnored private var pasting: PendingPaste?
    @ObservationIgnored private(set) var inputTask: Task<Void, Never>?
    @ObservationIgnored private let channel: ControlChannel?
    @ObservationIgnored private let evidenceOverride: EvidenceLog?
    @ObservationIgnored private let makeAudio: @MainActor (Bool) -> AudioPipeline
    @ObservationIgnored private let protectedDataAvailable: @MainActor () -> Bool
    @ObservationIgnored private let previews: MacPreviewStore
    /// The desktop as a still picture (tests replace the renderer's).
    @ObservationIgnored private let still: (@MainActor () async -> CGImage?)?
    @ObservationIgnored private var capturingPreview = false
    @ObservationIgnored private var inputRecovery: (id: UUID, session: HPSSSession, epoch: UInt64)?
    @ObservationIgnored private var cursor = CGPoint.zero
    @ObservationIgnored private var cursorInitialized = false
    @ObservationIgnored private var buttonMask: UInt8 = 0 {
        // Pointer lock returns only once no remote button is held.
        didSet { if (oldValue != 0) != (buttonMask != 0) { toolbar.setRemoteButtonHeld(buttonMask != 0) } }
    }
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Plain counters and bounded raw rows; formatted and written off-main by `evidenceFlush`.
    @ObservationIgnored private var inputCounts: [String: Int] = [:]
    @ObservationIgnored private var inputRows: [InputRow] = []
    @ObservationIgnored private var flushTick = 0
    @ObservationIgnored private var hudPresented = (previous: 0, last: 0)
    @ObservationIgnored private var footprint = (first: 0.0, max: 0.0, last: 0.0)

    /// UIKit event → control send completed (software dispatch time; not physical latency).
    struct InputRow: Sendable { let kind: String; let detail: Int; let event: TimeInterval; let sent: UInt64 }
    #endif

    /// Tests may inject the existing control channel and an audio pipeline
    /// with a test output; production keeps its default endpoint and device output.

    init(channel: ControlChannel? = nil, evidence: EvidenceLog? = nil, toolbar: SessionToolbar = SessionToolbar(),
         protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
         makeAudio: @escaping @MainActor (Bool) -> AudioPipeline = { AudioPipeline(enabled: $0) },
         pasteboard: (any LocalPasteboard)? = nil, slot: LiveSessionSlot? = nil,
         backgroundTime: BackgroundTime = .system, retryClock: RetryRun.Clock = .continuous,
         previews: MacPreviewStore? = nil, still: (@MainActor () async -> CGImage?)? = nil) {
        self.channel = channel
        self.previews = previews ?? .shared
        self.still = still
        self.backgroundTime = backgroundTime
        self.retryClock = retryClock
        self.evidenceOverride = evidence
        self.toolbar = toolbar
        self.makeAudio = makeAudio
        self.protectedDataAvailable = protectedDataAvailable
        self.pasteboard = pasteboard ?? SystemPasteboard()
        self.slot = slot ?? .shared
    }

    func escape() {
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let now = ProcessInfo.processInfo.systemUptime
        enqueue(.key(0xff1b, true), at: now); enqueue(.key(0xff1b, false), at: now)
        #else
        enqueue(.key(0xff1b, true)); enqueue(.key(0xff1b, false))
        #endif
    }

    private func enqueue(_ event: RemoteInput, at time: TimeInterval = 0) {
        guard inputReady, !stopped, let session else { return }
        // While the scene is revoked only the release barriers are queued:
        // they end what was held before, behind anything already queued.
        switch event {
        case .release, .pointerRelease: break
        default: guard !sceneRevokedInput else { return }
        }
        // A reset of input also ends every paste whose keys are still queued:
        // they are dropped, so the barrier is not held up behind a clipboard
        // still on its way and nothing of a paste follows the reset.
        if case .release = event { inputQueue.removeAll { $0.paste != nil } }
        if event.isMove, inputQueue.last?.event.isMove == true { inputQueue.removeLast() }
        // Momentum is synthetic: a step still waiting behind a slow connection
        // is replaced, never accumulated, so pressure can shorten inertia but
        // never deliver it as a late burst.
        if event.isMomentumStep, inputQueue.last?.event.isMomentumStep == true {
            inputQueue.removeLast()
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            inputCounts["momentumSuperseded", default: 0] += 1
            #endif
        }
        if inputQueue.count >= 512 {
            // Close admission before cancellation can re-enter this controller.
            // The crossing event and synchronous tail are discarded, never replayed.
            inputReady = false
            inputQueue.removeAll()
            buttonMask = 0
            inputRecovery = (UUID(), session, inputEpoch)
            inputOverflowNotice = .recovering
            inputView?.cancelInput()
        } else {
            switch event {
            case .release, .pointerRelease: break // system cancellation is not ordinary input
            default: if inputOverflowNotice == .recovered { inputOverflowNotice = nil }
            }
            // Only a paste's own keys wait for its clipboard. Anything else
            // emitted with them (the end of the scroll momentum that a key
            // stops) is sent whatever becomes of the transfer.
            let paste: PendingPaste? = if case .key = event { pasting } else { nil }
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            inputQueue.append(QueuedInput(event: event, epoch: inputEpoch, paste: paste, time: time))
            #else
            inputQueue.append(QueuedInput(event: event, epoch: inputEpoch, paste: paste))
            #endif
        }
        drainInput()
    }

    /// Sends what is queued, in order, on one task. The task ends at a
    /// paste's keystroke whose clipboard is still on its way and leaves it
    /// queued with everything behind it: nothing is suspended on the
    /// transfer, so whatever closes, resets or empties input meanwhile takes
    /// effect at once, on the keystroke too. The transfer's end, or a reset
    /// that removes the keystroke, starts the task again.
    private func drainInput() {
        guard inputTask == nil, inputRecovery != nil || inputQueue.first?.waits == false else { return }
        inputTask = Task { [weak self] in
            guard let self else { return }
            defer { inputTask = nil }
            while !stopped, let session = self.session {
                // Also service recovery when overflow emptied the queue. This
                // owner finishes any already-popped dispatch before the barrier.
                if let recovery = inputRecovery {
                    let recovered = await recovery.session.releaseInputForOverflow(epoch: recovery.epoch)
                    if inputRecovery?.id == recovery.id {
                        inputRecovery = nil
                        if recovered, !stopped, self.session === recovery.session,
                           inputEpoch == recovery.epoch, phase == .streaming {
                            inputReady = true
                            inputOverflowNotice = .recovered
                        }
                    }
                    continue // an obsolete completion must not erase a newer queue/recovery
                }
                guard let item = inputQueue.first, !item.waits else { break }
                inputQueue.removeFirst()
                // A paste's keystroke is sent only if its clipboard went
                // through and input is still as open as for a key typed now
                // (this session, not stopped and not recovering: checked above).
                if let paste = item.paste,
                   paste.allowed != true || !inputReady || sceneRevokedInput || item.epoch != inputEpoch { continue }
                await session.dispatchInput(item.event, epoch: item.epoch)
                #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                if inputRows.count < 4096 {
                    let event = item.event
                    var detail = 0
                    if case .buttons(_, let mask, _) = event { detail = Int(mask) }
                    inputRows.append(InputRow(kind: event.kindName, detail: detail, event: item.time, sent: DispatchTime.now().uptimeNanoseconds))
                }
                #endif
            }
        }
    }

    /// Ordinary input needs the transport ready and the owning scene not
    /// revoked; the release barriers need only the transport.
    private func eligible(_ event: ViewInput) -> Bool {
        switch event {
        case .release, .pointerRelease: inputReady
        default: inputReady && !sceneRevokedInput
        }
    }

    /// Whether `handleInput` would queue `event` now: input is open, the
    /// desktop is mapped and an absolute press lies on the desktop (or
    /// releases every held button). The view asks before applying one-shot
    /// modifiers, so an action that never becomes remote input leaves them
    /// armed and sends no modifier.
    private func admits(_ event: ViewInput) -> Bool {
        guard eligible(event), !stopped, session != nil, let t = renderer?.viewportTransform else { return false }
        switch event {
        case .button(let p, let mask, false, _): return t.desktopPoint(fromView: p) != nil || (mask == 0 && buttonMask != 0)
        case .click(let p, _, false, _): return t.desktopPoint(fromView: p) != nil
        default: return true
        }
    }

    private func handleInput(_ event: ViewInput) {
        guard eligible(event), let t = renderer?.viewportTransform else { return }
        if !cursorInitialized { cursor = CGPoint(x: t.geometry.logical.midX, y: t.geometry.logical.midY); cursorInitialized = true }
        func position(_ p: CGPoint, relative: Bool) -> Bool {
            if relative { return true }
            guard let logical = t.desktopPoint(fromView: p) else { return false }
            cursor = logical; return true
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let kind: String = switch event {
        case .absolute, .relative: "move"
        case .button: "button"
        case .click: "click"
        case .wheel(_, let phase, _): phase == .momentum || phase == .momentumEnded ? "momentum" : "wheel"
        case .key: "key"
        case .release: "release"
        case .pointerRelease: "pointerRelease"
        }
        inputCounts[kind, default: 0] += 1
        let time = inputView?.inputEventTime ?? ProcessInfo.processInfo.systemUptime
        func enqueue(_ input: RemoteInput) { self.enqueue(input, at: time) }
        #else
        func enqueue(_ input: RemoteInput) { self.enqueue(input) }
        #endif
        switch event {
        case .absolute(let p):
            guard position(p, relative: false) else { return }; enqueue(.move(cursor))
        case .relative(let d):
            let anchor = t.viewPoint(fromDesktop: cursor)
            // The chosen tracking speed, in view points; common inverse handles zoom/scale.
            let rect = t.desktopRect.intersection(t.viewport)
            let view = CGPoint(x: min(rect.maxX - 0.001, max(rect.minX, anchor.x + d.x * trackingGain)),
                               y: min(rect.maxY - 0.001, max(rect.minY, anchor.y + d.y * trackingGain)))
            guard position(view, relative: false) else { return }; enqueue(.move(cursor))
        case .button(let p, let mask, let relative, let clicks):
            // Letting go of every held button completes off the desktop too, at
            // the last position on it, so the Mac never keeps a button the device released.
            guard position(p, relative: relative) || (mask == 0 && buttonMask != 0) else { return }
            buttonMask = mask; enqueue(.buttons(cursor, mask, clicks: clicks))
        case .click(let p, let mask, let relative, let clicks):
            guard position(p, relative: relative) else { return }
            enqueue(.buttons(cursor, mask, clicks: clicks)); enqueue(.buttons(cursor, buttonMask))
        case .wheel(let delta, let phase, let continuous):
            // Precision scrolling moves remote content by the finger's travel
            // in remote logical points; wheel pulses keep one pulse per view point.
            enqueue(.scroll(cursor, ScrollMotion(points: t.desktopDelta(fromView: delta), pulses: delta,
                                                 phase: phase, continuous: continuous)))
        case .key(let s, let down): enqueue(.key(s, down))
        case .release: buttonMask = 0; enqueue(.release)
        case .pointerRelease: buttonMask = 0; enqueue(.pointerRelease)
        }
        if event.isIntentionalRemoteAction { toolbar.remoteInteraction() } // after the input was queued
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        renderer?.moveCursor(to: cursor, eventTime: time)
        #else
        renderer?.moveCursor(to: cursor)
        #endif
    }
    /// The pointer is drawn from the first desktop on, before any input, at
    /// the place the next movement or click starts from: where a lost session
    /// of this Mac left it when this is the same desktop, otherwise the
    /// desktop's centre. Nothing is sent; the Mac's own pointer stays where it is.
    private func placeCursor() {
        guard !cursorInitialized, let t = renderer?.viewportTransform else { return }
        if let left = restoring?.cursor, restoring?.local?.geometry == t.geometry, t.geometry.logical.contains(left) {
            cursor = left
        } else {
            cursor = CGPoint(x: t.geometry.logical.midX, y: t.geometry.logical.midY)
        }
        cursorInitialized = true
        renderer?.moveCursor(to: cursor)
    }
    /// Why the session could not be made or ended (nil: closed normally or still running).
    private(set) var issue: ConnectionIssue?
    /// The identity the Mac presented when it did not match the saved one (for its review only).
    var mismatchedIdentity: String? { session?.mismatchedIdentity.fingerprint }
    @ObservationIgnored private(set) var session: HPSSSession?
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    @ObservationIgnored private var streamingSince: Date?
    #endif

    @ObservationIgnored private(set) var evidence: EvidenceLog?
    @ObservationIgnored let mailbox = DesktopUpdateMailbox(recordsUpdates: EvidenceLog.measurementEnabled)
    @ObservationIgnored private let stats = RenderStats()
    @ObservationIgnored private(set) var renderer: DesktopRenderer?
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    @ObservationIgnored private var replayer: ClipReplayer?
    @ObservationIgnored private var pipeline: MediaPipeline?
    #endif

    @ObservationIgnored private var geometry: ViewportGeometry?
    @ObservationIgnored private(set) var timer: Timer?
    /// Set once by `stop()` (view closed/disconnected) or by
    /// `suspendForBackground()`: nothing may start afterwards.
    @ObservationIgnored private var stopped = false
    /// The live request this controller started with (its password is wiped
    /// here if the session never took it).
    @ObservationIgnored private var liveRequest: LiveRequest?
    /// The saved password in use, until the Mac's answer (or its absence) is known.
    @ObservationIgnored private var savedCredentialUse: SavedCredentialUse?
    /// Wiped the moment anything that admitted it ends, else stored at the first desktop.
    @ObservationIgnored private var pendingSave: PendingCredentialSave?
    /// What became of the password the person asked to save.
    @ObservationIgnored private(set) var passwordSave: PendingCredentialSave.Outcome?
    @ObservationIgnored private let backgroundTime: BackgroundTime
    /// Monotonic time for reconnection runs and for the limit of a session
    /// kept in the background.
    @ObservationIgnored private let retryClock: RetryRun.Clock
    /// How long an established session is kept while its scene is in the
    /// background, at most. Below what the system grants an app that leaves
    /// the foreground, so that the session can still end in order; the limit
    /// is the app's own because a scene can be in the background while the
    /// app is not, when the system sets none.
    static let backgroundHold: Duration = .seconds(25)
    /// The session is kept while its scene is in the background: the bounded
    /// background time it runs under and the limit that ends it.
    @ObservationIgnored private var hold: (task: BackgroundTask, limit: Task<Void, Never>)?
    /// Whether the session is being kept while its scene is in the background.
    var isHeldInBackground: Bool { hold != nil }
    /// The view of the desktop an earlier session of this Mac left, until this
    /// one presents its first desktop.
    @ObservationIgnored private var restoring: Viewport?
    /// The view of the desktop this session had when it ended.
    @ObservationIgnored private var leftViewport: Viewport?
    /// The reconnection run this session is an attempt of, or that its loss
    /// started; shown while it is under way or gave up.
    private(set) var retryRun: RetryRun?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var resizeTask: Task<Void, Never>?

    func attach(_ view: DesktopView) {
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let source = evidence ?? evidenceOverride ?? EvidenceLog()
        #else
        let source = evidence ?? evidenceOverride ?? .disabled
        #endif
        evidence = source
        do {
            renderer = try DesktopRenderer(layer: view.metalLayer, mailbox: mailbox, stats: stats, evidence: source)
        } catch {
            phaseChanged(.failed, "Renderer unavailable: \(error)")
            return
        }
        view.onGeometry = { [weak self, weak view] g in
            guard let self else { return }
            view?.cancelInput()
            geometry = g
            let limited = DisplayRequest(viewportPixels: g.usefulPixels.size, profile: profile).proportional
            if displayLimited != limited { displayLimited = limited }
            renderer?.viewportPixels = g.usefulPixels
            renderer?.displayScale = g.displayScale
            placeTransferBanner()
            evidence?.set("viewport", g.summary)
            print("[vicinia] viewport \(g.summary)")
            scheduleDisplayChange()
        }
        view.onZoom = { [weak self] factor, previous, current in
            self?.renderer?.changeZoom(by: factor, from: previous, to: current)
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            self?.recordLocalViewport()
            #endif
        }
        view.onPan = { [weak self] delta in
            self?.renderer?.changePan(by: delta)
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            self?.recordLocalViewport()
            #endif
        }
        inputView = view
        view.onWindowSceneChanged = { [weak self, weak view] scene in
            guard let self, let view, self.inputView === view else { return }
            self.updateWindowScene(scene)
        }
        view.onKeyboardShown = { [weak self] shown in self?.keyboardShown = shown }
        view.onInput = { [weak self] event in self?.handleInput(event) }
        view.admitsInput = { [weak self] event in self?.admits(event) ?? false }
        view.inputPending = { [weak self] in !(self?.inputQueue.isEmpty ?? true) }
        view.onPaste = { [weak self] providers, keys in self?.paste(providers, keys: keys) }
        view.onCopyShortcut = { [weak self] in self?.clipboard?.copyingOnMac() }
        view.onTouchDrag = { [weak self] active in self?.renderer?.showsPressIndicator = active }
        view.onToolbarToggle = { [weak self] in self?.toolbar.toggle(at: nil) }
        view.onToolbarToggleAt = { [weak self] point in self?.toolbar.toggle(at: point) }
        renderer?.onPresented = { [weak self] presentation in
            Task { @MainActor in
                guard let self, !self.stopped, let session = self.session else { return }
                await session.markPresented(presentation)
            }
        }
    }

    func setProfile(_ value: DisplayProfile) {
        profile = value
        scheduleDisplayChange()
    }

    func fit() {
        renderer?.fit()
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        recordLocalViewport()
        #endif
    }

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    private func recordLocalViewport() {
        guard let t = renderer?.viewportTransform else { return }
        evidence?.set("viewport.local", "zoom \(t.zoom) pan \(t.pan.x),\(t.pan.y); no remote resize requested")
    }
    #endif

    private func scheduleDisplayChange() {
        resizeTask?.cancel()
        // A session kept in the background asks the Mac for nothing: layout
        // passes the system makes there are not the person's, and the size
        // that holds on return is requested then.
        guard !stopped, hold == nil, let geometry, !geometry.usefulPixels.isEmpty else { return }
        let request = DisplayRequest(viewportPixels: geometry.usefulPixels.size, profile: profile)
        resizeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            // Cancelled, or kept in the background, just as the wait ended: nothing is asked.
            guard let self, !Task.isCancelled, !stopped, hold == nil, let session else { return }
            await session.requestResize(request)
        }
    }

    func start(_ source: SessionSource, window: UIWindow?) {
        // Closed before the deferred start, renderer unavailable, or the
        // reconnection this is an attempt of ended or gave up meanwhile.
        let pursued = source.live?.retryRun?.isActive ?? true
        guard !stopped, phase != .failed, pursued else {
            if let live = source.live {                 // reserved for a session that never starts
                live.password.wipe()
                live.pendingSave?.wipe()
                live.savedCredential?.resolve(.unanswered)
                if let reserved = live.claim { slot.finish(reserved) }
                if !pursued {
                    // Shown as ended, or as given up with Try Again.
                    wasLive = true
                    liveRequest = live
                    retryRun = live.retryRun
                } else {
                    live.retryRun?.end()
                }
            }
            return
        }
        if let live = source.live {
            // One live session per app, enforced here, before any side
            // effect: the request's own claim must still be the live one.
            let claim = if let reserved = live.claim { slot.holds(reserved) ? reserved : nil } else { slot.claim() }
            guard let claim else {
                // Another session holds it: nothing of this request starts or is kept.
                live.password.wipe()
                live.pendingSave?.wipe()
                live.savedCredential?.resolve(.unanswered)
                live.retryRun?.end()
                wasLive = true
                phaseChanged(.failed, issue: .sessionBusy(.otherWindow))
                return
            }
            liveClaim = claim
            liveRequest = live
            savedCredentialUse = live.savedCredential
            retryRun = live.retryRun
            retryRun?.attach(self)
            if let save = live.pendingSave {
                pendingSave = save
                // An edit or removal of the Mac, or a change of its saved password, wipes it at once.
                slot.onProfileChange(of: claim, profile: save.binding.profileID) { [weak self] in self?.wipePendingSave() }
            }
            // The identity this session may save stays owned by it until its
            // teardown has completed (usually bound when the claim was taken).
            slot.bind(trust: HostTrust.identifier(for: live.endpoint), to: claim)
        }
        UIApplication.shared.isIdleTimerDisabled = true
        holdsIdleTimer = true
        Self.idleTimerOwner = self
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let log = evidenceOverride ?? EvidenceLog(name: source.live.map { "live-\($0.endpoint.host)" }
                              ?? source.clipURL?.deletingPathExtension().lastPathComponent ?? "viewport")
        if let previous = evidence { log.set(previous.snapshotForMerge()) }
        evidence = log
        renderer?.rebind(evidence: log)
        #else
        evidence = evidenceOverride ?? .disabled
        #endif
        renderer?.start()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        lifecycleObservers.append(NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteSceneEvent("memoryWarning") }
        })
        #endif
        for name in [UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.switchControlStatusDidChangeNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.toolbar.assistiveTechnologyChanged() }
            })
        }
        let protected: [(Notification.Name, SceneSignal)] = [
            (UIApplication.protectedDataWillBecomeUnavailableNotification, .protectedDataWillBecomeUnavailable),
            (UIApplication.protectedDataDidBecomeAvailableNotification, .protectedDataDidBecomeAvailable),
        ]
        for (name, signal) in protected {
            lifecycleObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sceneObserved(signal) }
            })
        }
        if !protectedDataAvailable() { sceneState.apply(.protectedDataWillBecomeUnavailable) }
        updateWindowScene(window?.windowScene)
        if let live = source.live {
            startLive(live)
            return
        }
        toolbar.sessionEstablished(offeringHint: false) // local replay/measurement: no connection to wait for
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        guard let url = source.clipURL else {
            status = "viewport measurement"
            return
        }
        status = "loading \(url.lastPathComponent)"
        let rule = UserDefaults.standard.string(forKey: "stripe-rule").flatMap(StripeLayout.Rule.init(rawValue:))
        let loop = UserDefaults.standard.object(forKey: "loop") == nil || UserDefaults.standard.bool(forKey: "loop")
        let mailbox = self.mailbox
        // Owned like a live start-up: ending the session cancels the load, and
        // a load that finishes after the end leaves no trace of itself.
        startTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let clip = try HPSSClip.load(url)
                guard !Task.isCancelled else { return }
                let pipeline = MediaPipeline(ssrcToStripe: clip.ssrcToStripe,
                                             canvas: clip.canvas, ruleOverride: rule,
                                             mailbox: mailbox, evidence: log)
                let replayer = ClipReplayer(clip: clip, pipeline: pipeline, loop: loop)
                await MainActor.run {
                    guard let self, !self.stopped else { return }
                    log.set([
                        "clip.name": clip.name, "clip.bytes": "\(clip.byteCount)",
                        "clip.packets": "\(clip.packets.count)",
                        "clip.durationSeconds": String(format: "%.2f", clip.durationSeconds),
                        "clip.meta": clip.meta, "clip.ssrcToStripe": "\(clip.ssrcToStripe.sorted { $0.value < $1.value })",
                        "clip.canvas": clip.canvas.map { "\($0.width)x\($0.height)" } ?? "absent",
                        "clip.declaredStripes": clip.declaredStripes.map(String.init) ?? "absent",
                        "clip.events": "\(clip.events.count)",
                        "clip.stripeRuleOverride": rule?.rawValue ?? "none",
                    ])
                    self.pipeline = pipeline
                    self.replayer = replayer
                    self.status = "replaying \(clip.name) (\(String(format: "%.1f", clip.durationSeconds)) s, loop \(loop))"
                    replayer.start()
                }
            } catch {
                await MainActor.run {
                    guard let self, !self.stopped else { return }
                    log.set("clip.loadError", "\(error)")
                    self.status = "clip error: \(error)"
                }
            }
        }
        #endif
    }

    /// Close or Cancel. An intent to reconnect this session left is revoked
    /// first, before anything else.
    func stop() {
        if let resumeIntentID { slot.revokeResume(resumeIntentID) }
        retryRun?.end()
        guard !stopped else { return }
        acquirePreview(refreshing: true)                // the desktop as it is left, taken before the teardown
        end(.voluntaryClose, backgroundTask: nil)
    }

    /// The device locked, or the owning scene went to the true background
    /// with a session that is not kept there (`holdInBackground`).
    /// After the first desktop the session ends now, in order: bounded
    /// background time begins, one memory-only intent to reconnect this
    /// profile in this scene is recorded (for a saved Mac), the attempt and every feature are
    /// revoked, input admission closes, and the orderly disconnect (with the
    /// trusted input release) runs. If that time runs out first, the control
    /// connection is cut at once and the teardown is aborted fail closed; the
    /// single session stays owned until the teardown has really completed.
    /// Before the first desktop the attempt is cancelled like Cancel, with no
    /// intent. Idempotent.
    func suspendForBackground() {
        guard !stopped, let live = liveRequest, liveClaim != nil else { return }
        if let run = retryRun, run.isActive {
            // A reconnection under way ends now; it starts afresh on return.
            // Between two attempts the lost session's view is still held:
            // nothing of it keeps running in the background either.
            resumeIntentID = run.interrupt()
            end(.background, backgroundTask: nil)
            return
        }
        guard hasPresentedDesktop, ![.idle, .disconnecting, .failed].contains(phase) else {
            if resumeIntentID == nil { stop() }
            return
        }
        leaveResumeIntent(live)
        end(.background, backgroundTask: BackgroundTask(backgroundTime))
    }

    /// One memory-only intent to reconnect this session's Mac in its scene,
    /// for a saved Mac: what it was connected to, never a password.
    private func leaveResumeIntent(_ live: LiveRequest) {
        guard live.profile?.isSaved == true, let profileID = live.profile?.profileID else { return }
        let intent = LiveSessionSlot.ResumeIntent(
            scene: windowScene?.session.persistentIdentifier, profileID: profileID, endpoint: live.endpoint,
            account: live.username, identity: .current(for: live.endpoint))
        slot.recordResume(intent)
        resumeIntentID = intent.id
    }

    /// The owning scene went to the true background with the device unlocked.
    /// A session that is simply streaming is kept, for at most
    /// `backgroundHold` and under bounded background time, so that a short
    /// visit to another app returns to the same session. Kept, it does
    /// nothing for the person: the scene's revocation has already ended every
    /// feature's effects and closed input, with what was held released; here,
    /// before this returns, all drawing is held as well (no GPU work in the
    /// background), then the video (nothing is decoded), and no display
    /// change is requested. Only what keeps the connection itself goes on.
    /// It stays kept, under the same limit, until its scene is active again:
    /// coming back as far as inactive, or going back from there, changes
    /// nothing. Otherwise it ends like any session in the background, in
    /// order and leaving its intent to reconnect: when the limit is reached,
    /// when the device locks, when the Mac begins to change its display, or,
    /// cut at once, when the system's time runs out first. Lost meanwhile, it
    /// leaves the same intent (`retryAfter`). Any other session is not kept,
    /// nor is any session when the system grants no background time: it ends
    /// now (`suspendForBackground`). Idempotent.
    private func holdInBackground() {
        guard hold == nil else { return }
        guard !stopped, liveClaim != nil, let session, hasPresentedDesktop, phase == .streaming,
              retryRun?.isActive != true else { return suspendForBackground() }
        let task = BackgroundTask(backgroundTime)
        guard task.begin(expired: { [weak self] in self?.endHold(outOfTime: true) }) else { return suspendForBackground() }
        let clock = retryClock, limit = clock.now() + Self.backgroundHold
        hold = (task, Task { [weak self] in
            do { try await clock.sleep(limit) } catch { return }
            guard !Task.isCancelled else { return }     // taken up again just as the limit was reached
            self?.endHold(outOfTime: false)
        })
        resizeTask?.cancel(); resizeTask = nil
        renderer?.setHeld(true)
        let pipeline = session.pipeline
        pipeline.queue.async { pipeline.setHeld(true) }
    }

    /// The scene is active again, where the scene's own grant gives features
    /// and input back. Drawing is taken up again whatever became of the
    /// session meanwhile (the last desktop of one that was lost stays on
    /// screen). A session still kept goes on as the same session: its
    /// background time ends, its video is taken up again from a fresh
    /// picture, and the size the view has now is requested if it changed.
    private func resumeFromBackground() {
        renderer?.setHeld(false)
        guard let held = hold else { return }
        hold = nil
        held.limit.cancel()
        held.task.end()
        guard !stopped, let session else { return }
        let pipeline = session.pipeline
        pipeline.queue.async { pipeline.setHeld(false) }
        scheduleDisplayChange()
    }

    /// A kept session ends while its scene is still in the background, like
    /// any session there, under the background time it already has.
    /// `outOfTime`: that time ran out before the limit, so the connection is
    /// cut at once.
    private func endHold(outOfTime: Bool) {
        guard hold != nil, !stopped, let live = liveRequest else { return }
        leaveResumeIntent(live)
        end(.background, backgroundTask: nil, outOfTime: outOfTime)
    }

    /// A scene or protected-data notification for this session, as observed
    /// (`sceneSignal` alone only classifies): the device lock ends the
    /// session, the true background keeps it for a while or ends it, and
    /// only the scene being active again takes a kept session up again, as
    /// it does for the session's features and input.
    func sceneObserved(_ signal: SceneSignal) {
        if signal == .willDeactivate { acquirePreview(refreshing: true) }   // leaving: while the scene is still in front
        sceneSignal(signal)
        switch sceneState.activity {
        case .locked: suspendForBackground()
        case .background: holdInBackground()
        case .active: resumeFromBackground()
        case .inactive: break
        }
    }

    /// Bounded background execution time, begun once and ended exactly once.
    /// When the system says it is running out, what was asked for last runs,
    /// and the time is given back whatever that did.
    @MainActor private final class BackgroundTask {
        private let time: BackgroundTime
        private var id = UIBackgroundTaskIdentifier.invalid
        private var expired: (@MainActor @Sendable () -> Void)?
        init(_ time: BackgroundTime) { self.time = time }
        /// False: the system grants no background time.
        @discardableResult func begin(expired: @escaping @MainActor @Sendable () -> Void) -> Bool {
            self.expired = expired
            guard id == .invalid else { return true }
            id = time.begin { [weak self] in
                self?.expired?()
                self?.end()
            }
            if id == .invalid { self.expired = nil }
            return id != .invalid
        }
        func end() {
            expired = nil
            guard id != .invalid else { return }
            time.end(id)
            id = .invalid
        }
    }

    /// `backgroundTask`: the background time the teardown runs under (a kept
    /// session's own goes on instead). `outOfTime`: that time has already
    /// run out, so the teardown fails closed at once.
    private func end(_ reason: RevocationReason, backgroundTask: BackgroundTask?, outOfTime: Bool = false) {
        let backgroundTask = hold?.task ?? backgroundTask
        hold?.limit.cancel()
        hold = nil
        stopped = true
        // The connection attempt is revoked first, before anything else ends and
        // before the session hears of the close: from here on no identity is
        // saved and no late sign-in result lets the session continue.
        session?.trustGate.revoke()
        // A saved password not yet answered for is not a rejection.
        savedCredentialUse?.resolve(.unanswered)
        savedCredentialUse = nil
        wipePendingSave()
        if !liveSessionCreated { liveRequest?.password.wipe() }  // never handed to a session
        // Feature effects end next; the input release and the teardown below
        // are unchanged.
        lifetime?.end(reason)
        clipboardSendShown = false
        filePickerShown = false
        transfersShown = false
        toolbar.sessionEnded()
        inputReady = false
        inputRecovery = nil
        inputOverflowNotice = nil
        inputQueue.removeAll()
        buttonMask = 0
        inputView?.cancelInput()
        startTask?.cancel()                             // pending startup: no late connection
        startTask = nil
        resizeTask?.cancel(); resizeTask = nil
        timer?.invalidate()
        timer = nil
        for observer in lifecycleObservers { NotificationCenter.default.removeObserver(observer) }
        lifecycleObservers = []
        removeSceneObservers()
        leftViewport = viewport                         // before the renderer lets go of the desktop
        renderer?.stop()
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let flush = evidenceFlush()
        #endif
        let claim = liveClaim, slot = self.slot
        if let claim { slot.beginTeardown(claim) }
        if let session {
            self.session = nil
            let cut: @MainActor @Sendable () -> Void = { [weak backgroundTask] in
                Self.failClosed(session)
                backgroundTask?.end()
            }
            backgroundTask?.begin(expired: cut)
            Task {
                await session.disconnect()
                if let claim { slot.finish(claim) }   // teardown complete: a successor may bind media
                backgroundTask?.end()
                #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                flush()
                #endif
            }
            if outOfTime { cut() }
        } else {
            backgroundTask?.end()
            if let claim { slot.finish(claim) }       // no session was created
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            if let replayer { replayer.stop(then: flush) }
            else { flush() }
            #endif
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        replayer = nil
        pipeline = nil
        #endif
        releaseIdleTimer()
    }

    /// Out of background time: fail closed now, without a release over a
    /// connection being cut. The single session stays owned: the teardown's
    /// media and audio cleanup has not completed.
    private static func failClosed(_ session: HPSSSession) {
        session.cancelControlImmediately()
        Task { await session.forceAbortTeardown() }
    }

    /// Lets the screen sleep again, once: when the session's phase becomes
    /// terminal or when it is closed, whichever comes first, so a failure
    /// left on screen does not keep the device awake. A request that was
    /// refused never took the setting, and a session that is no longer the
    /// last to have taken it leaves it to that one.
    private func releaseIdleTimer() {
        guard holdsIdleTimer else { return }
        holdsIdleTimer = false
        guard Self.idleTimerOwner === self else { return }
        Self.idleTimerOwner = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func tick() {
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        // Scripted physical tests: `-autodisconnect <s>` = normal teardown after s seconds of streaming.
        if phase == .streaming {
            if streamingSince == nil { streamingSince = Date() }
            let limit = UserDefaults.standard.double(forKey: "autodisconnect")
            if limit > 0, let since = streamingSince, Date().timeIntervalSince(since) >= limit, session != nil {
                evidence?.set("session.autodisconnect", "after \(limit) s of streaming")
                status = "disconnected automatically after \(Int(limit)) s"
                stop()
                return
            }
        }
        #endif
        if let session, phase == .streaming { Task { await session.pollCursor() } }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        // Main run loop: counters and short strings only. Distributions, JSON
        // and file I/O run on the evidence queue, once a second.
        flushTick += 1
        if flushTick % 2 == 0 {
            if let mb = DeviceInfo.footprintMB {            // one syscall a second; growth is judged from first/max/last
                footprint = (footprint.first == 0 ? mb : footprint.first, max(footprint.max, mb), mb)
                let f = footprint
                evidence?.deferred { $0.set("memory.footprintMB", String(format: "first %.1f max %.1f last %.1f", f.first, f.max, f.last)) }
            }
            pipeline?.queue.async { [pipeline] in pipeline?.publishEvidence() }
            evidenceFlush()()
        }
        let v = stats.counters
        let lastSecond = v.newDesktopsPresented - hudPresented.previous     // two 0.5 s ticks
        hudPresented = (hudPresented.last, v.newDesktopsPresented)
        let e = evidence
        evidence?.set("pointer.locked", String(inputView?.window?.windowScene?.pointerLockState?.isLocked ?? false))
        hud = [
            "Vicinia — \(status)",
            "Session: \(phase.rawValue)  host key \(e?.value("auth.hostKeyFingerprint")?.prefix(16) ?? "-")",
            "HW decode: required=\(e?.value("decoder.requireHardwareAcceleratedVideoDecoder") ?? "-") "
                + "using=\(e?.value("decoder.usingHardwareAcceleratedVideoDecoder") ?? "-")",
            "Output: \(e?.value("output.pixelFormat") ?? "-") \(e?.value("output.size") ?? "") "
                + "444=\(e?.value("output.chroma444FullResolution") ?? "-")",
            "Display: \(e?.value("display.layout") ?? e?.value("layout") ?? "-")"
                + (geometry.map { DisplayRequest(viewportPixels: $0.usefulPixels.size, profile: profile).proportional } == true
                   ? " — proportional fit within host bounds" : ""),
            "New desktops presented: \(v.newDesktopsPresented) (\(lastSecond)/s)  ticks \(v.displayTicks)",
            "Viewport: \(geometry?.summary ?? "-")",
            "Keyboard: \(e?.value("keyboard.host") ?? "unknown")  pointer lock \(e?.value("pointer.locked") ?? "unknown")",
            "Audio: \(audioState.map { "\($0)" } ?? "-")",
        ]
        #endif
    }

    private func startLive(_ request: LiveRequest) {
        // The Mac's own pointer and display choices, else the global defaults,
        // else the features' defaults. Changed during the session, they stay
        // session-only.
        let chosen = (request.profile?.preferences ?? ProfilePreferences()).resolved(over: request.profile?.defaults ?? ProfilePreferences())
        if let pointer = chosen.pointer { trackpad = pointer.mode == .trackpad }
        trackingGain = chosen.tracking?.speed.gain ?? 1
        if let display = chosen.display { profile = display.profile == .moreSpace ? .moreSpace : .retina }
        // A reconnection goes on with the view of the desktop the lost
        // session had: its display choice and pointer mode from the start,
        // its zoom, pan and pointer position on the first desktop, if that
        // is the same desktop.
        if restoring?.profileID != request.profile?.profileID { restoring = nil }
        if let restoring {
            profile = restoring.display
            trackpad = restoring.trackpad
            renderer?.restoring = restoring.local
        }
        wasLive = true
        phase = .connecting
        status = "preparing display"
        guard let log = evidence else { return }
        let mailbox = self.mailbox
        startTask = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                guard let self, !Task.isCancelled else { return }
                guard awaitsLandscape else { break }
                if let g = geometry, g.interfaceOrientation.hasPrefix("landscape") { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, !Task.isCancelled, !stopped else { return }
            // A predecessor still tearing down owns the fixed media ports: wait,
            // bounded; a teardown that does not complete is an explicit failure.
            let predecessorsDone = await slot.awaitPredecessors()
            guard !Task.isCancelled, !stopped else { return }
            startTask = nil
            guard predecessorsDone else {
                phaseChanged(.failed, issue: .sessionBusy(.previousClosing))
                return
            }
            guard let g = geometry else {
                phaseChanged(.failed, "Display setup is unavailable.")
                return
            }
            // A reconnection attempt opens within what remains of its run's budget, and not at all once it is spent.
            var openTimeout: Duration?
            if let run = request.retryRun {
                guard run.isActive, let remaining = run.openTimeout else {
                    abandonRetryAttempt()
                    return
                }
                openTimeout = remaining
            }
            let display = DisplayRequest(viewportPixels: g.usefulPixels.size, profile: profile)
            let audio = startAudio(request.profile)
            let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: mailbox,
                                         evidence: log, avClock: audio.avClock)
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            self.pipeline = pipeline
            #endif
            var config = SessionConfiguration(
                host: request.endpoint.host, port: request.endpoint.port, username: request.username,
                logicalWidth: display.logicalWidth, logicalHeight: display.logicalHeight, hidpiScale: Double(profile.scale),
                hardwareModel: DeviceInfo.machine, osBuild: DeviceInfo.osBuild, osVersion: DeviceInfo.osVersion)
            // Requested whenever this device can play it: switching audio on or off
            // in the session then needs no new offer, which would interrupt video and input.
            config.audio = audio.canPlay ? .requested : .suppressed
            // The connection is the Mac's own choice: the settings for every Mac never decide it.
            config.mode = request.profile?.preferences.connectionMode ?? .localNetwork
            if let openTimeout { config.openTimeout = openTimeout }
            log.set("session.request", "\(request.endpoint.host) \(display.summary)")
            let session = HPSSSession(
                config: config, password: request.password, pipeline: pipeline, evidence: log, channel: channel, audio: audio,
                onPhase: { [weak self] phase, detail, issue in
                    Task { @MainActor in self?.phaseChanged(phase, detail, issue: issue) }
                })
            self.session = session
            liveSessionCreated = true
            let clipboard = startClipboard(session)
            let fileReader = startFiles(session).map {
                FileTransfers.reader(engine: $0.engine, owner: $0, gate: session.accessoryGate)
            }
            let claim = liveClaim, slot = self.slot
            Task { [weak self, weak clipboard, session] in
                await session.bindClipboard { [weak clipboard] event in
                    Task { @MainActor in clipboard?.handle(event) }
                }
                if let fileReader { await session.bindFiles(fileReader) }
                await session.bindInput(epoch: { [weak self, weak session] epoch, ready in
                    Task { @MainActor in
                        guard let self, let session, !self.stopped, self.session === session,
                              epoch >= self.inputEpoch else { return }
                        if ready, [.idle, .disconnecting, .failed].contains(self.phase) { return }
                        if ready, self.inputRecovery?.epoch == epoch { return }
                        self.inputRecovery = nil
                        self.inputEpoch = epoch; self.inputReady = ready
                        self.inputQueue.removeAll(); self.buttonMask = 0
                        if ready, self.inputOverflowNotice != nil { self.inputOverflowNotice = .recovered }
                        if !ready { self.inputView?.cancelInput(); self.cursorInitialized = false }
                    }
                }, cursor: { [weak self] image, visible in
                    Task { @MainActor in self?.renderer?.setCursor(image, visible: visible) }
                })
                await session.bindMediaStall { [weak self] seconds in
                    Task { @MainActor in
                        guard let self, self.phase == .streaming || seconds == nil else { return }
                        self.mediaStalledSeconds = seconds
                    }
                }
                await session.run()
                await session.awaitTeardown()
                if let claim { slot.finish(claim) }     // also after a failure, without waiting for Close
            }
        }
    }

    /// A phase the session reports. An ended session only ends: progress
    /// reported late, by a step that was still in flight when it ended or
    /// was closed, changes nothing.
    func phaseChanged(_ p: SessionPhase, _ detail: String = "", issue: ConnectionIssue? = nil) {
        if hasEnded, ![.idle, .disconnecting, .failed].contains(p) { return }
        phase = p
        resolveSavedCredential(after: p, issue: issue)
        if p == .streaming, let run = retryRun {
            run.connected()
            retryRun = nil
        }
        if p == .failed, let issue, !stopped { retryAfter(issue) }
        if hold != nil, ![.streaming, .idle, .disconnecting, .failed].contains(p) {
            // The Mac began to change its display while the session is kept
            // in the background, where the new desktop could not be shown in
            // time: the session ends there now, to reconnect on return.
            endHold(outOfTime: false)
            return
        }
        if [.idle, .disconnecting, .failed].contains(p) {
            if let held = hold {
                // It ended by itself while kept: its background time lasts
                // until its teardown has completed. If that time runs out
                // first, the teardown fails closed, as for any session that
                // ends in the background.
                hold = nil
                held.limit.cancel()
                if let ending = session {
                    held.task.begin { Self.failClosed(ending) }
                    Task {
                        await ending.awaitTeardown()
                        held.task.end()
                    }
                } else {
                    held.task.end()
                }
            }
            wipePendingSave()                           // ended before its first desktop, or after it was saved
            releaseIdleTimer()                          // nothing is watched any more, even while the outcome stays on screen
            lifetime?.end(.sessionEnded)
            clipboardSendShown = false
            filePickerShown = false
            if let liveClaim {
                slot.beginTeardown(liveClaim)                  // freed once teardown completes
                if !liveSessionCreated { slot.finish(liveClaim) } // failed before any session: nothing to tear down
            }
            inputReady = false
            inputRecovery = nil
            inputQueue.removeAll()
            inputOverflowNotice = nil
            toolbar.sessionEnded()
        }
        if p != .streaming { mediaStalledSeconds = nil }
        if p == .streaming {
            // Successful establishment = the first presented desktop of this session.
            if !hasPresentedDesktop, !stopped {
                toolbar.sessionEstablished(offeringHint: wasLive)
                // A session the person started with Mac audio off is told how
                // to turn it on; an attempt of an automatic reconnection never is.
                if liveRequest?.retryRun == nil, !audioEnabled, audio?.canPlay == true { toolbar.audioIsOff() }
                let saving = pendingSave
                pendingSave = nil
                // A new Mac whose password is saved is saved with it, in one change.
                if saving == nil || profileBinding?.isNew != true { profileBinding?.recordSuccessfulConnection() }
                lifetime?.sessionEstablished()
                if let saving { savePassword(saving) }
            }
            placeCursor()
            placeTransferBanner()
            restoring = nil                             // from here on the view is this session's own
            hasPresentedDesktop = true
            scheduleDisplayChange()
            acquirePreview()
        }
        if p == .idle, status.hasPrefix("disconnected") { return }       // keep the reason
        if let issue {
            self.issue = issue
            status = issue.message
            print("[vicinia] session \(p.rawValue): \(issue.code)")       // classification only
            return
        }
        status = detail.isEmpty ? p.rawValue : "\(p.rawValue): \(detail)"
        print("[vicinia] session \(status)")
    }

    private func wipePendingSave() {
        pendingSave?.wipe()
        pendingSave = nil
    }

    /// Stores the password the person asked to save, now that the Mac
    /// accepted it and the first desktop appeared, while this session still
    /// holds. A new Mac is saved with it, or without it when it is not saved.
    private func savePassword(_ pending: PendingCredentialSave) {
        let claim = liveClaim, slot = self.slot, available = protectedDataAvailable
        Task { [weak self] in
            let outcome = await pending.save { [weak self] in
                guard let self, let claim else { return false }
                return !stopped && slot.holds(claim) && available()
            }
            let saved = if case .saved = outcome { true } else { false }
            if !saved, pending.binding.isNew { pending.binding.recordSuccessfulConnection() }
            self?.passwordSave = outcome
            self?.acquirePreview()                      // a new Mac is saved only now
        }
    }

    /// The catalog preview of this session's saved Mac: taken from the first
    /// desktop this session presents when the Mac has none, and again
    /// (`refreshing`) when the person closes the session or its scene is
    /// about to stop being active. Never on a timer. The picture is taken
    /// only while this session holds a presented desktop in an active scene;
    /// its off-screen pass is committed in this turn, before any teardown,
    /// which does not wait for it. It is kept only if, when it is ready, no
    /// later capture of this Mac has begun and its preview was not given up
    /// meanwhile (the profile edited or removed, its identity repaired). A
    /// failure changes nothing: the session goes on or ends as it would, and
    /// the earlier preview stays.
    private func acquirePreview(refreshing: Bool = false) {
        guard !capturingPreview, !stopped, phase == .streaming, sceneState.activity == .active,
              let binding = profileBinding, binding.isSaved, binding.isCurrent(),
              let claim = liveClaim, slot.holds(claim) else { return }
        let id = binding.profileID, previews = self.previews, still = self.still
        guard refreshing || previews.revisions[id] == nil else { return }
        let capture = previews.beginCapture(of: id)
        capturingPreview = true                         // set before the task: it may finish in this very turn
        Task.immediate { [weak self] in
            defer { self?.capturingPreview = false }
            let image: CGImage?
            if let still { image = await still() } else { image = await self?.renderer?.still() }
            if let image { await previews.save(image, for: id, capture: capture) }
        }
    }

    /// A loss of this session: the run it is an attempt of goes on; otherwise
    /// an established session of a saved Mac lost while its window is in use
    /// starts one, and one lost while it was kept in the background leaves
    /// its intent to reconnect on return, as if it had ended there. A first
    /// connection is never retried.
    private func retryAfter(_ issue: ConnectionIssue) {
        if let run = retryRun {
            run.failed(issue)
            return
        }
        if hold != nil, let live = liveRequest, issue.isRecoverable(inRetryRun: false) {
            leaveResumeIntent(live)
            return
        }
        guard let live = liveRequest, let reconnect = live.reconnect, live.profile?.isSaved == true,
              let profileID = live.profile?.profileID,
              Self.startsRetryRun(established: hasPresentedDesktop, issue: issue,
                                  sceneActive: sceneState.activity == .active) else { return }
        let intent = LiveSessionSlot.ResumeIntent(
            scene: windowScene?.session.persistentIdentifier, profileID: profileID, endpoint: live.endpoint,
            account: live.username, identity: .current(for: live.endpoint))
        let run = RetryRun(intent: intent, slot: slot, clock: retryClock, reconnect: reconnect)
        retryRun = run
        run.failed(issue)
    }

    nonisolated static func startsRetryRun(established: Bool, issue: ConnectionIssue, sceneActive: Bool) -> Bool {
        established && sceneActive && issue.isRecoverable(inRetryRun: false)
    }

    /// The reconnection budget ran out before this attempt presented a
    /// desktop: it is revoked now and torn down; its view shows the outcome.
    func abandonRetryAttempt() {
        guard !stopped else { return }
        end(.sessionEnded, backgroundTask: nil)
    }

    /// Try Again, once the reconnection gave up: a new run, with its own
    /// budget, makes its first attempt now.
    func tryAgain() {
        guard let run = retryRun, run.state == .exhausted, let reconnect = liveRequest?.reconnect else { return }
        let again = RetryRun(intent: run.intent, slot: slot, clock: retryClock, reconnect: reconnect)
        retryRun = again
        again.start()
    }

    /// The person's view of the desktop in a session: the display choice and
    /// the pointer mode, and the zoom, the pan and the pointer's place with
    /// the desktop they were made on. Local metadata only: nothing of the
    /// desktop's content, and nothing that is sent.
    struct Viewport: Equatable {
        let profileID: UUID?
        let display: DisplayProfile
        /// Trackpad (true) or Direct, as the session had it last.
        let trackpad: Bool
        let local: DesktopRenderer.LocalViewport?
        /// Where the pointer was drawn, on the desktop of `local`.
        let cursor: CGPoint?
    }

    /// This session's view of its desktop; before its first desktop, the one
    /// it was given to restore, so that it passes through an attempt that
    /// never got that far.
    private var viewport: Viewport? {
        guard hasPresentedDesktop else { return restoring }
        return Viewport(profileID: liveRequest?.profile?.profileID, display: profile, trackpad: trackpad,
                        local: renderer?.localViewport, cursor: renderer?.cursorPoint)
    }

    /// A successor replaced this ended session's view: closing this one no
    /// longer ends the reconnection the successor continues. Returns the view
    /// of the desktop the successor restores: only for an attempt of a
    /// reconnection of the same Mac, never for anything else presented over
    /// an ended session.
    func handOver(to successor: LiveRequest?) -> Viewport? {
        retryRun = nil
        guard let left = leftViewport ?? viewport, successor?.retryRun != nil,
              let profileID = successor?.profile?.profileID, left.profileID == profileID else { return nil }
        return left
    }

    /// Before the start: the view of the desktop an earlier session of this
    /// Mac left. Its display choice and pointer mode apply from the start; its
    /// zoom, pan and pointer position only to the first desktop this session
    /// shows, once it has signed in, and only if that is the same desktop.
    func restore(_ viewport: Viewport) {
        guard !wasLive, !stopped else { return }
        restoring = viewport
    }

    /// A saved password is answered for by the first phase after
    /// authentication (accepted) or by the session's end: refused only when
    /// the Mac rejected it, otherwise unanswered.
    private func resolveSavedCredential(after p: SessionPhase, issue: ConnectionIssue?) {
        guard let use = savedCredentialUse else { return }
        switch p {
        case .connecting, .rfbHandshake, .authenticating: return
        case .failed where issue == .authenticationFailed: use.resolve(.rejected)
        case .idle, .disconnecting, .failed: use.resolve(.unanswered)
        default: use.resolve(.accepted)
        }
        savedCredentialUse = nil
    }

    // MARK: Mac audio and session lifetime

    /// One lifetime and one audio pipeline per live session; audio is
    /// registered with the lifetime, so every revocation stops and flushes it.
    private func startAudio(_ binding: ProfileBinding?) -> AudioPipeline {
        profileBinding = binding
        preferences = binding?.preferences ?? ProfilePreferences()
        defaultPreferences = binding?.defaults ?? ProfilePreferences()
        audioEnabled = preferences.resolved(over: defaultPreferences).audio?.enabled ?? AudioPipeline.defaultEnabled
        let lifetime = SessionLifetime(profileID: binding?.profileID ?? UUID(), scene: sceneState)
        let audio = makeAudio(audioEnabled)
        let clock = audio.avClock
        renderer?.onVideoPresented = { clock.videoPresented(offer: $0, generation: $1, timestamp: $2, nanos: $3) }
        audio.bind { [weak self, weak audio] state in
            DispatchQueue.main.async {
                guard let self, let audio, self.audio === audio, !self.stopped else { return }
                self.audioState = state
            }
        }
        lifetime.register("audio", grant: { audio.authorize($0) },
                          revoke: { _ in audio.revoke() }, end: { audio.terminate() })
        self.lifetime = lifetime
        self.audio = audio
        return audio
    }

    /// Plays or stops the Mac's audio in this session and saves the choice for
    /// this Mac. Turning it on reminds the person to turn it off again when
    /// it is no longer needed.
    func setAudioEnabled(_ on: Bool) {
        guard audio != nil, !stopped else { return }
        audioEnabled = on
        audio?.setEnabled(on)
        preferences.audio = AudioPreference(enabled: on)
        profileBinding?.save(ProfilePreferences(audio: preferences.audio))
        toolbar.audioChosen(on)
    }

    // MARK: shared clipboard

    /// One bridge per live session, registered with the lifetime like audio:
    /// grants open the session's accessory gate, every revocation closes it
    /// first (nothing more is sealed), then drops queued clipboard writes.
    private func startClipboard(_ session: HPSSSession) -> ClipboardBridge? {
        guard let lifetime else { return nil }
        let gate = session.accessoryGate
        let local = pasteboard
        let bridge = ClipboardBridge(
            automaticSync: preferences.resolved(over: defaultPreferences).clipboard?.automaticSync ?? ClipboardBridge.defaultAutomaticSync,
            pasteboard: local,
            send: { [weak session] message, authorization in
                await session?.sendAccessory(message, token: authorization.accessoryToken, producer: .clipboard) ?? .unavailable
            },
            saveAutomaticSync: { [weak self] on in self?.saveClipboardPreference(on) })
        lifetime.register("clipboard", grant: { authorization in
            gate.grant(authorization.accessoryToken)
            bridge.grant(authorization)
        }, revoke: { [weak session] reason in
            gate.revoke()
            bridge.revoke(reason)
            Task { await session?.purgeAccessories() }
        }, end: { [weak session] in
            gate.revoke()
            bridge.end()
            Task { await session?.purgeAccessories() }
        })
        clipboard = bridge
        return bridge
    }

    // MARK: file copy

    /// One owner per live session, registered with the lifetime like the
    /// clipboard: it shares the session's accessory gate and revocation path.
    private func startFiles(_ session: HPSSSession) -> FileTransfers? {
        guard let lifetime else { return nil }
        let gate = session.accessoryGate
        let files = FileTransfers(port: .session(session))
        lifetime.register("files", grant: { authorization in
            gate.grant(authorization.accessoryToken)
            files.grant(authorization)
        }, revoke: { [weak session] reason in
            gate.revoke()
            files.revoke(reason)
            Task { await session?.purgeAccessories() }
        }, end: { [weak session] in
            gate.revoke()
            files.end()
            Task { await session?.purgeAccessories() }
        })
        self.files = files
        return files
    }

    func presentFilePicker() {
        guard files?.isAuthorized == true, !stopped else { return }
        filePickerShown = true
    }

    /// The picker's callback: the system copies exist only until it returns.
    func sendFiles(_ urls: [URL]) {
        filePickerShown = false
        guard !stopped else { return }
        files?.upload(urls)
    }

    func presentTransfers() {
        guard files != nil, !stopped else { return }
        transfersShown = true
    }

    /// Space above the file-transfer banner: it lies a little below the
    /// Mac's menu bar as the desktop is shown whole, so the menu bar stays
    /// readable. The banner belongs to the session view, not to the desktop:
    /// it does not follow a local zoom or pan. Kept as a value of its own, so
    /// that a banner on screen moves when it changes: with the view's
    /// geometry, and with each desktop the Mac's display change presents.
    private(set) var transferBannerInset = SessionController.transferBannerGap
    private func placeTransferBanner() {
        let inset = (renderer?.viewportTransform?.menuBarBottom ?? 0) + Self.transferBannerGap
        if transferBannerInset != inset { transferBannerInset = inset }
    }
    static let transferBannerGap: CGFloat = 8

    private func saveClipboardPreference(_ on: Bool) {
        preferences.clipboard = ClipboardPreference(automaticSync: on)
        profileBinding?.save(ProfilePreferences(clipboard: preferences.clipboard))
    }

    /// Whether a paste on the desktop first brings this device's clipboard to
    /// the Mac: the desktop view then takes ⌘V as the system's Paste command
    /// and offers a Paste key above the on-screen keyboard.
    var pasteBringsClipboard: Bool { !stopped && clipboard?.pasteBringsClipboard == true }

    /// The user's paste on the desktop: ⌘V on a hardware keyboard, or the
    /// Paste key. `providers` are the clipboard's items when the system's
    /// paste control handed them over; otherwise they are read here, inside
    /// the system's paste action, and only if the bridge needs them. `keys`
    /// emits the Mac's paste keystroke: it is queued in its place among the
    /// other input and waits there for the clipboard it pastes, so nothing
    /// typed after the paste overtakes it and a transfer that did not go
    /// through pastes nothing. A reset of input meanwhile drops it. A paste
    /// that input would not take brings nothing over.
    private func paste(_ providers: [NSItemProvider]?, keys: () -> Void) {
        guard admits(.key(0x76, true)) else { return }
        switch clipboard?.paste({ providers ?? pasteboard.itemProviders() }) ?? .now {
        case .now: keys()
        case .after(let transfer):
            let paste = PendingPaste()
            pasting = paste
            keys()
            pasting = nil
            Task { [weak self] in
                paste.allowed = await transfer.value
                self?.drainInput()
            }
        case .declined: break
        }
    }

    /// Send local: shows the system paste control, which needs no paste permission.
    func presentClipboardSend() {
        guard clipboard != nil, !stopped else { return }
        clipboardSendShown = true
    }

    func sendClipboard(_ providers: [NSItemProvider]) {
        clipboardSendShown = false
        guard !stopped else { return }
        clipboard?.sendManual(providers)
    }

    /// Receive current Mac.
    func receiveClipboard() {
        guard !stopped else { return }
        clipboard?.receiveManual()
    }

    /// Automatic sync for this session, saved for this Mac.
    func setClipboardAutomaticSync(_ on: Bool) {
        guard !stopped else { return }
        clipboard?.setAutomaticSync(on)
    }

    /// Silences playback for this session only; the stream and its timing continue.
    func setAudioMuted(_ on: Bool) {
        guard audio != nil, !stopped else { return }
        audioMuted = on
        audio?.setMuted(on)
    }

    /// After an interruption or a local audio failure.
    func resumeAudio() {
        guard !stopped else { return }
        audio?.resume()
    }

    /// The view may attach after start, detach or move to another scene.
    /// App notifications are a temporary fallback before the first attachment.
    func updateWindowScene(_ scene: UIWindowScene?) {
        guard !stopped else { return }
        removeSceneObservers()
        windowScene = scene
        hasAttachedScene = hasAttachedScene || scene != nil
        let activity: SceneActivity
        if let scene { activity = SceneActivity(scene.activationState) }
        else if hasAttachedScene { activity = .background }
        else {
            switch UIApplication.shared.applicationState {
            case .active: activity = .active
            case .inactive: activity = .inactive
            default: activity = .background
            }
        }
        // Only protected-data availability can clear an observed lock.
        sceneState = SceneState(activity, protectedDataAvailable: !sceneState.locked)
        propagateScene()
        if sceneState.activity == .active { resumeFromBackground() }    // the view moved to a scene in use
        guard scene != nil || !hasAttachedScene else { return }
        let signals: [(Notification.Name, SceneSignal)] = scene != nil ? [
            (UIScene.willDeactivateNotification, .willDeactivate), (UIScene.didEnterBackgroundNotification, .didEnterBackground),
            (UIScene.willEnterForegroundNotification, .willEnterForeground), (UIScene.didActivateNotification, .didActivate),
        ] : [
            (UIApplication.willResignActiveNotification, .willDeactivate), (UIApplication.didEnterBackgroundNotification, .didEnterBackground),
            (UIApplication.willEnterForegroundNotification, .willEnterForeground), (UIApplication.didBecomeActiveNotification, .didActivate),
        ]
        for (name, signal) in signals {
            sceneObservers.append(NotificationCenter.default.addObserver(forName: name, object: scene, queue: .main) { [weak self, weak scene] _ in
                MainActor.assumeIsolated {
                    guard let self, self.windowScene === scene, scene != nil || !self.hasAttachedScene else { return }
                    self.sceneObserved(signal)
                }
            })
        }
    }

    private func removeSceneObservers() {
        for observer in sceneObservers { NotificationCenter.default.removeObserver(observer) }
        sceneObservers.removeAll()
    }

    private func propagateScene() {
        // True background or the device lock revokes ordinary input until the
        // scene is active again, as for the session's features; transient
        // inactivity changes nothing. Entering it ends everything held from
        // the view, as focus loss does, once however many signals overlap;
        // admission closes first, so nothing the cancellation calls back gets
        // in. Leaving it forgets what the view kept meanwhile (an armed
        // modifier) before admission opens, so none of it applies after the
        // return. Transport readiness alone never ends it.
        let revoked = sceneState.activity == .background || sceneState.activity == .locked
        if revoked, !sceneRevokedInput {
            sceneRevokedInput = true
            inputView?.cancelInput()
        } else if sceneRevokedInput, sceneState.activity == .active {
            inputView?.cancelInput()
            sceneRevokedInput = false
        }
        let active = sceneState.activity == .active
        mailbox.setDisplayActive(active)
        toolbar.setSceneActive(active)
        lifetime?.updateScene(sceneState)
    }

    /// Classification only here: transient inactivity changes nothing, true
    /// background or device lock revokes, a return to active re-authorizes a
    /// session that is still valid.
    func sceneSignal(_ signal: SceneSignal) {
        guard !stopped else { return }
        sceneState.apply(signal)
        propagateScene()
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        switch signal {
        case .willDeactivate: noteSceneEvent("resignActive")
        case .didEnterBackground: noteSceneEvent("background")
        case .willEnterForeground: noteSceneEvent("foreground")
        case .didActivate: noteSceneEvent("active")
        default: break
        }
        #endif
    }

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    private func noteSceneEvent(_ label: String) {
        guard lifecycleEvents.count < 64 else { return }
        lifecycleEvents.append("\(label)@\(DispatchTime.now().uptimeNanoseconds)")
        evidence?.set("lifecycle.events", lifecycleEvents.joined(separator: " "))
    }
    #endif

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Captures the main-actor counters by value and returns the work that
    /// summarises, appends the raw trace and writes the file; that work always
    /// runs on the evidence queue, in order with every other evidence update.
    private func evidenceFlush() -> @Sendable () -> Void {
        guard let log = evidence, let output = log.output else { return {} }
        let stats = self.stats, mailbox = self.mailbox
        let counts = inputCounts, rows = inputRows
        inputRows.removeAll(keepingCapacity: true)
        return {
            log.deferred { log in
                log.set(Dictionary(uniqueKeysWithValues: counts.map { ("input.ui." + $0.key, String($0.value)) }))
                Self.writeRenderEvidence(stats: stats, mailbox: mailbox, inputRows: rows, traceURL: output.traceURL, into: log)
                log.write()
            }
        }
    }

    /// Evidence queue only.
    nonisolated private static func writeRenderEvidence(stats: RenderStats, mailbox: DesktopUpdateMailbox,
                                                        inputRows: [InputRow], traceURL: URL, into log: EvidenceLog) {
        let (c, fresh, v) = stats.collect()
        // Raw rows: U = desktop update, C = cursor (`CursorSample`), I = input (outcome = kind,
        // members = button mask, arrival = UIKit event, commit = control send completed).
        log.appendTrace(mailbox.drainRecords().map(\.csv)
            + fresh.cursor.map(\.csv)
            + inputRows.map { "I,\($0.kind),,,,\($0.detail),,,\(UInt64($0.event * 1e9)),,,,,\($0.sent),,,,," })
        let intervals = zip(v.presentedTimes.dropFirst(), v.presentedTimes).map { ($0 - $1) * 1000 }
        var rate = "n/a"
        if let f = v.presentedTimes.first, let l = v.presentedTimes.last, l > f {
            rate = String(format: "%.2f", Double(v.presentedTimes.count - 1) / (l - f))
        }
        let refresh = percentile(v.refreshIntervals, 50).map { String(format: "%.2f Hz", 1 / $0) } ?? "n/a"
        let m = mailbox.counters
        log.set([
            "present.newDesktops": "\(c.newDesktopsPresented)",
            "present.newDesktopsPerSecond": rate,
            "present.repeatedUpdatePresentations": "\(c.repeatedUpdatePresentations)",
            "present.obsoleteSnapshotsDropped": "\(c.obsoleteSnapshotsDropped)",
            "present.intervalMs": distribution(intervals),
            "present.decoderSubmitToPresentMs": distribution(v.submitToPresentMs),
            "present.arrivalToPresentMs": distribution(v.arrivalToPresentMs),
            "present.displayTicks": "\(c.displayTicks)",
            "present.medianRefresh": refresh,
            "present.skippedGPUBusy": "\(c.skippedGPUBusy)",
            "present.lateDrawsMissed": "\(c.lateDrawsMissed)",
            "present.lateDrawsShortened": "\(c.lateDrawsShortened)",
            "present.withoutPresentedTime": "\(c.presentationsWithoutTime)",
            "present.replacedWhileWaiting": "\(c.replacedWhileWaiting)",
            "present.supersededBeforePresent": "\(m.supersededUnpresented)",
            "present.heldForPacing": "\(m.heldForPacing)",
            "cursor.eventToPresentMs": distribution(v.cursor.map { ($0.presented - $0.event) * 1000 }),
            "cursor.drawsWithoutPresentedTime": "\(c.cursorDrawsWithoutTime)",
            "cursor.eventToHandledMs": distribution(v.cursor.map { Double($0.handled) / 1e6 - $0.event * 1000 }),
            "cursor.handledToDrawMs": distribution(v.cursor.map { Double($0.draw &- $0.handled) / 1e6 }),
            "cursor.drawToPresentMs": distribution(v.cursor.map { $0.presented * 1000 - Double($0.draw) / 1e6 }),
            "cursor.movesMergedIntoAFrame": "\(v.cursor.filter { $0.moves > 1 }.count) of \(v.cursor.count) frames; superseded positions \(v.cursor.reduce(0) { $0 + $1.moves - 1 })",
            "updates.voidedByReset": "\(m.voidedByReset)",
            "updates.pendingMax": "\(m.pendingUpdatesMax)",
            "trace.recordsDropped": "\(m.recordsDropped)",
            "trace.file": traceURL.lastPathComponent,
            "present.staleGenerationCallbacks": "\(m.staleGenerationDrops)",
            "present.failedStripes": "\(m.failedStripes)",
            "updates.committedUnique": "\(m.committedUnique)",
            "updates.committedPartial": "\(m.committedPartial)",
            "updates.splitCommits": "\(m.splitCommits)",
            "updates.discardedIncomplete": "\(m.discardedIncomplete)",
            "updates.orphanedStripes": "\(m.orphanedStripes)",
            "updates.lateStripes": "\(m.lateStripes)",
            "updates.initialCoverageWaits": "\(m.initialCoverageWaits)",
        ])
    }
    #endif
}

#if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
private extension EvidenceLog {
    func snapshotForMerge() -> [String: String] {
        var out: [String: String] = [:]
        for k in ["metal.device", "viewport"] { if let v = value(k) { out[k] = v } }
        return out
    }
}
#endif
