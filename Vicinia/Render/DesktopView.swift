// Vicinia — UIView hosting the CAMetalLayer; reports the real viewport geometry.
// SPDX-License-Identifier: MIT

import QuartzCore
import UIKit
import UIKit.UIGestureRecognizerSubclass
import GameController

#if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
/// Never recognizes and never interferes: it only records the UIKit timestamp
/// of the newest touch sample, the origin of local cursor latency.
private final class TouchClock: UIGestureRecognizer {
    private(set) var latest: TimeInterval = 0
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { latest = event.timestamp }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { latest = event.timestamp }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { latest = event.timestamp; state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
}
#endif

private extension UITouch {
    var hasLifted: Bool { phase == .ended || phase == .cancelled }
}

/// Geometry measured from the live window scene and view (never nominal tables).
struct ViewportGeometry: Equatable {
    var boundsPoints: CGSize
    var displayScale: CGFloat
    var safeArea: UIEdgeInsets
    var drawablePixels: CGSize
    var interfaceOrientation: String
    var maximumFramesPerSecond: Int

    /// The useful viewport (inside safe areas), in drawable pixels.
    var usefulPixels: CGRect {
        CGRect(x: (safeArea.left * displayScale).rounded(.up), y: (safeArea.top * displayScale).rounded(.up),
               width: ((boundsPoints.width - safeArea.left - safeArea.right) * displayScale).rounded(.down),
               height: ((boundsPoints.height - safeArea.top - safeArea.bottom) * displayScale).rounded(.down))
            .intersection(CGRect(origin: .zero, size: drawablePixels))
    }
    /// Retina = remote 2×: backing = useful pixels rounded down to even values.
    var retinaBacking: (width: Int, height: Int) {
        (Int(usefulPixels.width) / 2 * 2, Int(usefulPixels.height) / 2 * 2)
    }

