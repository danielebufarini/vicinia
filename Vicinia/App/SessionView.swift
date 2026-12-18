// Vicinia — full-screen session view (Metal desktop and controls).
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit

struct SessionView: View {
    let source: SessionSource
    let onClose: () -> Void
    /// How the person left the session, told just before `onClose`.
    let onExit: (SessionExit) -> Void
    /// Receives `SessionToolbar.prefersPointerLock` (initially and on change).
    let onPointerLockPreference: (Bool) -> Void
    /// Not view state: a replaced root view (a successor session in the same
    /// window) brings its own controller, and the content is keyed by it.
    private let controller: SessionController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    @State private var showHUD = true
    #endif

    private static let hintTitle: LocalizedStringResource = "Double-tap with two fingers"
    private static let hintMessage: LocalizedStringResource = "Show or hide the session controls at any time."

    /// What a reconnection under way shows: which of its retries this is (a
    /// resume's first attempt, made at once, is none of them).
    static func reconnecting(_ run: RetryRun) -> String {
        run.retries == 0 ? String(localized: "Reconnecting…")
            : String(localized: "Reconnecting… \(run.retries) of \(RetryRun.backoff.count)")
    }

    /// Overlay-only transition: the desktop surface never moves or resizes.
    private func transition(from edge: Edge) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }
    private let overlayAnimation = Animation.easeInOut(duration: 0.2)

    /// `controller` is injectable for tests; production uses a new one per session.
    init(source: SessionSource, controller: SessionController = SessionController(), onClose: @escaping () -> Void,
         onExit: @escaping (SessionExit) -> Void = { _ in },
         onPointerLockPreference: @escaping (Bool) -> Void = { _ in }) {
        self.source = source
        self.onClose = onClose
        self.onExit = onExit
        self.onPointerLockPreference = onPointerLockPreference
        self.controller = controller
    }

    /// The session was closed or ended (nothing more starts in it).
    var hasEnded: Bool { controller.hasEnded }

    /// `successor` replaces this view (see `SessionController.handOver`).
    func handOver(to successor: SessionSource) -> SessionController.Viewport? { controller.handOver(to: successor.live) }

    /// Before this view is shown (see `SessionController.restore`).
    func restore(_ viewport: SessionController.Viewport) { controller.restore(viewport) }

    /// Before this view is shown: its presenter asks the system for landscape
    /// (see `SessionController.awaitsLandscape`). Returns what to call when
    /// the system refuses that request, or it cannot be made.
    func expectLandscape() -> @MainActor @Sendable () -> Void {
        let controller = controller
        controller.awaitsLandscape = true
        return { controller.awaitsLandscape = false }
    }

    /// The reconnection under way or given up, while it is shown.
    private var shownRetry: RetryRun? {
        guard source.live != nil, let run = controller.retryRun else { return nil }
        return run.state == .connected || run.state == .ended ? nil : run
    }

    /// Close, from the session controls or from the ended-session panel. The
    /// session stops first, synchronously on the main actor (a sign-in still
    /// completing can then neither save the Mac's identity nor continue), and
    /// only then is the dismissal requested. Disappearance stops it too, as a
    /// fallback; stopping again changes nothing.
    func close() {
        controller.stop()
        onExit(.closed(controller.issue))
        onClose()
    }

    /// Review, from a Mac identity mismatch: the session is closed the same
    /// way, then the window that asked for it shows the review, with the
    /// identity this session's Mac presented for this endpoint. That identity
    /// is read before the stop, which releases the session that holds it.
    /// Nothing reconnects.
    func reviewIdentity() {
        let presented = controller.mismatchedIdentity
        controller.stop()
        if let live = source.live { onExit(.reviewIdentity(live.endpoint, presented: presented)) }
        onClose()
    }

    /// Cancel is offered until the first desktop of a live session is presented.
    private var offersCancel: Bool {
        source.live != nil && !controller.hasPresentedDesktop && controller.terminalTitle == nil && shownRetry == nil
    }

    private var offersIdentityReview: Bool {
        if case .identityMismatch? = controller.issue { true } else { false }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            DesktopSurface(controller: controller, source: source)
                .ignoresSafeArea()
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            if showHUD {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(controller.hud, id: \.self) { Text($0) }
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.55), in: .rect(cornerRadius: 6))
                .padding(8)
                .allowsHitTesting(false)
            }
            #endif
        }
        .ignoresSafeArea(.keyboard)
        .overlay {
            // One column for every notice, so none is laid over another: the
            // audio notice and the file-transfer banner from the top, the
            // others from the bottom, above the keyboard when it is shown.
            let files = source.live != nil && ![.idle, .disconnecting, .failed].contains(controller.phase) ? controller.files : nil
            let transfer = files?.notice ?? files?.activeSummary
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    // The file-transfer banner lies just below the Mac's menu
                    // bar, or below the audio notice when that reaches further;
                    // higher only where the notices below leave no room for that.
                    if transfer != nil { Color.clear.frame(width: 0).frame(maxHeight: controller.transferBannerInset) }
                    // A rounded rectangle also holds the text when it wraps.
                    if let notice = controller.toolbar.audioNotice {
                        Text(notice.message)
                            .font(.caption).multilineTextAlignment(.center)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.regularMaterial, in: .rect(cornerRadius: 16))
                            .padding()
                    }
                }
                // File transfers: progress and how each one ended. It takes no
                // touch, and no list is presented for it.
                if let transfer {
                    Text(transfer)
                        .font(.caption).multilineTextAlignment(.center).lineLimit(2).truncationMode(.middle)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                        .padding(.horizontal)
                        .accessibilityIdentifier("session.transferBanner")
                }
                Spacer(minLength: 0).layoutPriority(-1)
                ZStack {
                    if controller.toolbar.showsHint {
                        VStack(spacing: 4) {
                            Text(Self.hintTitle).font(.headline)
                            Text(Self.hintMessage).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20).padding(.vertical, 14)
                        .glassEffect(.regular, in: .rect(cornerRadius: 20))
                        .padding()
                        .accessibilityElement(children: .combine)
                        .transition(transition(from: .bottom))
                    }
                }
                .animation(overlayAnimation, value: controller.toolbar.showsHint)
                if let stalled = controller.mediaStalledSeconds {
                    Text("No new picture from the Mac for \(Int(stalled)) s — waiting. The session ends after \(Int(MediaTransport.stallLimitNanos / 1_000_000_000)) s without media.")
                        .font(.caption).padding(8).background(.regularMaterial, in: .capsule).padding()
                } else if source.live != nil, let progress = controller.connectionProgress {
                    Text(progress)
                        .font(.caption).padding(8).background(.regularMaterial, in: .capsule).padding()
                }
                if ![.idle, .disconnecting, .failed].contains(controller.phase), let notice = controller.inputOverflowNotice {
                    Text(notice.message)
                        .font(.caption).padding(8).background(.regularMaterial, in: .capsule).padding()
                }
                if source.live != nil, controller.phase == .streaming, let state = controller.audioState, state.needsAttention {
                    Text(state.notice)
                        .font(.caption).padding(8).background(.regularMaterial, in: .capsule).padding()
                }
                if source.live != nil, ![.idle, .disconnecting, .failed].contains(controller.phase),
                   let notice = controller.clipboard?.notice {
                    Text(notice.message)
                        .font(.caption).multilineTextAlignment(.center)
                        .padding(8).background(.regularMaterial, in: .capsule).padding()
                }
            }
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomTrailing) {
            if source.live != nil, controller.phase == .streaming, let files = controller.files, let selection = files.macSelection {
                MacSelectionChip(items: selection.items, onCopy: {
                    // Exactly the selection on screen; a replaced one is refused with a notice.
                    // The copy starts here and is followed in the banner: the list of
                    // transfers is shown only when the person asks for it.
                    files.downloadMacSelection(selection)
                }, onDismiss: { files.dismissMacSelection() })
            }
        }
        .overlay {
            SessionRadialControlsOverlay(controller: controller, showsAudio: source.live != nil, onClose: close)
        }
        #if DEBUG && VICINIA_DEVELOPER_TOOLS
        .overlay(alignment: .topLeading) {
            ZStack {
                if controller.toolbar.isVisible {
                    Button(showHUD ? "Hide HUD" : "HUD") {
                        controller.toolbar.controlUsed()
                        showHUD.toggle()
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(8)
                    .transition(transition(from: .top))
                }
            }
            .animation(overlayAnimation, value: controller.toolbar.isVisible)
        }
        #endif
        .overlay(alignment: .bottom) {
            if offersCancel {
                // Above the progress line; closes exactly like Close (the attempt is revoked first).
                Button("Cancel", action: close)
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.bottom, 72)
                    .accessibilityHint(Text("Stops connecting and returns to your Macs."))
            }
        }
        .overlay {
            if let run = shownRetry {
                VStack(spacing: 10) {
                    if run.state == .exhausted {
                        Text("Could not reconnect").font(.headline)
                        Text(run.lastIssue?.message ?? "").font(.footnote).multilineTextAlignment(.center)
                        HStack(spacing: 12) {
                            Button("Close", action: close).buttonStyle(.bordered)
                            Button("Try Again") { controller.tryAgain() }.buttonStyle(.borderedProminent)
                        }
                    } else {
                        ProgressView()
                        Text(Self.reconnecting(run)).font(.headline)
                        Text("Vicinia tries again for up to a minute.").font(.footnote).multilineTextAlignment(.center)
                        Button("Cancel", action: close).buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .frame(maxWidth: 420)
                .background(.regularMaterial, in: .rect(cornerRadius: 14))
            } else if source.live != nil, let title = controller.terminalTitle {
                VStack(spacing: 10) {
                    Text(title).font(.headline)
                    Text(controller.status).font(.footnote).multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        if offersIdentityReview {
                            Button("Review…", action: reviewIdentity).buttonStyle(.bordered)
                        }
                        if controller.issue == .localNetworkDenied, let settings = URL(string: UIApplication.openSettingsURLString) {
                            Link("Open Settings", destination: settings).buttonStyle(.bordered)
                        }
                        Button("Close", action: close).buttonStyle(.borderedProminent)
                    }
                }
                .padding(20)
                .frame(maxWidth: 420)
                .background(.regularMaterial, in: .rect(cornerRadius: 14))
            }
        }
        .sheet(isPresented: Bindable(controller).clipboardSendShown) {
            ClipboardSendPanel(onPaste: { controller.sendClipboard($0) }, onCancel: { controller.clipboardSendShown = false })
        }
        .sheet(isPresented: Bindable(controller).filePickerShown) {
            FileSendPicker(onPick: { controller.sendFiles($0) }, onCancel: { controller.filePickerShown = false })
                .ignoresSafeArea()
        }
        .sheet(isPresented: Bindable(controller).transfersShown) {
            if let files = controller.files {
                FileTransferList(files: files, onPick: { controller.sendFiles($0) },
                                 onDone: { controller.transfersShown = false })
            }
        }
        .alert(Text("“\(controller.files?.conflict?.name ?? "")” is already in Download"),
               // While a sheet covers the session, the choice is made in the transfer list instead.
               isPresented: Binding(get: { controller.files?.conflict != nil && !controller.transfersShown
                                               && !controller.filePickerShown }, set: { _ in }),
               presenting: controller.files?.conflict) { conflict in
            Button("Keep Both") { controller.files?.resolveConflict(.keepBoth) }
            if conflict.canReplace {
                Button("Replace", role: .destructive) { controller.files?.resolveConflict(.replace) }
            }
            Button("Don't Save", role: .cancel) { controller.files?.resolveConflict(nil) }
        } message: { _ in
            Text("Keep both files, replace the existing file, or don't save the received one.")
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        .onAppear { showHUD = UserDefaults.standard.object(forKey: "hud") == nil || UserDefaults.standard.bool(forKey: "hud") }
        #endif
        .onChange(of: controller.toolbar.showsHint) { _, shown in
            if shown {
                AccessibilityNotification.Announcement("\(String(localized: Self.hintTitle)). \(String(localized: Self.hintMessage))").post()
            }
        }
        .onChange(of: controller.toolbar.audioNotice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice.message).post() }
        }
        .onChange(of: controller.clipboard?.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice.message).post() }
        }
        .onChange(of: controller.files?.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
        .onChange(of: controller.toolbar.prefersPointerLock, initial: true) { _, locked in onPointerLockPreference(locked) }
        .onDisappear { controller.stop() }
        // A successor replacing this view starts over: its own desktop view,
        // overlays and sheets; the old content's disappearance stops only
        // the old controller.
        .id(ObjectIdentifier(controller))
    }
}

