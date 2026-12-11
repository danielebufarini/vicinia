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

/// A desktop tap whose recognition a reset of input can make obsolete.
/// UIKit ends every attempt at recognizing it with `reset()`, and a new
/// attempt begins only after that, so an attempt overtaken by a reset stays
/// obsolete however late UIKit recognizes it: after its fingers lifted, or
/// while new fingers land.
private final class DesktopTap: UITapGestureRecognizer {
    /// The current attempt has received a touch.
    private var underway = false
    /// The current attempt never clicks: a reset overtook it, or one of its
    /// touches landed while the controller refused input.
    private(set) var obsolete = false
    func received(whileInputOpen open: Bool) {
        underway = true
        if !open { obsolete = true }
    }
    func invalidate() { if underway { obsolete = true } }
    override func reset() {
        super.reset()
        underway = false; obsolete = false
    }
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
    /// Whether a paste here first brings this device's clipboard to the Mac
    /// (the controller's answer). While it does, ⌘V on a hardware keyboard is
    /// the system's Paste command and the accessory shows the Paste key;
    /// otherwise ⌘V is two keys like any other shortcut.
    var pasteBringsClipboard = false {
        didSet { if oldValue != pasteBringsClipboard { keyboardAccessory?.showsPaste = pasteBringsClipboard } }
    }
    /// Local only: the user pasted. The clipboard's items when the system's
    /// paste control handed them over (nil: to be read by the receiver, now),
    /// and what emits the Mac's paste keystroke.
    var onPaste: ((_ providers: [NSItemProvider]?, _ keys: () -> Void) -> Void)?
    /// Local only: a copy or cut shortcut is about to reach the Mac.
    var onCopyShortcut: (() -> Void)?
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
        // Ending momentum emits too: a reset there ends this input as well.
        let generation = resets
        if momentum != nil, input.endsMomentum { stopMomentum() }
        guard generation == resets else { return }
        if input.endsClickRun { tapClicks = 0 }
        // A press or a click is a remote action: armed modifiers are held
        // before it reaches the Mac and released after its release.
        var clickOpened = false
        switch input {
        case .button(_, let mask, _, _) where mask != 0 && !openActions.contains(.pointer):
            _ = beginAction(.pointer, first: input)
        case .click: clickOpened = beginAction(.click, first: input)
        default: break
        }
        guard generation == resets else { return }  // a reset while acquiring ended the action
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        inputEventTime = time() ?? ProcessInfo.processInfo.systemUptime
        #endif
        if case .key(let key, true) = input, commandHeld, [0x63, 0x43, 0x78, 0x58].contains(key) { onCopyShortcut?() } // ⌘C, ⌘X
        onInput?(input)
        guard generation == resets else { return }
        switch input {
        case .button(_, 0, _, _), .pointerRelease:
            touchButtonDown = false
            endAction(.pointer)
        case .click where clickOpened: endAction(.click)
        default: break
        }
    }
    var trackpad = true { didSet { if oldValue != trackpad { cancelInput() } } }
    var panEnabled = false { didSet { if oldValue != panEnabled { cancelInput() } } }
    private var isResigningFirstResponder = false
    var keyboardShown = false {
        didSet {
            guard oldValue != keyboardShown else { return }
            if !keyboardShown { endVirtualInput() }
            reloadInputViews()
            if !isResigningFirstResponder { becomeFirstResponder() }
        }
    }
    /// A touch holds the remote primary button down: a Direct drag or a
    /// long-press drag.
    private var dragging = false { didSet { updateTouchDrag() } }
    /// The controller admitted a direct-touch press. Its release can arrive
    /// after the next finger has landed and started a new local sequence.
    private var touchButtonDown = false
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
    /// - `pair`: a second finger landed on an uncommitted sequence. Nothing
    ///   reaches the Mac until UIKit recognizes the pair's pinch or its pan.
    /// - `scroll`, `zoom`: UIKit recognized the pair's pan (remote scroll) or
    ///   its pinch (local zoom) first; the pair keeps that owner.
    /// - `spent`: a finger of the pair or the pointer's finger lifted, or input
    ///   was cancelled. Nothing happens until every finger has lifted.
    private enum TouchOwner: Equatable { case none, pointer, armed, committed, pair, scroll, zoom, spent }
    private var owner = TouchOwner.none { didSet { updateTouchDrag() } }
    private var singleFinger: Bool { owner == .none || owner == .pointer || owner == .armed || owner == .committed }
    /// The pinch may act on any sequence that no single finger has committed:
    /// nothing yet, an uncommitted or armed finger, or a pair. A committed
    /// pointer or drag, a scroll and a spent sequence keep their owner. Both
    /// its recognition and its callback use this rule.
    private var pinchAdmissible: Bool { owner == .none || owner == .pointer || owner == .armed || owner == .pair }
    /// The long press may act only on a single finger that owns nothing yet: no
    /// committed or armed sequence, held button, held-back Direct press, or
    /// revoked press. Both its recognition and its callback use this rule, so a
    /// late callback can neither press twice nor arm a committed finger.
    private var longPressAdmissible: Bool {
        (owner == .none || owner == .pointer) && !dragging && pendingPress == nil
            && sequence.live <= 1 && sequence.press == .available
    }
    /// A handover or a refused landing can revoke future presses while
    /// the finger still moves the pointer.
    private enum TouchPress { case available, handedOver, refused }
    /// The current sequence: its direct touches in landing order (UIKit lets a
    /// view keep them until the sequence ends), when the first one landed, the
    /// pair's two touches, whether a touch stopped momentum, whether the pan saw
    /// every finger lift, the pointer finger's last sample, how many touches
    /// the pan and the pinch reported last, and whether it may press.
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
        var pinchTouches = 0
        var press = TouchPress.available
        var live: Int { touches.filter { !$0.hasLifted }.count }
        var allLifted: Bool { (lifted && press != .refused) || touches.allSatisfy { $0.hasLifted } }
    }
    private var sequence = TouchSequence()
    /// Whether the pan and the pinch are following the sequence; it is over
    /// once neither is and every finger has lifted.
    private var panActive = false
    private var pinchActive = false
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
    private lazy var tap = DesktopTap(target: self, action: #selector(tapped))
    private lazy var motion = UIPanGestureRecognizer(target: self, action: #selector(moved))
    private lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
    private lazy var right = DesktopTap(target: self, action: #selector(rightTapped))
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
    /// One accessory for the view's lifetime, so an open panel survives
    /// rotation and resizing while the keyboard stays up.
    private var keyboardAccessory: KeyboardAccessoryView?
    override var inputAccessoryView: UIView? {
        guard keyboardShown else { return nil }
        if let keyboardAccessory { return keyboardAccessory }
        let accessory = KeyboardAccessoryView(frame: CGRect(x: 0, y: 0, width: window?.bounds.width ?? bounds.width, height: 0))
        accessory.onKey = { [weak self] in self?.stroke($0) }
        accessory.onArrowDown = { [weak self] in self?.beginKeyRepeat($0) ?? 0 }
        accessory.onArrowUp = { [weak self] in self?.endKeyRepeat($0) }
        accessory.onModifierTap = { [weak self] in self?.toggleModifier($0) }
        accessory.onModifierHold = { [weak self] in self?.lockModifier($0) }
        accessory.onHide = { [weak self] in
            guard let self else { return }
            keyboardShown = false
            onKeyboardShown?(false)
        }
        accessory.onHeightChange = { [weak self] in self?.reloadInputViews() }
        accessory.onPaste = { [weak self] in self?.paste(with: $0) }
        accessory.showsPaste = pasteBringsClipboard
        accessory.showModifiers(modifiers)
        keyboardAccessory = accessory
        return accessory
    }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var hasText: Bool { true }
    /// Each character is one keystroke: Return and Tab as their X11 keys, any
    /// other ASCII character as its own keysym. Armed modifiers therefore
    /// apply to the first character only, locked ones to every character.
    func insertText(_ text: String) {
        let generation = resets
        for c in text.unicodeScalars where c.value < 128 {
            stroke(c.value == 10 ? 0xff0d : c.value == 9 ? 0xff09 : c.value)
            guard generation == resets else { return }  // a reset discards the rest
        }
    }
    func deleteBackward() { stroke(0xff08) }
    /// One keystroke as a remote action of its own: armed modifiers apply to
    /// it and end with it. A lowercase letter goes as its capital while Shift
    /// is held, because the Mac reads a letter's case from the keysym and
    /// Shift only as a hint: a shortcut with Shift then keeps its Shift.
    func stroke(_ key: UInt32) {
        let generation = resets
        let opened = beginAction(.stroke, first: .key(key, true))
        guard generation == resets else { return }
        keystroke((0x61...0x7a).contains(key) && shiftHeld ? key - 0x20 : key)
        guard opened, generation == resets else { return }
        endAction(.stroke)
    }
    /// Down and up of one key inside an open action. A key that a physical
    /// key already holds sends its down alone: the physical key-up remains the
    /// only release, so a synthetic up never ends a physical hold.
    private func keystroke(_ key: UInt32) {
        let generation = resets, held = physicallyHeld(key)
        emit(.key(key, true))
        guard !held, generation == resets else { return }
        emit(.key(key, false))
    }
    private var shiftHeld: Bool { [UInt32(0xffe1), 0xffe2].contains { virtualHeld.contains($0) || physicallyHeld($0) } }
    /// Command is held on the Mac, by a physical key or by the accessory.
    private var commandHeld: Bool { [UInt32(0xffeb), 0xffec].contains { virtualHeld.contains($0) || physicallyHeld($0) } }
    private func physicallyHeld(_ key: UInt32) -> Bool { physicalKeys.values.contains(key) }

    // MARK: Accessory modifiers, remote actions and arrow repeat

    /// Whether the controller would accept an input now; `nil` (no
    /// controller) accepts everything. Armed modifiers apply only to an action
    /// the controller accepts, so a press it rejects (outside the desktop, or
    /// while input is closed) leaves them armed and sends no modifier.
    var admitsInput: ((ViewInput) -> Bool)?
    private func admits(_ input: ViewInput) -> Bool { admitsInput?(input) ?? true }
    /// Whether the controller takes ordinary input now, wherever it lands.
    private var inputOpen: Bool { admits(.relative(.zero)) }
    /// Whether input emitted earlier still waits to be sent.
    var inputPending: () -> Bool = { false }
    /// The accessory's modifiers; a missing entry is off.
    private(set) var modifiers: [VirtualModifier: ModifierState] = [:] {
        didSet { keyboardAccessory?.showModifiers(modifiers) }
    }
    func modifierState(_ modifier: VirtualModifier) -> ModifierState { modifiers[modifier] ?? .off }
    /// A remote action in progress on the Mac: a pointer press until its
    /// release, an accessory arrow until it lifts, a physical key until its
    /// key-up. A click and a keystroke begin and end at once.
    private enum RemoteAction: Hashable { case pointer, click, stroke, arrow, key(UIKeyboardHIDUsage) }
    private var openActions: Set<RemoteAction> = []
    /// The action that holds the armed modifiers in `engaged`: they are
    /// released, and spent, when that action ends, whatever else is open.
    private var engagingAction: RemoteAction?
    private var engaged: Set<VirtualModifier> = []
    /// Keysyms the accessory holds on the Mac (engaged or locked modifiers).
    private var virtualHeld: Set<UInt32> = []
    /// Counts resets of local input (`cancelInput`). Emitting can re-enter
    /// the view and reset it (queue overflow): a multi-event sequence that
    /// sees the count change stops, because the reset forgot its state and the
    /// release barrier owns everything the sequence already sent.
    private var resets = 0

    /// Opens `action`, whose first event is `first`, if the controller would
    /// accept that event. Only an action that begins while no other is open
    /// takes the armed modifiers, held before its first event: an action that
    /// overlaps another neither changes the modifiers of the one in progress
    /// nor spends a modifier armed after that one began.
    private func beginAction(_ action: RemoteAction, first: ViewInput) -> Bool {
        guard admits(first) else { return false }
        let outermost = openActions.isEmpty
        openActions.insert(action)
        let armed = VirtualModifier.allCases.filter { modifierState($0) == .armed }
        guard outermost, !armed.isEmpty else { return true }
        engagingAction = action
        engaged = Set(armed)
        let generation = resets
        for modifier in armed {
            acquireVirtual(modifier.keysym)
            guard generation == resets else { return false }
        }
        return true
    }
    /// Closes `action`. If it holds armed modifiers, they are released after
    /// its last event and turn off.
    private func endAction(_ action: RemoteAction) {
        guard openActions.remove(action) != nil, engagingAction == action else { return }
        engagingAction = nil
        let spent = VirtualModifier.allCases.reversed().filter { engaged.contains($0) }
        engaged.removeAll()
        for modifier in spent { modifiers[modifier] = nil }
        releaseVirtual(spent.map(\.keysym))
    }
    /// The accessory holds a keysym; it goes down unless a physical key already holds it.
    private func acquireVirtual(_ key: UInt32) {
        guard virtualHeld.insert(key).inserted, !physicallyHeld(key) else { return }
        emit(.key(key, true))
    }
    /// The accessory lets keysyms go, in order; each goes up unless a physical
    /// key still holds it. State changes before any emission.
    private func releaseVirtual(_ keys: [UInt32]) {
        let released = keys.filter { virtualHeld.remove($0) != nil && !physicallyHeld($0) }
        let generation = resets
        for key in released {
            emit(.key(key, false))
            guard generation == resets else { return }
        }
    }

    /// A tap: off arms the modifier for the next remote action and sends
    /// nothing; armed or locked turns it off, releasing it if it is held.
    func toggleModifier(_ modifier: VirtualModifier) {
        guard modifierState(modifier) != .off else { modifiers[modifier] = .armed; return }
        modifiers[modifier] = nil
        engaged.remove(modifier)
        releaseVirtual([modifier.keysym])
    }
    /// A long press: the modifier is held on the Mac at once, across actions,
    /// until it is tapped again. Refused while the controller accepts no
    /// input, so a modifier is never shown locked without being held.
    func lockModifier(_ modifier: VirtualModifier) {
        guard modifierState(modifier) != .locked, admits(.key(modifier.keysym, true)) else { return }
        modifiers[modifier] = .locked
        engaged.remove(modifier)
        acquireVirtual(modifier.keysym)
    }

    /// Key repeat of an accessory arrow: a first keystroke at once, then one
    /// every `keyRepeatInterval` after `keyRepeatDelay` while it stays down.
    /// Repeats are local keystrokes, never a key held on the Mac, so the Mac's
    /// own repeat cannot add to them and a lost release cannot leave a key down.
    static let keyRepeatDelay: TimeInterval = 0.5
    static let keyRepeatInterval: TimeInterval = 1.0 / 15
    private struct KeyRepeat {
        let press: Int
        let key: UInt32
        var due: TimeInterval
    }
    private var keyRepeat: KeyRepeat?
    private var keyRepeatTimer: Timer?
    private var lastPress = 0
    /// An accessory arrow went down. The whole press is one remote action, so
    /// an armed modifier lasts until it lifts. One arrow repeats at a time:
    /// another press first ends this one, and a reset while it ends ends the
    /// new press too. An arrow the controller rejects sends nothing and does
    /// not repeat. Returns the press, which only its own release ends.
    func beginKeyRepeat(_ key: UInt32) -> Int {
        lastPress += 1
        let press = lastPress, generation = resets
        if let current = keyRepeat { endKeyRepeat(current.press) }
        guard generation == resets, beginAction(.arrow, first: .key(key, true)) else { return press }
        keyRepeat = KeyRepeat(press: press, key: key, due: uptime() + Self.keyRepeatDelay)
        keystroke(key)
        guard generation == resets, keyRepeat?.press == press, window != nil else { return press }
        let timer = Timer(timeInterval: Self.keyRepeatInterval, target: self, selector: #selector(keyRepeatTick),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        keyRepeatTimer = timer
        return press
    }
    /// The arrow lifted or its touch was cancelled: no further keystroke is
    /// produced and the action ends. A release of any other press does nothing.
    /// Keystrokes already queued keep their order and are sent normally.
    func endKeyRepeat(_ press: Int) {
        guard keyRepeat?.press == press else { return }
        stopKeyRepeat()
        endAction(.arrow)
    }
    /// One repeat step at the current time; the timer calls it. A step is
    /// skipped while earlier input still waits in the queue, so a slow
    /// connection slows repeats down instead of queueing them: at most one
    /// keystroke is outstanding beyond the one being sent when the arrow lifts.
    func advanceKeyRepeat() {
        guard let current = keyRepeat, uptime() >= current.due else { return }
        keyRepeat?.due = uptime() + Self.keyRepeatInterval
        guard !inputPending() else { return }
        keystroke(current.key)
    }
    @objc private func keyRepeatTick(_ timer: Timer) { advanceKeyRepeat() }
    private func stopKeyRepeat() {
        keyRepeat = nil
        keyRepeatTimer?.invalidate()
        keyRepeatTimer = nil
    }

    /// The keyboard closed: the accessory's repeat, modifiers and panel end.
    /// Only keysyms that the accessory alone holds go up; physical keys and the
    /// pointer are not the keyboard's and stay as they are.
    private func endVirtualInput() {
        stopKeyRepeat()
        openActions.remove(.arrow)
        engagingAction = nil
        engaged.removeAll()
        if !modifiers.isEmpty { modifiers.removeAll() }
        keyboardAccessory?.reset()
        releaseVirtual(VirtualModifier.allCases.reversed().map(\.keysym))
    }
    /// A reset forgets the accessory's state and sends nothing: the release
    /// barrier that follows releases every key the Mac holds from this view,
    /// the accessory's included. The open panel stays; a touch on the
    /// accessory already under way does nothing when it completes.
    private func forgetVirtualInput() {
        resets += 1
        keyboardAccessory?.invalidateInteractions()
        stopKeyRepeat()
        openActions.removeAll()
        engagingAction = nil
        engaged.removeAll()
        virtualHeld.removeAll()
        if !modifiers.isEmpty { modifiers.removeAll() }
    }

    /// External cancellation (focus loss, mode or geometry change, view removal,
    /// session and input-epoch events): everything the Mac holds from this view
    /// is released at once, held keys included, because their key-up may never
    /// arrive; they are forgotten locally, so a later key-up sends nothing. The
    /// accessory's modifiers and key repeat end too. The current touch sequence
    /// is over, so none of its later callbacks acts.
    func cancelInput() {
        endTouchOwnership(); physicalKeys.removeAll(); systemKeys.removeAll(); forgetVirtualInput(); resetPointerState(); emit(.release)
    }
    /// Releases what touches hold on the Mac: the button they pressed and the
    /// scroll they opened. Keys held on the physical keyboard are independent
    /// of touches and stay down until their own key-up. A takeover within a
    /// gesture uses it alone, so the gesture keeps its owner.
    private func releaseTouchInput() { resetPointerState(); emit(.pointerRelease) }
    /// The local pointer and touch state that a release ends.
    private func resetPointerState() { touchButtonDown = false; dragging = false; holdDragging = false; mouseButtons = 0; scrolling.removeAll(); pinchCentroid = nil; pendingPress = nil; tapClicks = 0 }
    /// Touches under way end: the sequence is spent, a tap UIKit has yet to
    /// recognize (even once its fingers lifted) never clicks, and the pointer
    /// device's contact no longer presses.
    private func endTouchOwnership() {
        if sequence.live > 0 {
            sequence.press = .refused
            owner = .spent
        } else { resetSequence() }
        tap.invalidate(); right.invalidate()
        pressingPointer = nil
    }
    private func resetSequence(start: TimeInterval? = nil) {
        sequence = TouchSequence(start: start)
        owner = .none; pendingPress = nil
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
        if sequence.press != .refused, dragging || owner == .armed || pendingPress != nil { sequence.press = .handedOver }
        if owner == .armed { owner = .committed }
        dragging = false; holdDragging = false; mouseButtons = 0; scrolling.removeAll(); pinchCentroid = nil; pendingPress = nil; emit(.pointerRelease)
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

    /// Local pan keeps the first recognizer as owner. Otherwise UIKit's own
    /// recognition decides too: a pinch it recognizes before the pan, on a
    /// sequence that no single finger has committed, takes the fingers from
    /// the Mac and zooms locally by the pinch's own scale about its centroid.
    /// The scale reported at `.began` is UIKit's recognition travel and is
    /// dropped. While the pinch does not follow just the pair (a third finger
    /// is down, or a finger has just joined or left), nothing is applied and
    /// the next step starts afresh, so the zoom never jumps.
    @objc private func pinchChanged(_ g: UIPinchGestureRecognizer) {
        pinchActive = g.state == .began || g.state == .changed
        guard !panEnabled else { localPinch(g); return }
        switch g.state {
        case .began:
            guard pinchAdmissible else { return }
            // One of the pair's own fingers already lifted: the pair is over.
            guard !pairBroken(g) else { owner = .spent; return }
            // Local zoom takes the fingers from the Mac, as a pinch always has.
            // The owner changes before `emit`, which may re-enter this view (`cancelInput`).
            owner = .zoom
            releaseTouchInput()
            guard owner == .zoom else { return }
            sequence.pinchTouches = pinchContacts(g)
            pinchCentroid = g.location(in: self)
            g.scale = 1
        case .changed:
            if owner == .zoom, pairBroken(g) { owner = .spent }
            guard owner == .zoom else { return }
            let contacts = pinchContacts(g)
            let touchesChanged = contacts != sequence.pinchTouches
            sequence.pinchTouches = contacts
            guard contacts == 2, !touchesChanged else { pinchCentroid = nil; g.scale = 1; return }
            let point = g.location(in: self)
            onZoom?(g.scale, pinchCentroid ?? point, point)
            pinchCentroid = point
            g.scale = 1
        case .ended, .cancelled, .failed:
            pinchCentroid = nil
            g.scale = 1
            if owner == .zoom { owner = .spent }
            finishSequence()
        default: break
        }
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
    /// Only a click the controller accepts continues the run: a tap it
    /// rejects (off the desktop) never makes the next one a double click.
    /// UIKit's first tap of a series ends the previous run, even rejected.
    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard !panEnabled, g.state == .ended, !tap.obsolete, !sequence.stoppedMomentum else { return }
        let taps = sequence.touches.first?.tapCount ?? 0
        if taps <= 1 { tapClicks = 0 }
        let repeats = tapClicks > 0 && taps > 1
        let clicks = repeats ? min(tapClicks + 1, AppleInputWire.maximumClicks) : 1
        let click = ViewInput.click(g.location(in: self), 1, trackpad, clicks: clicks)
        if admits(click) { tapClicks = clicks }
        emit(click, at: touchTime)
    }
    @objc private func rightTapped(_ g: UITapGestureRecognizer) {
        guard !panEnabled, g.state == .ended, !right.obsolete, !sequence.stoppedMomentum else { return }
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
            pressTouchButton(at: g.location(in: self))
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
        let generation = resets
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
        case .pair, .scroll:
            if finished || pairBroken(g) {
                if owner == .scroll { endScroll(.touch, cancelled: finished && g.state != .ended) }
                owner = .spent
            } else {
                // UIKit recognized the pair's pan, not its pinch: the pair scrolls.
                // The began translation is recognition travel and is never scrolled.
                owner = .scroll
                if g.state == .changed, g.numberOfTouches == 2, !touchesChanged { scroll(delta, from: .touch) }
            }
        case .zoom, .spent: break
        }
        if finished, generation == resets {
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
            pressTouchButton(at: location)
            guard owner == .committed else { return }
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
        if g.state == .began, !dragging, sequence.press == .available { pendingPress = location }
        if let origin = pendingPress, finished || !secondFingerMayLand {
            pendingPress = nil
            dragging = true
            owner = .committed
            pressTouchButton(at: origin)
            if owner == .committed, location != origin { emit(.absolute(location), at: touchTime) }
        } else if g.state == .changed, pendingPress == nil, finger == nil || location != previous.location {
            emit(.absolute(location), at: touchTime)
        }
    }
    private func pressTouchButton(at point: CGPoint) {
        let button = ViewInput.button(point, 1, trackpad, clicks: 1)
        if admits(button) { touchButtonDown = true }
        emit(button, at: touchTime)
    }
    private var secondFingerMayLand: Bool {
        sequence.start.map { uptime() - $0 < Self.secondFingerWindow } ?? false
    }
    /// The single finger's interaction is over: what it holds on the Mac is
    /// released once, held keys aside, and nothing more happens until every
    /// finger lifts.
    private func endPointer() {
        owner = .spent
        // Keep the ordinary stroke-end barrier when the pointer is free.
        // A refused stroke ends locally, and only its own admitted button
        // lets a stroke end an open pointer action.
        if touchButtonDown || (sequence.press != .refused && !openActions.contains(.pointer)) {
            releaseTouchInput()
        } else {
            dragging = false; holdDragging = false; pendingPress = nil
        }
    }
    /// A second finger landed on an uncommitted sequence: whatever the first one
    /// started ends without a click, and the pair does nothing until UIKit
    /// recognizes its pinch or its pan. Each finger is followed by its own touch.
    private func pairLanded(_ a: UITouch, _ b: UITouch) {
        pendingPress = nil
        sequence.pair = [a, b]
        owner = .pair
    }
    /// A pair whose landing the delegate never saw is taken from the pan's two
    /// touches, under the same rule: only an uncommitted sequence.
    private func adoptUnreportedPair(_ g: UIGestureRecognizer) {
        guard owner == .none || owner == .pointer, sequence.pair.isEmpty, sequence.live < 2, g.numberOfTouches == 2 else { return }
        pendingPress = nil
        owner = .pair
    }
    /// One of the pair's fingers lifted.
    private func pairBroken(_ g: UIGestureRecognizer) -> Bool {
        g.numberOfTouches < 2 || sequence.pair.contains { $0.hasLifted }
    }
    /// The fingers on the pinch: UIKit's pinch may follow only two of them,
    /// while the sequence counts every direct finger that landed and has not lifted.
    private func pinchContacts(_ g: UIGestureRecognizer) -> Int { max(g.numberOfTouches, sequence.live) }
    /// Once neither recognizer follows the sequence and every finger has
    /// lifted, the next finger starts afresh. A recognizer that stopped while
    /// fingers are still down leaves the sequence spent until they lift.
    private func finishSequence() {
        guard !panActive, !pinchActive else { return }
        if sequence.allLifted, sequence.press != .refused { resetSequence() } else { owner = .spent }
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
    /// The pan and the pinch never recognize together: whichever UIKit
    /// recognizes first owns the fingers. The long press follows the pan's
    /// finger, and outside local pan it does not keep a pinch from being
    /// recognized, so a second finger can still pinch over an armed long press.
    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        (a === motion && b === hold) || (a === hold && b === motion)
            || (!panEnabled && ((a === hold && b === pinch) || (a === pinch && b === hold)))
    }
    /// Every direct finger that lands joins the sequence and stops scroll
    /// momentum; the first one after every finger lifted starts a new sequence.
    /// A finger that lands while the controller refuses input revokes the
    /// sequence's press. A second finger makes a pair only while the first has
    /// not committed the sequence. The long press follows the first finger
    /// alone, so another finger can neither end a long-press drag nor keep a
    /// pending one alive.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.type == .direct else { return true }
        if !sequence.touches.contains(where: { $0 === touch }) { fingerLanded(touch) }
        if let desktopTap = g as? DesktopTap {
            desktopTap.received(whileInputOpen: sequence.press != .refused && inputOpen)
        }
        return g !== hold || sequence.touches.first === touch
    }
    private func fingerLanded(_ touch: UITouch) {
        if sequence.allLifted { resetSequence(start: uptime()); sequence.pointer = (touch.location(in: self), touch.timestamp) }
        let first = sequence.touches.first { !$0.hasLifted }
        sequence.touches.append(touch)
        if !inputOpen {
            sequence.press = .refused
            pendingPress = nil
        }
        if owner == .pointer, !secondFingerMayLand { owner = .committed }
        // An armed long press has sent nothing yet, so the pair takes over cleanly.
        if let first, sequence.live == 2, owner == .none || owner == .pointer || owner == .armed { pairLanded(first, touch) }
        // Ending momentum can synchronously cancel input. The finger and all
        // its landing state must already be visible to that cancellation.
        if momentum != nil { sequence.stoppedMomentum = true; stopMomentum(carry: true) }
    }
    /// Outside local pan the pinch may begin on any sequence that no single
    /// finger has committed, and the long press only on a single uncommitted
    /// finger: a pointer that owns its sequence is never taken over.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard !panEnabled else { return super.gestureRecognizerShouldBegin(g) }
        if g === pinch { return pinchAdmissible }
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
            let point = t.location(in: self)
            if t.phase == .began { pressingPointer = admits(.button(point, mask, false)) ? t : nil }
            // A contact that may not press only moves the pointer.
            let presses = t.phase == .began || t === pressingPointer
            emit(presses ? .button(point, ended ? 0 : mask, false) : .absolute(point), at: t.timestamp)
            if ended { pressingPointer = nil }
        }
    }
    /// The pointer device's contact (from its first button down until it lets
    /// go of every button) whose press the controller accepted. A contact
    /// whose press it refused, or that a reset of input ended, only moves the
    /// pointer: the buttons it still holds never press because input reopened.
    private weak var pressingPointer: UITouch?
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
            .keyboardRightShift: 0xffe2, .keyboardLeftAlt: 0xffe7, .keyboardRightAlt: 0xffe8,
            .keyboardLeftGUI: 0xffeb, .keyboardRightGUI: 0xffec]  // Option as Meta, which the Mac reads as Option; Alt is Command there
        if let s = special[key.keyCode] { return s }
        let shortcut = !key.modifierFlags.intersection([.command, .control]).isEmpty
        return (shortcut ? key.charactersIgnoringModifiers : key.characters).unicodeScalars.first.flatMap { $0.value < 128 ? $0.value : nil }
    }
    /// Every physical key reaches the Mac unchanged (no local shortcut but
    /// the Paste command, below); `pressBegan`/`pressEnded` delegate here.
    /// A key other than a modifier is a remote action from its down to its up,
    /// so an armed accessory modifier applies to it. A keysym the accessory
    /// already holds is not sent down again, and goes up only once neither
    /// the physical key nor the accessory holds it. A down the controller
    /// rejects (input closed) holds nothing: its key-up sends nothing and never
    /// releases the keysym for another holder.
    func keyDown(_ code: UIKeyboardHIDUsage, symbol: UInt32?) {
        guard let symbol, admits(.key(symbol, true)) else { return }
        let generation = resets
        if !(0xffe1...0xffee).contains(symbol) { _ = beginAction(.key(code), first: .key(symbol, true)) } // X11 modifier keysyms
        guard generation == resets else { return }
        physicalKeys[code] = symbol
        if !virtualHeld.contains(symbol) { emit(.key(symbol, true)) }
    }
    func keyUp(_ code: UIKeyboardHIDUsage) {
        guard let s = physicalKeys.removeValue(forKey: code) else { return }
        let generation = resets
        if !virtualHeld.contains(s) { emit(.key(s, false)) }
        guard generation == resets else { return }
        endAction(.key(code))
    }
    /// Hardware keys whose press was left to UIKit, which turns it into the
    /// Paste command: their release is UIKit's too, and sends nothing.
    private var systemKeys: Set<UIKeyboardHIDUsage> = []
    /// A hardware key went down. True: it is left to UIKit and nothing is
    /// sent; otherwise it is a key for the Mac. The `presses…` overrides
    /// delegate here and to `pressEnded` so tests drive this path.
    func pressBegan(_ code: UIKeyboardHIDUsage, symbol: UInt32?, pastes: Bool) -> Bool {
        guard pastes else { systemKeys.remove(code); keyDown(code, symbol: symbol); return false }
        systemKeys.insert(code)
        return true
    }
    /// A hardware key went up, or its press was cancelled. True: the press was UIKit's.
    func pressEnded(_ code: UIKeyboardHIDUsage) -> Bool {
        guard systemKeys.remove(code) == nil else { return true }
        keyUp(code)
        return false
    }
    /// ⌘V with no other modifier and Caps Lock off, in the keyboard's own
    /// layout, while a paste brings the clipboard over. With Caps Lock on the
    /// system would ask the user before that paste reads the clipboard: there
    /// ⌘V is two keys, the Mac's own paste.
    func pastes(characters: String, modifiers: UIKeyModifierFlags) -> Bool {
        pasteBringsClipboard && characters.lowercased() == "v"
            && modifiers.intersection([.command, .control, .alternate, .shift, .alphaShift]) == .command
    }
    // A press reaches the view before UIKit looks for a key command, and
    // UIKit performs the command only for a press passed on to it: the V of
    // ⌘V is passed on, every other key is the Mac's and never is.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let system = presses.filter { press in
            press.key.map { pressBegan($0.keyCode, symbol: keySymbol($0),
                                       pastes: pastes(characters: $0.charactersIgnoringModifiers, modifiers: $0.modifierFlags)) } ?? false
        }
        if !system.isEmpty { super.pressesBegan(system, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let system = presses.filter { press in press.key.map { pressEnded($0.keyCode) } ?? false }
        if !system.isEmpty { super.pressesEnded(system, with: event) }
    }
    /// A cancelled key of the Mac's ends all input, as before. The
    /// cancellation of a press that was UIKit's changes nothing here: the
    /// keys held on the Mac, Command among them, stay held.
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let system = presses.filter { press in press.key.map { systemKeys.remove($0.keyCode) != nil } ?? false }
        if !system.isEmpty { super.pressesCancelled(system, with: event) }
        guard system.count < presses.count else { return }
        physicalKeys.removeAll(); cancelInput()
    }

    // MARK: Paste

    /// ⌘V alone, while a paste brings the clipboard over, is the system's
    /// Paste command: asked this way, the paste may read the clipboard it
    /// carries. As two keys it could only paste what the Mac already has.
    override var keyCommands: [UIKeyCommand]? {
        guard pasteBringsClipboard else { return nil }
        let paste = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
        paste.wantsPriorityOverSystemBehavior = true
        return [paste]
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) ? pasteBringsClipboard : super.canPerformAction(action, withSender: sender)
    }
    /// The system's Paste command. The clipboard is read inside it, by the
    /// receiver, and only if its content is needed.
    override func paste(_ sender: Any?) { paste(with: nil) }
    /// A paste from the Paste command (`providers` nil) or from the Paste
    /// key, whose paste control hands the clipboard's items over itself.
    func paste(with providers: [NSItemProvider]?) {
        guard pasteBringsClipboard else { return }
        onPaste?(providers, pasteKeys)
    }
    /// The Mac's paste keystroke: V, with Command around it unless Command
    /// is already held there (as it is for ⌘V on a hardware keyboard). It is
    /// not a remote action of the accessory's: armed modifiers stay armed.
    private func pasteKeys() {
        let generation = resets, command = VirtualModifier.command.keysym, own = !commandHeld
        if own { emit(.key(command, true)) }
        for down in [true, false] {
            guard generation == resets else { return }
            emit(.key(0x76, down))
        }
        guard own, generation == resets else { return }
        emit(.key(command, false))
    }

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