    var summary: String {
        let b = retinaBacking
        return "orientation=\(interfaceOrientation) bounds=\(Int(boundsPoints.width))x\(Int(boundsPoints.height))pt "
            + "scale=\(displayScale) safeArea(t,l,b,r)=(\(safeArea.top),\(safeArea.left),\(safeArea.bottom),\(safeArea.right))pt "
            + "drawable=\(Int(drawablePixels.width))x\(Int(drawablePixels.height))px "
            + "useful=\(Int(usefulPixels.width))x\(Int(usefulPixels.height))px "
            + "retinaBacking=\(b.width)x\(b.height) (logical \(b.width / 2)x\(b.height / 2)) "
            + "moreSpace=\(b.width)x\(b.height)@1x maxFPS=\(maximumFramesPerSecond)"
    }
}

final class DesktopView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var onGeometry: ((ViewportGeometry) -> Void)?
    var onWindowSceneChanged: ((UIWindowScene?) -> Void)?
    var onZoom: ((CGFloat, CGPoint, CGPoint) -> Void)?
    var onPan: ((CGPoint) -> Void)?
    var onKeyboardShown: ((Bool) -> Void)?
    var onInput: ((ViewInput) -> Void)?
    /// Local only: a touch drag is armed or holds the primary button (true), or
    /// no longer does (false).
    var onTouchDrag: ((Bool) -> Void)?
    /// Local only: shows or hides the session toolbar; never remote input.
    var onToolbarToggle: (() -> Void)?
    /// Local only: reports the two-finger double-tap activation point (window
    /// coordinates when attached to a window, otherwise view coordinates).
    var onToolbarToggleAt: ((CGPoint) -> Void)?
    /// Mirrors the toolbar for the accessibility action and VoiceOver focus.
    var toolbarVisible = true {
        didSet {
            // Hidden controls leave the hierarchy: keep VoiceOver on the desktop.
            if oldValue, !toolbarVisible, UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .layoutChanged, argument: self)
            }
        }
    }
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Timestamp (system uptime) of the UIKit event behind the input being
    /// delivered; valid while `onInput` runs.
    private(set) var inputEventTime: TimeInterval = 0
    private let clock = TouchClock()
    #endif
    private var touchTime: TimeInterval {
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        clock.latest > 0 ? clock.latest : ProcessInfo.processInfo.systemUptime
        #else
        0
        #endif
    }
    private func emit(_ input: ViewInput, at time: @autoclosure () -> TimeInterval? = nil) {
        if momentum != nil, input.endsMomentum { stopMomentum() }
        if input.endsClickRun { tapClicks = 0 }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        inputEventTime = time() ?? ProcessInfo.processInfo.systemUptime
        #endif
        onInput?(input)
    }
    var trackpad = true { didSet { if oldValue != trackpad { cancelInput() } } }
    var panEnabled = false { didSet { if oldValue != panEnabled { cancelInput() } } }
    private var isResigningFirstResponder = false
    var keyboardShown = false {
        didSet {
            guard oldValue != keyboardShown else { return }
            reloadInputViews()
            if !isResigningFirstResponder { becomeFirstResponder() }
        }
    }
    /// A touch holds the remote primary button down: a Direct drag or a
    /// long-press drag.
    private var dragging = false { didSet { updateTouchDrag() } }
    /// The long press is what pressed: its end releases the button.
    private var holdDragging = false
    /// The click count of the last tap while nothing else has reached the
    /// Mac's pointer since, or 0. A tap that UIKit counts as a repeat continues
    /// the run; motion, a press, a scroll, a secondary click or a touch release
    /// barrier ends it. A pointer-lock handover alone does not, so a quick
    /// second tap still doubles while the toolbar hides.
    private var tapClicks: UInt8 = 0
    /// The indicator behind the cursor shows exactly the local touch-drag state:
    /// a long press armed for a drag, or a touch holding the primary button.
    private var touchDragShown = false
    private func updateTouchDrag() {
        let shown = owner == .armed || dragging
        guard shown != touchDragShown else { return }
        touchDragShown = shown
        onTouchDrag?(shown)
    }
    /// Scroll sources whose gesture has begun and not yet ended.
    private enum ScrollSource { case touch, trackpad, wheel }
    private var scrolling: Set<ScrollSource> = []
    private var pinchCentroid: CGPoint?
    /// Who owns the direct touches of the current sequence.
    /// - `none`: nothing yet. A resting first finger is an anchor that a second
    ///   finger may still join.
    /// - `pointer`: one finger moves the pointer, and a second finger landing
    ///   within `secondFingerWindow` of the first still makes a pair.
    /// - `armed`: Trackpad mode only. A long press on the still finger is
    ///   recognized and ready to drag, but nothing has reached the Mac. Moving
    ///   the finger presses and drags, lifting it clicks, and a second finger
    ///   cancels it locally and makes a pair.
    /// - `committed`: the one finger owns the sequence until every finger lifts:
    ///   it moved the pointer past the window, pressed in Direct mode or holds a
    ///   long-press drag. Other fingers are ignored; only the first one is the pointer.
    /// - `undecided`, `scroll`, `zoom`: a pair. It does nothing until
    ///   `TwoFingerArbiter` classifies it as remote scroll or local zoom, and
    ///   then keeps that owner.
    /// - `spent`: a finger of the pair or the pointer's finger lifted, or input
    ///   was cancelled. Nothing happens until every finger has lifted.
    private enum TouchOwner: Equatable { case none, pointer, armed, committed, undecided(TwoFingerArbiter), scroll, zoom, spent }
    private var owner = TouchOwner.none { didSet { updateTouchDrag() } }
    private var pairUndecided: Bool { if case .undecided = owner { true } else { false } }
    private var singleFinger: Bool { owner == .none || owner == .pointer || owner == .armed || owner == .committed }
    /// The long press may act only on a single finger that owns nothing yet: no
    /// committed or armed sequence, held button, held-back Direct press, or
    /// press a handover revoked. Both its recognition and its callback use this
    /// rule, so a late callback can neither press twice nor arm a committed finger.
    private var longPressAdmissible: Bool {
        (owner == .none || owner == .pointer) && !dragging && pendingPress == nil
            && sequence.live <= 1 && !sequence.pressRevoked
    }
    /// The current sequence: its direct touches in landing order (UIKit lets a
    /// view keep them until the sequence ends), when the first one landed, the
    /// pair's two touches, whether a touch stopped momentum, whether the pan saw
    /// every finger lift, the pointer finger's last sample, how many touches
    /// the pan reported last, the pair's positions at the last zoom step, and
    /// whether a pointer handover revoked its press.
    @MainActor private struct TouchSequence {
        var touches: [UITouch] = []
        var start: TimeInterval?
        var pair: [UITouch] = []
        var stoppedMomentum = false
        var lifted = false
        /// The pointer finger's last position and, when its own touch reported
        /// it, that touch's timestamp: always taken from one and the same sample.
        var pointer: (location: CGPoint, time: TimeInterval?)?
        var panTouches = 0
        var zoomed: (CGPoint, CGPoint)?
        /// A handover released or cancelled the press this sequence held, held
        /// back or armed: until every finger lifts it never presses again.
        var pressRevoked = false
        var live: Int { touches.filter { !$0.hasLifted }.count }
        var allLifted: Bool { lifted || touches.allSatisfy { $0.hasLifted } }
    }
    private var sequence = TouchSequence()
    /// Whether the pan and the pinch are following the sequence; it is over
    /// once neither is and every finger has lifted.
    private var panActive = false
    private var pinchActive = false
    /// Pair travel while unclassified, scrolled once it is classified as a scroll.
    private var unclassifiedScroll = CGPoint.zero
    /// A Direct one-finger press held back while a second finger may still land.
    private var pendingPress: CGPoint?
    /// A second finger landing this soon after the first makes a two-finger
    /// gesture, not a drag.
    static let secondFingerWindow: TimeInterval = 0.1
    private var scrollVelocity = ScrollVelocity()
    private var momentum: ScrollMomentum?
    private var momentumLink: CADisplayLink?
    /// Momentum that a new touch interrupted, for a quick flick that follows it.
    private var interrupted: (velocity: CGPoint, time: TimeInterval)?
    /// System uptime, the timebase of UIKit events; tests substitute their own.
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchChanged))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private lazy var motion = UIPanGestureRecognizer(target: self, action: #selector(moved))
    private lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
    private lazy var right = UITapGestureRecognizer(target: self, action: #selector(rightTapped))
    private lazy var toolbarToggle = UITapGestureRecognizer(target: self, action: #selector(toolbarToggled))
    var singleTapRecognizer: UITapGestureRecognizer { tap }
    var rightTapRecognizer: UITapGestureRecognizer { right }
    var toolbarToggleRecognizer: UITapGestureRecognizer { toolbarToggle }
    var panRecognizer: UIPanGestureRecognizer { motion }
    var pinchRecognizer: UIPinchGestureRecognizer { pinch }
    var longPressRecognizer: UILongPressGestureRecognizer { hold }
    private var mice: [GCMouse] = []
    @objc private func bindMice() {
        for m in mice { m.mouseInput?.mouseMovedHandler = nil; m.mouseInput?.leftButton.pressedChangedHandler = nil; m.mouseInput?.rightButton?.pressedChangedHandler = nil; m.mouseInput?.middleButton?.pressedChangedHandler = nil }
        mice = window == nil ? [] : GCMouse.mice()
        for mouse in mice {
            mouse.handlerQueue = .main
            mouse.mouseInput?.mouseMovedHandler = { [weak self] _, dx, dy in
                MainActor.assumeIsolated {
                    guard let self, !self.panEnabled, self.window?.windowScene?.pointerLockState?.isLocked == true else { return }
                    self.emit(.relative(CGPoint(x: CGFloat(dx), y: -CGFloat(dy))))
                }
            }
            let input = mouse.mouseInput
            for (button, mask) in [(input?.leftButton, UInt8(1)), (input?.rightButton, UInt8(4)), (input?.middleButton, UInt8(2))] {
                button?.pressedChangedHandler = { [weak self] _, _, pressed in
                    MainActor.assumeIsolated {
                        guard let self, !self.panEnabled, self.window?.windowScene?.pointerLockState?.isLocked == true else { return }
                        if pressed { self.mouseButtons |= mask } else { self.mouseButtons &= ~mask }
                        self.emit(.button(.zero, self.mouseButtons, true))
                    }
                }
            }
        }
    }
    private var mouseButtons: UInt8 = 0
    private var reported: ViewportGeometry?
    override var canBecomeFirstResponder: Bool { true }
    override var inputView: UIView? { keyboardShown ? nil : UIView(frame: .zero) }
    override var inputAccessoryView: UIView? {
        guard keyboardShown else { return nil }
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 600, height: 44))
        bar.items = ["Esc", "@", "#", "[", "]", "{", "}", "\\", "|", "~", "`", "Hide"].map {
            UIBarButtonItem(title: $0, style: .plain, target: self, action: #selector(accessory(_:)))
        }
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 44))
        scroll.autoresizingMask = [.flexibleWidth]
        bar.frame.size.width = 660
        scroll.contentSize = bar.frame.size
        scroll.addSubview(bar)
        return scroll
    }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var hasText: Bool { true }
    func insertText(_ text: String) {
        for c in text.unicodeScalars where c.value < 128 {
            let key: UInt32 = c.value == 10 ? 0xff0d : c.value
            emit(.key(key, true)); emit(.key(key, false))
        }
    }
    func deleteBackward() { stroke(0xff08) }
    func stroke(_ key: UInt32) { emit(.key(key, true)); emit(.key(key, false)) }
    @objc private func accessory(_ item: UIBarButtonItem) {
        if item.title == "Hide" { keyboardShown = false; onKeyboardShown?(false) }
        else if item.title == "Esc" { stroke(0xff1b) }
        else { insertText(item.title ?? "") }
    }
    /// External cancellation (focus loss, mode or geometry change, view removal,
    /// session and input-epoch events): everything the Mac holds from this view
    /// is released at once, held keys included, because their key-up may never
    /// arrive; they are forgotten locally, so a later key-up sends nothing. The
    /// current touch sequence is over, so none of its later callbacks acts.
    func cancelInput() { endTouchOwnership(); physicalKeys.removeAll(); resetPointerState(); emit(.release) }
    /// Releases what touches hold on the Mac: the button they pressed and the
    /// scroll they opened. Keys held on the physical keyboard are independent
    /// of touches and stay down until their own key-up. A takeover within a
    /// gesture uses it alone, so the gesture keeps its owner.
    private func releaseTouchInput() { resetPointerState(); emit(.pointerRelease) }
    /// The local pointer and touch state that a release ends.
    private func resetPointerState() { dragging = false; holdDragging = false; mouseButtons = 0; scrolling.removeAll(); pinchCentroid = nil; pendingPress = nil; unclassifiedScroll = .zero; tapClicks = 0 }
    private func endTouchOwnership() { if sequence.live > 0 { owner = .spent } else { resetSequence() } }
    private func resetSequence(start: TimeInterval? = nil) {
        sequence = TouchSequence(start: start)
        owner = .none; pendingPress = nil; unclassifiedScroll = .zero
    }
    /// Pointer-lock handover (toolbar-driven hide/show): the pointer changes owner, so local
    /// drag/button state is dropped and remotely held buttons are released. Physically held keys
    /// survive: the user never released them and their key-up is still to come. Unconditional and
    /// idempotent: the notification fires for both lock directions and is delivered asynchronously,
    /// so by handler time the system state may already have flipped again (rapid toggles) — a
    /// pointer-only barrier is correct in every interleaving, while a full release would drop held
    /// keys. Genuine focus loss, lifecycle changes, geometry invalidation and termination keep the
    /// full barrier in `cancelInput()`. The touch sequence keeps its owner: the handover follows the
    /// toolbar hiding after a remote action, which is often the gesture still in progress. An armed
    /// long press is dropped with the drag state: its finger stays the pointer, without a button.
    /// A press the sequence held, held back or armed is revoked for the rest of the sequence: the
    /// finger may still move the pointer but never presses again, whatever UIKit reports later. A
    /// finger that owned no press keeps its later long press.
    func cancelPointer() {
        if dragging || owner == .armed || pendingPress != nil { sequence.pressRevoked = true }
        if owner == .armed { owner = .committed }
        dragging = false; holdDragging = false; mouseButtons = 0; scrolling.removeAll(); pinchCentroid = nil; pendingPress = nil; unclassifiedScroll = .zero; emit(.pointerRelease)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        isMultipleTouchEnabled = true
        right.numberOfTouchesRequired = 2
        tap.require(toFail: right)
        toolbarToggle.numberOfTouchesRequired = 2
        toolbarToggle.numberOfTapsRequired = 2
        hold.minimumPressDuration = 0.35
        for g in [pinch, tap, right, toolbarToggle, motion, hold] {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            g.delegate = self
            addGestureRecognizer(g)
        }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        clock.cancelsTouchesInView = false
        clock.delaysTouchesEnded = false
        addGestureRecognizer(clock)
        #endif
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
        addGestureRecognizer(hover)
        // Trackpad scrolling is a continuous gesture; a mouse wheel is discrete.
        for (selector, types) in [(#selector(trackpadScrolled), UIScrollTypeMask.continuous), (#selector(wheelScrolled), .discrete)] {
            let scroll = UIPanGestureRecognizer(target: self, action: selector)
            scroll.allowedScrollTypesMask = types
            scroll.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
            addGestureRecognizer(scroll)
        }
        addInteraction(UIPointerInteraction(delegate: self))
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Remote Mac desktop")
        accessibilityHint = String(localized: "Shows or hides the session controls.")
        NotificationCenter.default.addObserver(self, selector: #selector(pointerLockChanged), name: UIPointerLockState.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(bindMice), name: .GCMouseDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(mouseDisconnected), name: .GCMouseDidDisconnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(focusLost), name: UIApplication.willResignActiveNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    @objc private func mouseDisconnected() { cancelInput(); bindMice() }
    @objc private func focusLost() { cancelInput() }
    @objc private func pointerLockChanged() { cancelPointer() }
    override func resignFirstResponder() -> Bool {
        cancelInput()
        let resigned = super.resignFirstResponder()
        if resigned, keyboardShown {
            isResigningFirstResponder = true
            keyboardShown = false
            isResigningFirstResponder = false
            onKeyboardShown?(false)
        }
        return resigned
    }

    /// Local pan keeps the first recognizer as owner. Otherwise the pinch only
    /// follows a pair: it joins the pair's arbitration, or adopts the zoom the
    /// pan already chose. A pair whose touches the view follows zooms from
    /// their own positions (`zoomPair`), from whichever recognizer reports, so
    /// it never waits for the pinch to begin. A pair taken from the pinch's own
    /// touches zooms from the pinch's scale, while both fingers and no third
    /// are down: the scale reported at `.began` is UIKit's recognition travel
    /// and is dropped, and after that it accumulates until the pair is classified.
    @objc private func pinchChanged(_ g: UIPinchGestureRecognizer) {
        pinchActive = g.state == .began || g.state == .changed
        guard !panEnabled else { localPinch(g); return }
        switch g.state {
        case .began:
            adoptUnreportedPair(g)
            guard pairUndecided || owner == .zoom else { return }
            pinchCentroid = g.location(in: self)
            g.scale = 1
            arbitrate(g)
            zoomPair()
        case .changed:
            if pairUndecided || owner == .zoom, pairBroken(g) { owner = .spent }
            arbitrate(g)
            guard owner == .zoom else { return }
            guard sequence.pair.isEmpty else { zoomPair(); return }
            // A third finger moves the pinch's centroid and scale without the
            // pair doing so: skip its samples and start again from the next one.
            guard g.numberOfTouches == 2 else { pinchCentroid = nil; g.scale = 1; return }
            let point = g.location(in: self)
            onZoom?(g.scale, pinchCentroid ?? point, point)
            pinchCentroid = point
            g.scale = 1
        case .ended, .cancelled, .failed:
            pinchCentroid = nil
            g.scale = 1
            // A followed pair does not need the pinch: a lifted finger or the
            // end of the sequence ends it.
            if owner == .zoom || pairUndecided, sequence.pair.isEmpty { owner = .spent }
            finishSequence()
        default: break
        }
    }
    /// The followed pair zooms by how its own two fingers moved since the last
    /// step: the ratio of their separations, about their midpoints. Each step
    /// is applied once, whichever recognizer reports it. The first one starts
    /// where the fingers landed, so the movement that classified the pair is
    /// kept. While a third finger is down nothing is applied, and the next step
    /// starts where the pair then is.
    private func zoomPair() {
        guard owner == .zoom, sequence.pair.count == 2 else { return }
        let a = sequence.pair[0].location(in: self), b = sequence.pair[1].location(in: self)
        let from = sequence.zoomed ?? (a, b)
        sequence.zoomed = (a, b)
        guard sequence.live == 2, a != from.0 || b != from.1 else { return }
        let before = hypot(from.0.x - from.1.x, from.0.y - from.1.y), after = hypot(a.x - b.x, a.y - b.y)
        // Fingers almost on top of each other give no usable scale.
        guard before >= 1, after >= 1, before.isFinite, after.isFinite else { return }
        onZoom?(after / before, CGPoint(x: (from.0.x + from.1.x) / 2, y: (from.0.y + from.1.y) / 2),
                CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
    }
    private func localPinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            releaseTouchInput()
            pinchCentroid = g.location(in: self)
            g.scale = 1
        case .changed:
            let point = g.location(in: self)
            onZoom?(g.scale, pinchCentroid ?? point, point)
            pinchCentroid = point
            g.scale = 1
        case .ended, .cancelled, .failed:
            pinchCentroid = nil
            g.scale = 1
        default: break
        }
    }
    /// A tap that stopped scroll momentum only stopped it. Every tap declares
    /// its click count: UIKit's tap count tells a quick repeat at one place
    /// from a separate tap, and a repeat continues the run only while nothing
    /// else reached the Mac's pointer in between. Separate taps at an unmoved
    /// pointer therefore never reach the Mac as one multiple click.
    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard !panEnabled, g.state == .ended, !sequence.stoppedMomentum else { return }
        let repeats = tapClicks > 0 && (sequence.touches.first?.tapCount ?? 0) > 1
        tapClicks = repeats ? min(tapClicks + 1, AppleInputWire.maximumClicks) : 1
        emit(.click(g.location(in: self), 1, trackpad, clicks: tapClicks), at: touchTime)
    }
    @objc private func rightTapped(_ g: UITapGestureRecognizer) {
        guard !panEnabled, g.state == .ended, !sequence.stoppedMomentum else { return }
        emit(.click(g.location(in: self), 4, trackpad), at: touchTime)
    }
    /// Two-finger double tap: local in every input mode, including local pan.
    @objc private func toolbarToggled(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        let point = g.location(in: window ?? self)
        if let onToolbarToggleAt {
            onToolbarToggleAt(point)
        } else {
            onToolbarToggle?()
        }
    }
    /// A long press on a single uncommitted finger. In Direct mode it presses
    /// the remote button and commits the sequence to that finger. In Trackpad
    /// mode it only arms the drag: the press waits until the finger moves
    /// (`pointerMoved`), a lift clicks once, and a second finger cancels it
    /// with nothing sent (`fingerLanded`). Anything else (a pair, a spent or
    /// cancelled sequence) never presses, even if a delayed callback arrives.
    /// Its press and its click are always a single click of their own.
    @objc private func held(_ g: UILongPressGestureRecognizer) {
        guard !panEnabled else { return }
        switch g.state {
        case .began:
            guard longPressAdmissible else { return }
            if trackpad { owner = .armed; return }
            owner = .committed
            dragging = true; holdDragging = true
            emit(.button(g.location(in: self), 1, false, clicks: 1), at: touchTime)
        case .changed:
            if holdDragging, !trackpad { emit(.absolute(g.location(in: self)), at: touchTime) }
        case .ended, .cancelled, .failed:
            if owner == .armed {
                // Lifted without moving: the click a press and its release always
                // made. A cancelled long press sends nothing.
                owner = .spent
                if g.state == .ended {
                    tapClicks = 0
                    emit(.click(g.location(in: self), 1, trackpad, clicks: 1), at: touchTime)
                }
            } else if holdDragging {
                // A long press that never began owns no button. Its failure must
                // not release a concurrent Direct pan which just acquired it.
                endPointer()
            }
        default: break
        }
    }
    @objc private func moved(_ g: UIPanGestureRecognizer) {
        let delta = g.translation(in: self); g.setTranslation(.zero, in: self)
        let finished = [.ended, .cancelled, .failed].contains(g.state)
        panActive = !finished
        if panEnabled { if g.state == .changed { onPan?(delta) }; return }
        // A finger joining or leaving moves the centroid although none moved.
        let touchesChanged = g.numberOfTouches != sequence.panTouches
        sequence.panTouches = g.numberOfTouches
        if !finished { adoptUnreportedPair(g) }
        switch owner {
        case .none, .pointer, .armed, .committed:
            pointerMoved(g, delta, finished: finished)
        case .undecided, .scroll, .zoom:
            if finished || pairBroken(g) {
                if owner == .scroll { endScroll(.touch, cancelled: finished && g.state != .ended) }
                owner = .spent
            } else {
                // The began translation is recognition travel and is never scrolled.
                if g.state == .changed, g.numberOfTouches == 2, !touchesChanged {
                    if owner == .scroll { scroll(delta, from: .touch) }
                    if pairUndecided { unclassifiedScroll.x += delta.x; unclassifiedScroll.y += delta.y }
                }
                arbitrate(g)
                zoomPair()
            }
        case .spent: break
        }
        if finished {
            // Only the single finger can hold a button at the end; a pair ends
            // without a barrier, which would also end its momentum.
            if singleFinger { endPointer() }
            if g.state == .ended { sequence.lifted = true }
            finishSequence()
        }
    }
    /// One finger is the pointer: the first finger of the sequence, followed by
    /// its own touch, so that another finger landing, moving or lifting never
    /// moves it. If it lifts while another finger stays, the sequence ends. In
    /// Direct mode its press waits until a second finger can no longer be
    /// landing, so that a two-finger gesture never clicks; the press is then
    /// sent where the drag began.
    private func pointerMoved(_ g: UIPanGestureRecognizer, _ translation: CGPoint, finished: Bool) {
        let finger = sequence.touches.first
        if let finger, finger.hasLifted, !finished { endPointer(); return }
        let location = finger?.location(in: self) ?? g.location(in: self)
        let previous = sequence.pointer ?? (location: location, time: nil)
        sequence.pointer = (location, finger?.timestamp)
        if owner == .armed, !finished {
            // The armed finger starts to drag: the press goes out once, where the
            // pointer still is, before any of the drag's motion. The button is
            // held before the owner changes, so the indicator never blinks.
            dragging = true; holdDragging = true
            owner = .committed
            emit(.button(location, 1, trackpad, clicks: 1), at: touchTime)
        }
        if owner == .none { owner = .pointer }
        if owner == .pointer, !secondFingerMayLand { owner = .committed }
        if trackpad {
            var delta = finger == nil ? translation : CGPoint(x: location.x - previous.location.x, y: location.y - previous.location.y)
            // A quick stroke moves the pointer farther than the finger, by the
            // speed between the finger's own consecutive samples; slow movement,
            // and a sample without usable timing, keep the exact motion.
            if let now = finger?.timestamp, let then = previous.time { delta = PointerAcceleration.scaled(delta, over: now - then) }
            if g.state == .changed, finger == nil || delta != .zero { emit(.relative(delta), at: touchTime) }
            return
        }
        if g.state == .began, !dragging, !sequence.pressRevoked { pendingPress = location }
        if let origin = pendingPress, finished || !secondFingerMayLand {
            pendingPress = nil
            dragging = true
            owner = .committed
            emit(.button(origin, 1, false, clicks: 1), at: touchTime)
            if location != origin { emit(.absolute(location), at: touchTime) }
        } else if g.state == .changed, pendingPress == nil, finger == nil || location != previous.location {
            emit(.absolute(location), at: touchTime)
        }
    }
    private var secondFingerMayLand: Bool {
        sequence.start.map { uptime() - $0 < Self.secondFingerWindow } ?? false
    }
    /// The single finger's interaction is over: what it holds on the Mac is
    /// released once, held keys aside, and nothing more happens until every
    /// finger lifts.
    private func endPointer() {
        owner = .spent
        releaseTouchInput()
    }
    /// A second finger landed on an uncommitted sequence: whatever the first one
    /// started ends without a click, and the pair does nothing until it is
    /// classified. Each finger is followed by its own touch.
    private func pairLanded(_ a: UITouch, _ b: UITouch) {
        pendingPress = nil
        unclassifiedScroll = .zero
        sequence.pair = [a, b]
        owner = .undecided(TwoFingerArbiter(a.location(in: self), b.location(in: self)))
    }
    /// A pair whose landing the delegate never saw is taken from the
    /// recognizer's two touches, under the same rule: only an uncommitted sequence.
    private func adoptUnreportedPair(_ g: UIGestureRecognizer) {
        guard owner == .none || owner == .pointer, sequence.pair.isEmpty, sequence.live < 2, let p = pairPoints(g) else { return }
        pendingPress = nil
        unclassifiedScroll = .zero
        owner = .undecided(TwoFingerArbiter(p.0, p.1))
    }
    private func pairPoints(_ g: UIGestureRecognizer) -> (CGPoint, CGPoint)? {
        if sequence.pair.count == 2 { return (sequence.pair[0].location(in: self), sequence.pair[1].location(in: self)) }
        return g.numberOfTouches == 2 ? (g.location(ofTouch: 0, in: self), g.location(ofTouch: 1, in: self)) : nil
    }
    /// One of the pair's fingers lifted.
    private func pairBroken(_ g: UIGestureRecognizer) -> Bool {
        g.numberOfTouches < 2 || sequence.pair.contains { $0.hasLifted }
    }
    /// Once classified, the pair keeps its owner until it is spent. Owners
    /// change before `emit`, which may re-enter this view (`cancelInput`).
    private func arbitrate(_ g: UIGestureRecognizer) {
        guard case .undecided(let pair) = owner, !pairBroken(g), let p = pairPoints(g),
              let decision = pair.decide(p.0, p.1) else { return }
        let travel = unclassifiedScroll
        unclassifiedScroll = .zero
        switch decision {
        case .scroll:
            owner = .scroll
            scroll(travel, from: .touch)
        case .zoom:
            // Local zoom takes the fingers from the Mac, as a pinch always has.
            owner = .zoom
            let focal = pinchCentroid
            releaseTouchInput()
            if owner == .zoom { pinchCentroid = focal; sequence.zoomed = (pair.a, pair.b) }
        }
    }
    /// Once neither recognizer follows the sequence and every finger has
    /// lifted, the next finger starts afresh. A recognizer that stopped while
    /// fingers are still down leaves the sequence spent until they lift.
    private func finishSequence() {
        guard !panActive, !pinchActive else { return }
        if sequence.allLifted { resetSequence() } else { owner = .spent }
    }
    /// A source's gesture begins with its first displacement. State changes
    /// before `emit`, which may re-enter this view (`cancelInput`).
    private func scroll(_ delta: CGPoint, from source: ScrollSource) {
        guard delta != .zero else { return }
        let phase: ScrollPhase = scrolling.contains(source) ? .changed : .began
        scrolling.insert(source)
        if source != .wheel {
            if phase == .began { scrollVelocity = ScrollVelocity() }
            scrollVelocity.add(delta, at: uptime())
        }
        emit(.wheel(delta, phase, source != .wheel))
    }
    /// Ends a source's gesture exactly once; a cancelled end never completes
    /// it. A continuous gesture that ends normally may carry on as momentum,
    /// whose steps follow the end.
    private func endScroll(_ source: ScrollSource, cancelled: Bool) {
        guard scrolling.remove(source) != nil else { return }
        if !cancelled, source != .wheel { startMomentum() }
        emit(.wheel(.zero, cancelled ? .cancelled : .ended, source != .wheel))
    }
    /// Momentum starts from the release velocity, measured here, so a source
    /// that has already slowed down by itself before ending gets none.
    private func startMomentum() {
        stopMomentum()
        let now = uptime()
        let carried = interrupted.flatMap { now - $0.time <= ScrollMomentum.repeatWindow ? $0.velocity : nil } ?? .zero
        interrupted = nil
        guard let m = ScrollMomentum(release: scrollVelocity.velocity(at: now), carrying: carried, at: now) else { return }
        momentum = m
        guard window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(momentumFrame))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }
    @objc private func momentumFrame(_ link: CADisplayLink) { advanceMomentum() }
    /// One momentum step at the current time; the display link calls it every frame.
    func advanceMomentum() {
        guard var m = momentum else { return }
        let step = m.step(to: uptime())
        momentum = m
        if step != .zero { emit(.wheel(step, .momentum, true)) }
        if m.isFinished { stopMomentum() }
    }
    /// Ends momentum once; the Mac sees its end before whatever stopped it.
    /// `carry`: a new touch interrupted it, and a quick flick may continue it.
    private func stopMomentum(carry: Bool = false) {
        guard let m = momentum else { return }
        momentum = nil
        momentumLink?.invalidate(); momentumLink = nil
        interrupted = carry ? (m.velocity, uptime()) : nil
        emit(.wheel(.zero, .momentumEnded, true))
    }
    @objc private func trackpadScrolled(_ g: UIPanGestureRecognizer) { indirectScroll(g, from: .trackpad) }
    @objc private func wheelScrolled(_ g: UIPanGestureRecognizer) { indirectScroll(g, from: .wheel) }
    private func indirectScroll(_ g: UIPanGestureRecognizer, from source: ScrollSource) {
        guard !panEnabled else { return }
        // Fingers on the trackpad stop momentum as they do on the screen.
        if g.state == .began { stopMomentum(carry: source == .trackpad) }
        let delta = g.translation(in: self); g.setTranslation(.zero, in: self)
        if [.began, .changed, .ended].contains(g.state) { scroll(delta, from: source) }
        if [.ended, .cancelled, .failed].contains(g.state) { endScroll(source, cancelled: g.state != .ended) }
    }
    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        guard !panEnabled else { return }
        guard window?.windowScene?.pointerLockState?.isLocked != true else { return }
        emit(.absolute(g.location(in: self)))
    }
    /// Outside local pan, the pan and the pinch follow the same two fingers,
    /// so that their arbitration, not recognition order, decides the owner.
    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        (a === motion && b === hold) || (a === hold && b === motion)
            || (!panEnabled && ((a === motion && b === pinch) || (a === pinch && b === motion)))
    }
    /// Every direct finger that lands joins the sequence and stops scroll
    /// momentum; the first one after every finger lifted starts a new sequence.
    /// A second finger makes a pair only while the first has not committed the
    /// sequence. The long press follows the first finger alone, so another
    /// finger can neither end a long-press drag nor keep a pending one alive.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.type == .direct, g === motion || g === pinch || g === hold else { return true }
        if !sequence.touches.contains(where: { $0 === touch }) { fingerLanded(touch) }
        return g !== hold || sequence.touches.first === touch
    }
    private func fingerLanded(_ touch: UITouch) {
        if sequence.allLifted { resetSequence(start: uptime()); sequence.pointer = (touch.location(in: self), touch.timestamp) }
        if momentum != nil { stopMomentum(carry: true); sequence.stoppedMomentum = true }
        if owner == .pointer, !secondFingerMayLand { owner = .committed }
        let first = sequence.touches.first { !$0.hasLifted }
        sequence.touches.append(touch)
        // An armed long press has sent nothing yet, so the pair takes over cleanly.
        if let first, sequence.live == 2, owner == .none || owner == .pointer || owner == .armed { pairLanded(first, touch) }
    }
    /// Outside local pan the pinch may begin only for a pair, and the long press
    /// only on a single uncommitted finger: a pointer that owns its sequence is
    /// never taken over, and a pending long press never blocks a pinch.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard !panEnabled else { return super.gestureRecognizerShouldBegin(g) }
        if g === pinch { return pairUndecided || owner == .zoom }
        if g === hold { return longPressAdmissible }
        return super.gestureRecognizerShouldBegin(g)
    }
    /// A two-finger tap becomes a right-click only after it can no longer be
    /// the first tap of the local toolbar double tap, so neither tap of that
    /// gesture reaches the Mac. The one-finger tap already waits for `right`.
    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRequireFailureOf b: UIGestureRecognizer) -> Bool {
        a === right && b === toolbarToggle
    }
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

    private func hardwareTouches(_ touches: Set<UITouch>, event: UIEvent?, ended: Bool) {
        guard !panEnabled, let t = touches.first else { return }
        if t.type == .pencil {
            emit(.absolute(t.location(in: self)), at: t.timestamp)
            if t.phase == .began { emit(.button(t.location(in: self), 1, false), at: t.timestamp) }
            // The lift releases the Pencil's button, never keys held on the keyboard.
            if ended { emit(.pointerRelease) }
        } else if t.type == .indirectPointer {
            guard window?.windowScene?.pointerLockState?.isLocked != true else { return }
            let m = event?.buttonMask ?? []
            let mask: UInt8 = (m.contains(.primary) ? 1 : 0) | (m.contains(.secondary) ? 4 : 0) | (m.contains(.button(3)) ? 2 : 0)
            emit(.button(t.location(in: self), ended ? 0 : mask, false), at: t.timestamp)
        }
    }
    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { hardwareTouches(t, event: e, ended: false) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { hardwareTouches(t, event: e, ended: false) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { hardwareTouches(t, event: e, ended: true) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) {
        // Recognizers own finger cancellation. UIKit cancels their raw touches
        // on takeover; that is not cancellation of the recognized drag.
        if t.contains(where: { $0.type != .direct }) { cancelInput() }
    }

    private var physicalKeys: [UIKeyboardHIDUsage: UInt32] = [:]
    private func keySymbol(_ key: UIKey) -> UInt32? {
        let special: [UIKeyboardHIDUsage: UInt32] = [.keyboardReturnOrEnter: 0xff0d, .keyboardEscape: 0xff1b,
            .keyboardDeleteOrBackspace: 0xff08, .keyboardTab: 0xff09, .keyboardLeftArrow: 0xff51,
            .keyboardUpArrow: 0xff52, .keyboardRightArrow: 0xff53, .keyboardDownArrow: 0xff54,
            .keyboardLeftControl: 0xffe3, .keyboardRightControl: 0xffe4, .keyboardLeftShift: 0xffe1,
            .keyboardRightShift: 0xffe2, .keyboardLeftAlt: 0xffe9, .keyboardRightAlt: 0xffea,
            .keyboardLeftGUI: 0xffeb, .keyboardRightGUI: 0xffec]
        if let s = special[key.keyCode] { return s }
        let shortcut = !key.modifierFlags.intersection([.command, .control]).isEmpty
        return (shortcut ? key.charactersIgnoringModifiers : key.characters).unicodeScalars.first.flatMap { $0.value < 128 ? $0.value : nil }
    }
    /// Every physical key reaches the Mac unchanged (no local shortcut);
    /// `pressesBegan`/`pressesEnded` delegate here so tests drive this path.
    func keyDown(_ code: UIKeyboardHIDUsage, symbol: UInt32?) {
        if let symbol { physicalKeys[code] = symbol; emit(.key(symbol, true)) }
    }
    func keyUp(_ code: UIKeyboardHIDUsage) {
        if let s = physicalKeys.removeValue(forKey: code) { emit(.key(s, false)) }
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { if let k = p.key { keyDown(k.keyCode, symbol: keySymbol(k)) } }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for p in presses { if let k = p.key { keyUp(k.keyCode) } }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { physicalKeys.removeAll(); cancelInput() }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            let name = toolbarVisible ? String(localized: "Hide session controls") : String(localized: "Show session controls")
            return [UIAccessibilityCustomAction(name: name) { [weak self] _ in self?.toggleToolbarForAccessibility() ?? false }]
        }
        set {}
    }
    /// VoiceOver's two-finger double tap (Magic Tap) is the same local toggle.
    override func accessibilityPerformMagicTap() -> Bool { toggleToolbarForAccessibility() }
    /// Activation is local: returning true stops VoiceOver from synthesizing a
    /// tap, which would otherwise become a click on the Mac.
    override func accessibilityActivate() -> Bool { _ = toggleToolbarForAccessibility(); return true }
    private func toggleToolbarForAccessibility() -> Bool {
        guard let onToolbarToggle else { return false }
        onToolbarToggle()
        return true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowSceneChanged?(window?.windowScene)
        report()
        if window != nil { becomeFirstResponder() } else { cancelInput() }
        bindMice()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        report()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        report()
    }

    private func report() {
        guard let window else { return }
        let scale = traitCollection.displayScale
        contentScaleFactor = scale
        let drawable = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if metalLayer.drawableSize != drawable { metalLayer.drawableSize = drawable }
        let orientation: String = switch window.windowScene?.effectiveGeometry.interfaceOrientation {
        case .landscapeLeft: "landscapeLeft"
        case .landscapeRight: "landscapeRight"
        case .portrait: "portrait"
        case .portraitUpsideDown: "portraitUpsideDown"
        default: "unknown"
        }
        // SwiftUI can transiently expand this view during keyboard dismissal.
        // The session occupies the physical window; keyboard chrome must not
        // redefine the remote display or remove the home-indicator inset.
        let g = ViewportGeometry(boundsPoints: window.bounds.size, displayScale: scale, safeArea: window.safeAreaInsets,
                                 drawablePixels: drawable, interfaceOrientation: orientation,
                                 maximumFramesPerSecond: window.screen.maximumFramesPerSecond)
        guard !g.usefulPixels.isEmpty else { return }    // intermediate scene layout has no usable viewport yet
        guard g != reported else { return }
        reported = g
        onGeometry?(g)
    }
}