extension AudioPipeline.State {
    /// Compact, non-color-only status badge shown on the radial Audio control.
    /// Every state uses a distinct SF Symbol glyph in addition to semantic tinting.
    enum StatusBadge: Equatable, Sendable {
        case active
        case negotiating
        case muted
        case inactive
        case attention

        var symbolName: String {
            switch self {
            case .active: "waveform"
            case .negotiating: "ellipsis"
            case .muted: "speaker.slash.fill"
            case .inactive: "minus"
            case .attention: "exclamationmark"
            }
        }

        var backgroundColor: UIColor {
            switch self {
            case .active: .systemGreen
            case .negotiating: .systemGray
            case .muted: .systemIndigo
            case .inactive: .secondaryLabel
            case .attention: .systemOrange
            }
        }

        var foregroundColor: UIColor {
            switch self {
            case .inactive: .systemBackground
            default: .white
            }
        }
    }

    /// Short status for the Audio menu and accessibility value.
    var title: String {
        switch self {
        case .disabled: String(localized: "Off")
        case .negotiating: String(localized: "Waiting for audio from the Mac")
        case .playing: String(localized: "Playing")
        case .muted: String(localized: "Muted")
        case .interrupted(.system): String(localized: "Interrupted")
        case .interrupted(.routeLost): String(localized: "Paused: the audio output was disconnected")
        case .interrupted(.mediaServices): String(localized: "Interrupted: the system audio service restarted")
        case .unavailable: String(localized: "Not available on this device")
        case .failed(let reason): reason
        }
    }