// UIKit locations/deltas are converted once by the controller's ViewportTransform.
enum ViewInput {
    /// A press or click from a primary touch declares how many clicks it makes
    /// (`clicks`); 0, as for every other source, leaves the count to the host.
    case absolute(CGPoint), relative(CGPoint), button(CGPoint, UInt8, Bool, clicks: UInt8 = 0), click(CGPoint, UInt8, Bool, clicks: UInt8 = 0)
    /// Scroll displacement in view points, its gesture phase, and whether the
    /// source is continuous (touch, trackpad) rather than a discrete wheel.
    case wheel(CGPoint, ScrollPhase, Bool), key(UInt32, Bool), release, pointerRelease

    /// Anything but pointer motion, momentum's own steps and the end of a
    /// gesture stops momentum: a new gesture, press or key changes what
    /// scrolling means.
    var endsMomentum: Bool {
        switch self {
        case .absolute, .relative: false
        case .wheel(_, let phase, _): phase == .began || phase == .changed
        default: true
        }
    }

    /// Pointer motion, a press, a scroll or a secondary click: the next tap is
    /// a click of its own. Keys and releases leave a run of taps open; the
    /// view's release barriers end it themselves.
    var endsClickRun: Bool {
        switch self {
        case .absolute, .relative, .button, .wheel: true
        case .click(_, let mask, _, _): mask != 1
        case .key, .release, .pointerRelease: false
        }
    }

    /// Click, press, scroll or a non-modifier key-down: deliberate work on the
    /// Mac, which dismisses the toolbar. Pointer motion (including hover on the
    /// way to the toolbar), releases, key-ups and modifiers do not.
    var isIntentionalRemoteAction: Bool {
        switch self {
        case .click: true
        case .wheel(_, let phase, _): phase == .began || phase == .changed
        case .button(_, let mask, _, _): mask != 0
        case .key(let keysym, let down): down && !(0xffe1...0xffee).contains(keysym) // X11 modifier keysyms
        case .absolute, .relative, .release, .pointerRelease: false
        }
    }
}