    var statusBadge: StatusBadge {
        switch self {
        case .playing: .active
        case .negotiating: .negotiating
        case .muted: .muted
        case .disabled, .unavailable: .inactive
        case .interrupted, .failed: .attention
        }
    }

    /// Not chosen by the user and not playing: shown even while the session controls are hidden.
    var needsAttention: Bool {
        switch self {
        case .interrupted, .failed: true
        default: false
        }
    }

    var notice: String {
        switch self {
        case .failed(let reason): String(localized: "\(reason) The desktop is not affected.")
        default: String(localized: "Mac audio: \(title). Resume it from Audio in session controls.")
        }
    }

    var canResume: Bool { needsAttention }
}

/// Mac audio: first-class radial command showing state at a glance via a compact
/// non-color-only badge over the `music.note` icon, play/stop (saved for this Mac),
/// mute for this session, and resume after an interruption.
final class AudioMenuControl: SessionToolbarControl {
    private weak var controller: SessionController?
    private var shown: (state: AudioPipeline.State?, enabled: Bool, muted: Bool)?
    let statusBadgeView = UIView()
    private let statusBadgeIconView = UIImageView()
    private(set) var statusBadge: AudioPipeline.State.StatusBadge = .negotiating
    var statusBadgeSymbolName: String { statusBadge.symbolName }

    init(controller: SessionController) {
        self.controller = controller
        super.init(toolbar: controller.toolbar)
        showsMenuAsPrimaryAction = true
        accessibilityLabel = String(localized: "Mac audio")
        accessibilityHint = String(localized: "Opens Mac audio options.")
        accessibilityIdentifier = "radial.audio"
        configureRadialAppearance(title: String(localized: "Audio"), symbolName: "music.note", style: .command)

        statusBadgeView.isUserInteractionEnabled = false
        statusBadgeView.isAccessibilityElement = false
        statusBadgeView.clipsToBounds = true
        statusBadgeView.layer.borderWidth = 1.5
        statusBadgeIconView.isUserInteractionEnabled = false
        statusBadgeIconView.isAccessibilityElement = false
        statusBadgeIconView.contentMode = .scaleAspectFit
        statusBadgeView.addSubview(statusBadgeIconView)
        addSubview(statusBadgeView)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.statusBadgeView.layer.borderColor = UIColor.systemBackground.withAlphaComponent(0.75).cgColor
        }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        bringSubviewToFront(statusBadgeView)
        let diameter = min(bounds.width, bounds.height)
        guard diameter > 0 else { return }
        let badgeSize = min(18, max(14, (diameter * 0.29).rounded()))
        let buttonRadius = diameter / 2
        let badgeRadius = badgeSize / 2
        let orbit = max(0, buttonRadius - badgeRadius - 1)
        let angle = -CGFloat.pi / 4
        let badgeCenter = CGPoint(
            x: bounds.midX + cos(angle) * orbit,
            y: bounds.midY + sin(angle) * orbit
        )
        statusBadgeView.frame = CGRect(
            x: badgeCenter.x - badgeRadius,
            y: badgeCenter.y - badgeRadius,
            width: badgeSize,
            height: badgeSize
        )
        statusBadgeView.layer.cornerRadius = badgeRadius
        statusBadgeView.layer.borderColor = UIColor.systemBackground.withAlphaComponent(0.75).cgColor
        let iconInset = (badgeSize * 0.22).rounded(.down)
        statusBadgeIconView.frame = statusBadgeView.bounds.insetBy(dx: iconInset, dy: iconInset)
    }

    /// Follows the controller; an unrelated update never replaces an open menu.
    func refresh() {
        guard let c = controller else { return }
        let state = (state: c.audioState, enabled: c.audioEnabled, muted: c.audioMuted)
        if let shown, shown == state { return }
        shown = state
        let current = c.audioState ?? .negotiating
        let badge = current.statusBadge
        statusBadge = badge
        statusBadgeView.backgroundColor = badge.backgroundColor
        statusBadgeIconView.tintColor = badge.foregroundColor
        statusBadgeIconView.image = UIImage(
            systemName: badge.symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold)
        )
        configuration?.baseForegroundColor = badge == .inactive ? .secondaryLabel : .label
        accessibilityValue = current.title
        let used: @MainActor () -> Void = { [weak c] in c?.toolbar.controlUsed() }
        var items: [UIMenuElement] = []
        if current.canResume {
            items.append(UIAction(title: String(localized: "Resume Audio")) { [weak c] _ in used(); c?.resumeAudio() })
        }
        let playable = state.state != nil && current != .unavailable
        items.append(UIAction(title: String(localized: "Play Mac Audio"), attributes: playable ? [] : .disabled,
                              state: c.audioEnabled && playable ? .on : .off) { [weak c] _ in
            used()
            if let c { c.setAudioEnabled(!c.audioEnabled) }
        })
        items.append(UIAction(title: String(localized: "Mute"), attributes: c.audioEnabled && playable ? [] : .disabled,
                              state: c.audioMuted ? .on : .off) { [weak c] _ in
            used()
            if let c { c.setAudioMuted(!c.audioMuted) }
        })
        menu = UIMenu(title: String(localized: "Mac Audio: \(current.title)"), children: items)
    }

    override func cancelActiveInteraction() {
        super.cancelActiveInteraction()
        contextMenuInteraction?.dismissMenu()
    }

    override func handleMultiTouchDetected(with event: UIEvent?) {
        super.handleMultiTouchDetected(with: event)
        contextMenuInteraction?.dismissMenu()
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !sawMultiTouch, radialMultiTouchInProgress?() != true else { return nil }
        return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        controller?.toolbar.setMenuOpen(true)
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        controller?.toolbar.setMenuOpen(false)
    }
}

private struct DesktopSurface: UIViewRepresentable {
    let controller: SessionController
    let source: SessionSource

    func makeUIView(context: Context) -> DesktopView {
        let view = DesktopView(frame: .zero)
        controller.attach(view)
        return view
    }

    func updateUIView(_ view: DesktopView, context: Context) {
        view.panEnabled = controller.panEnabled
        view.trackpad = controller.trackpad
        view.keyboardShown = controller.keyboardShown
        view.toolbarVisible = controller.toolbar.isVisible
        view.pasteBringsClipboard = controller.pasteBringsClipboard
        guard !context.coordinator.started else { return }
        context.coordinator.started = true
        let controller = self.controller, source = self.source
        Task { @MainActor in controller.start(source, window: view.window) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var started = false
    }
}

/// Send local: the system paste control hands over what was copied on this
/// device without a paste-permission prompt and without any disguised read.
private struct ClipboardSendPanel: View {
    let onPaste: ([NSItemProvider]) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Send Clipboard to Mac").font(.headline)
            Text("Tap Paste to put what you copied on this device on the Mac clipboard. Text, links, formatted text and images can be shared.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            PasteButton(supportedContentTypes: ClipboardFormats.pasteTypes) { providers in onPaste(providers) }
                .labelStyle(.titleAndIcon)
            Button("Cancel", role: .cancel, action: onCancel)
        }
        .padding(24)
        .presentationDetents([.medium])
    }
}
