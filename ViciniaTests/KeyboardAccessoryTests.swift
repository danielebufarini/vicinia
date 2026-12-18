// Vicinia — the keyboard accessory: its keys and keysyms, one-shot and locked
// modifiers around remote actions, arrow repeat, panels and layout; and the
// paste on the desktop, by ⌘V and by the accessory's Paste key.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

private let control: UInt32 = 0xffe3, option: UInt32 = 0xffe7, shift: UInt32 = 0xffe1, command: UInt32 = 0xffeb
private let left = AccessoryKey.arrows[0], right = AccessoryKey.arrows[3]

/// What the view sent to the controller, without pointer motion and scrolling.
private enum Sent: Equatable {
    case down(UInt32), up(UInt32), press(UInt8), click(UInt8, clicks: UInt8), release, pointerRelease
}

private func stroke(_ key: UInt32) -> [Sent] { [.down(key), .up(key)] }

private extension Hand {
    var sent: [Sent] {
        inputs.compactMap {
            switch $0 {
            case .key(let key, let down): down ? .down(key) : .up(key)
            case .button(_, let mask, _, _): .press(mask)
            case .click(_, let mask, _, let clicks): .click(mask, clicks: clicks)
            case .release: .release
            case .pointerRelease: .pointerRelease
            case .absolute, .relative, .wheel: nil
            }
        }
    }
    func modifiers() -> [ModifierState] { VirtualModifier.allCases.map { view.modifierState($0) } }
}

/// A key of a physical keyboard, as UIKit reports it in a press.
private final class KeySample: UIKey {
    private let code: UIKeyboardHIDUsage
    private let typed: String
    private let flags: UIKeyModifierFlags
    init(_ code: UIKeyboardHIDUsage, characters: String, modifiers: UIKeyModifierFlags) {
        self.code = code
        typed = characters
        flags = modifiers
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var keyCode: UIKeyboardHIDUsage { code }
    override var characters: String { typed }
    override var charactersIgnoringModifiers: String { typed }
    override var modifierFlags: UIKeyModifierFlags { flags }
}

private final class PressSample: UIPress {
    private let sample: KeySample
    init(_ code: UIKeyboardHIDUsage, characters: String = "", modifiers: UIKeyModifierFlags = []) {
        sample = KeySample(code, characters: characters, modifiers: modifiers)
        super.init()
    }
    override var key: UIKey? { sample }
}

private extension DesktopView {
    /// A physical key goes down or up through UIKit's press callbacks, which
    /// map it to its keysym.
    func pressKey(_ code: UIKeyboardHIDUsage) { pressesBegan([PressSample(code)], with: nil) }
    func releaseKey(_ code: UIKeyboardHIDUsage) { pressesEnded([PressSample(code)], with: nil) }
}

/// A long press on a modifier key, as its recognizer reports it.
@MainActor private final class HoldSample: UILongPressGestureRecognizer {
    var pressed: UIView?
    override var state: UIGestureRecognizer.State {
        get { .began }
        set {}
    }
    override var view: UIView? { pressed }
}

private extension AccessoryKey {
    static func modifier(_ modifier: VirtualModifier) -> AccessoryKey {
        AccessoryKey.modifiers.first { $0.action == .modifier(modifier) }!
    }
}

private extension KeyboardAccessoryView {
    func tap(_ key: AccessoryKey) { send(key, .touchUpInside) }
    func tap(_ modifier: VirtualModifier) { tap(.modifier(modifier)) }
    func send(_ key: AccessoryKey, _ event: UIControl.Event) {
        guard let button = button(for: key) else { Issue.record("\(key.label) is not shown"); return }
        button.sendActions(for: event)
    }
    func hold(_ modifier: VirtualModifier) {
        let sample = HoldSample()
        sample.pressed = button(for: .modifier(modifier))
        _ = perform(NSSelectorFromString("modifierHeld:"), with: sample)
    }
}

/// The software keyboard is up; its accessory uses `idiom` at the view's width.
@MainActor private func keyboard(_ hand: Hand, idiom: UIUserInterfaceIdiom = .pad) throws -> KeyboardAccessoryView {
    hand.view.keyboardShown = true
    let accessory = try #require(hand.view.inputAccessoryView as? KeyboardAccessoryView)
    accessory.idiom = idiom
    return accessory
}

@MainActor private func resize(_ accessory: KeyboardAccessoryView, to width: CGFloat) {
    accessory.frame.size.width = width
    accessory.layoutIfNeeded()
}

/// One finger taps; UIKit reports `taps` for its touch.
@MainActor private func tap(_ hand: Hand, taps: Int = 1) {
    let touch = hand.land(0)
    touch.touchTapCount = taps
    touch.touchTimestamp = hand.clock.now
    let sample = TapSample()
    sample.point = hand.fingers.points[0]
    sample.send(to: hand.view, "tapped:")
    hand.lift(0)
}

/// One finger slides and lifts: a drag in Direct mode, pointer motion in
/// Trackpad mode. `during` runs once the slide is under way.
@MainActor private func slide(_ hand: Hand, during: () -> Void = {}) {
    hand.land(0)
    hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
    hand.clock.now += DesktopView.secondFingerWindow
    hand.move(0, by: CGPoint(x: 9, y: 5))
    during()
    hand.move(0, by: CGPoint(x: 9, y: 5))
    hand.lift(0)
    hand.report(.ended)
}

/// A long press that drags: in Trackpad mode it arms and its first movement
/// presses; in Direct mode the hold presses.
@MainActor private func longPressDrag(_ hand: Hand) {
    hand.land(0)
    hand.clock.now += 0.4
    hand.sendHold(.began)
    hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
    hand.move(0, by: CGPoint(x: 6, y: 4))
    hand.lift(0)
    hand.report(.ended)
    hand.sendHold(.ended)
}

/// Two fingers flick and lift: their scroll carries on as momentum.
@MainActor private func flick(_ hand: Hand) {
    hand.land(0)
    hand.land(1)
    hand.move([0, 1], by: CGPoint(x: 0, y: -10), pan: .began)
    for _ in 0..<6 { hand.move([0, 1], by: CGPoint(x: 0, y: -10)) }
    hand.lift(0)
    hand.lift(1)
    hand.report(.ended)
}

/// Emitting the `at`-th event resets input from inside the emission, as a
/// queue overflow does.
@MainActor private func resetting(_ hand: Hand, at n: Int) {
    var count = 0
    let view = hand.view
    view.onInput = { [weak hand, weak view] input in
        hand?.inputs.append(input)
        count += 1
        if count == n { view?.cancelInput() }
    }
}

@Suite("Keyboard accessory keys")
@MainActor struct AccessoryKeyTests {
    @Test func everyKeyIsOneKeystrokeOfItsKeysym() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        var expected: [Sent] = []
        func type(_ keys: [AccessoryKey]) {
            for key in keys {
                guard case .key(let keysym) = key.action else { Issue.record("\(key.label) is not a key"); continue }
                accessory.tap(key)
                expected += stroke(keysym)
            }
        }
        type([.escape, .tab])
        accessory.tap(.symbolsPanel)
        type(AccessoryKey.symbols)
        accessory.tap(.functionsPanel)
        type(AccessoryKey.functionKeys + AccessoryKey.navigationKeys)
        #expect(hand.sent == expected)
        #expect(AccessoryKey.escape.action == .key(0xff1b))
        #expect(AccessoryKey.tab.action == .key(0xff09))
        #expect(AccessoryKey.symbols.map(\.action) == "@#[]{}\\|~`<>".unicodeScalars.map { AccessoryKey.Action.key($0.value) })
        #expect(AccessoryKey.functionKeys.map(\.action) == (UInt32(0xffbe)...0xffc9).map { AccessoryKey.Action.key($0) })
        #expect(AccessoryKey.navigationKeys.map(\.action) == [.key(0xff50), .key(0xff57), .key(0xff55), .key(0xff56), .key(0xffff)])
        #expect(AccessoryKey.arrows.map(\.action) == [.arrow(0xff51), .arrow(0xff52), .arrow(0xff54), .arrow(0xff53)])
    }

    /// The Mac's screen sharing server turns Meta into Option, while it turns
    /// both Alt and Super into Command. Option therefore goes as Meta_L and
    /// Command as Super_L: four distinct left-side keys.
    @Test func eachModifierGoesAsTheKeysymTheMacReadsAsThatModifier() {
        #expect(VirtualModifier.allCases.map(\.keysym) == [0xffe3, 0xffe7, 0xffe1, 0xffeb])
        #expect(!VirtualModifier.allCases.map(\.keysym).contains(0xffe9))  // Alt_L: Command on the Mac
    }

    @Test func forwardDeleteAndBackspaceAreDifferentKeys() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.functionsPanel)
        accessory.tap(AccessoryKey.navigationKeys[4])
        hand.view.deleteBackward()
        #expect(hand.sent == stroke(0xffff) + stroke(0xff08))
    }

    @Test func typedReturnTabAndCharactersUseTheirKeysyms() {
        let hand = Hand(trackpad: true, [])
        hand.view.insertText("a\tB\n é")
        #expect(hand.sent == stroke(0x61) + stroke(0xff09) + stroke(0x42) + stroke(0xff0d) + stroke(0x20) + stroke(0xe9))
    }

    @Test func theAccessoryIsOneViewThatExistsOnlyWithTheKeyboard() throws {
        let hand = Hand(trackpad: true, [])
        #expect(hand.view.inputAccessoryView == nil)
        let accessory = try keyboard(hand)
        hand.view.keyboardShown = false
        #expect(hand.view.inputAccessoryView == nil)
        hand.view.keyboardShown = true
        #expect(hand.view.inputAccessoryView === accessory)
    }
}

@Suite("Keyboard accessory modifiers")
@MainActor struct AccessoryModifierTests {
    @Test func tappingArmsAndClearsWithoutRemoteInput() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        #expect(hand.view.modifierState(.command) == .armed)
        accessory.tap(.command)
        #expect(hand.view.modifierState(.command) == .off)
        #expect(hand.sent.isEmpty)
    }

    @Test func holdingLocksAndHoldsTheModifierUntilTapped() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.hold(.command)
        accessory.hold(.command)
        #expect(hand.view.modifierState(.command) == .locked)
        hand.view.insertText("a")
        hand.view.insertText("b")
        #expect(hand.view.modifierState(.command) == .locked)
        accessory.tap(.command)
        #expect(hand.view.modifierState(.command) == .off)
        #expect(hand.sent == [.down(command)] + stroke(0x61) + stroke(0x62) + [.up(command)])
    }

    @Test func aOneShotModifierWrapsTheNextKeyOnly() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        hand.view.insertText("c")
        hand.view.insertText("c")
        #expect(hand.sent == [.down(command)] + stroke(0x63) + [.up(command)] + stroke(0x63))
        #expect(hand.view.modifierState(.command) == .off)
    }

    @Test func oneShotModifiersApplyInAFixedOrderAndShiftCapitalizes() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        for modifier in [VirtualModifier.command, .shift, .control] { accessory.tap(modifier) }
        hand.view.insertText("z")
        #expect(hand.sent == [.down(control), .down(shift), .down(command)] + stroke(0x5a)
                + [.up(command), .up(shift), .up(control)])
        #expect(hand.modifiers() == [.off, .off, .off, .off])
    }

    @Test func aLockedShiftCapitalizesEveryLetter() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.hold(.shift)
        hand.view.insertText("ab1")
        accessory.tap(.shift)
        #expect(hand.sent == [.down(shift)] + stroke(0x41) + stroke(0x42) + stroke(0x31) + [.up(shift)])
    }

    @Test func aOneShotAppliesToTheFirstCharacterOfAnInsertion() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        hand.view.insertText("ab")
        #expect(hand.sent == [.down(command)] + stroke(0x61) + [.up(command)] + stroke(0x62))
    }

    @Test func aOneShotSpansAPhysicalKeyFromItsDownToItsUp() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        hand.view.keyDown(.keyboardC, symbol: 0x63)
        #expect(hand.sent == [.down(command), .down(0x63)])
        hand.view.keyUp(.keyboardC)
        #expect(hand.sent == [.down(command)] + stroke(0x63) + [.up(command)])
    }

    @Test func aPhysicalModifierKeyLeavesTheOneShotArmed() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        hand.view.keyDown(.keyboardLeftShift, symbol: shift)
        hand.view.keyUp(.keyboardLeftShift)
        #expect(hand.sent == stroke(shift))
        #expect(hand.view.modifierState(.command) == .armed)
    }

    /// Steps: 0 physical Shift down, 1 accessory Shift locked, 2 physical
    /// Shift up, 3 accessory Shift unlocked. Shift goes down with its first
    /// holder and up with its last, once each.
    @Test(arguments: [[0, 1, 2, 3], [0, 1, 3, 2], [1, 0, 2, 3], [1, 0, 3, 2]])
    func physicalAndAccessoryShiftShareOneDownAndOneUp(_ order: [Int]) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        for (index, step) in order.enumerated() {
            switch step {
            case 0: hand.view.keyDown(.keyboardLeftShift, symbol: shift)
            case 1: accessory.hold(.shift)
            case 2: hand.view.keyUp(.keyboardLeftShift)
            default: accessory.tap(.shift)
            }
            #expect(hand.sent == (index == 3 ? stroke(shift) : [.down(shift)]))
        }
        #expect(hand.view.modifierState(.shift) == .off)
    }

    /// Physical modifier keys go as the keysyms the Mac reads as those
    /// modifiers: Option as Meta and Command as Super, each side a key of its own.
    @Test func physicalModifierKeysGoAsTheKeysymsTheMacReadsAsThoseModifiers() {
        let hand = Hand(trackpad: true, [])
        let keys: [(UIKeyboardHIDUsage, UInt32)] = [
            (.keyboardLeftAlt, 0xffe7), (.keyboardRightAlt, 0xffe8), (.keyboardLeftGUI, 0xffeb), (.keyboardRightGUI, 0xffec),
            (.keyboardLeftShift, 0xffe1), (.keyboardRightShift, 0xffe2), (.keyboardLeftControl, 0xffe3), (.keyboardRightControl, 0xffe4),
        ]
        for (code, _) in keys {
            hand.view.pressKey(code)
            hand.view.releaseKey(code)
        }
        #expect(hand.sent == keys.flatMap { stroke($0.1) })
    }

    /// Steps: 0 physical left Option down, 1 accessory Option locked, 2
    /// physical left Option up, 3 accessory Option unlocked. Both are the left
    /// Option key on the Mac: it goes down with its first holder and up with
    /// its last, once each.
    @Test(arguments: [[0, 1, 2, 3], [0, 1, 3, 2], [1, 0, 2, 3], [1, 0, 3, 2]])
    func physicalAndAccessoryOptionShareOneDownAndOneUp(_ order: [Int]) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        for (index, step) in order.enumerated() {
            switch step {
            case 0: hand.view.pressKey(.keyboardLeftAlt)
            case 1: accessory.hold(.option)
            case 2: hand.view.releaseKey(.keyboardLeftAlt)
            default: accessory.tap(.option)
            }
            #expect(hand.sent == (index == 3 ? stroke(option) : [.down(option)]))
        }
        #expect(hand.view.modifierState(.option) == .off)
    }

    @Test func aOneShotOptionOverThePhysicalLeftOptionAddsNoTransition() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.pressKey(.keyboardLeftAlt)
        accessory.tap(.option)
        hand.view.insertText("c")
        #expect(hand.sent == [.down(option)] + stroke(0x63))
        #expect(hand.view.modifierState(.option) == .off)
        hand.view.releaseKey(.keyboardLeftAlt)
        #expect(hand.sent == [.down(option)] + stroke(0x63) + [.up(option)])
    }

    /// The right Option key is a key of its own: the accessory's Option, the
    /// left one, neither adds to nor ends its hold, whichever comes first.
    @Test func theRightOptionKeyIsIndependentOfTheAccessorysOption() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.pressKey(.keyboardRightAlt)
        accessory.hold(.option)
        hand.view.releaseKey(.keyboardRightAlt)
        accessory.tap(.option)
        accessory.hold(.option)
        hand.view.pressKey(.keyboardRightAlt)
        accessory.tap(.option)
        hand.view.releaseKey(.keyboardRightAlt)
        #expect(hand.sent == [.down(0xffe8), .down(option), .up(0xffe8), .up(option),
                              .down(option), .down(0xffe8), .up(option), .up(0xffe8)])
    }

    @Test func aOneShotOverAPhysicallyHeldModifierAddsNoTransition() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.keyDown(.keyboardLeftGUI, symbol: command)
        accessory.tap(.command)
        hand.view.insertText("c")
        #expect(hand.sent == [.down(command)] + stroke(0x63))
        #expect(hand.view.modifierState(.command) == .off)
        hand.view.keyUp(.keyboardLeftGUI)
        #expect(hand.sent == [.down(command)] + stroke(0x63) + [.up(command)])
    }

    @Test func rightAndLeftModifiersAreSeparateKeys() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.keyDown(.keyboardRightShift, symbol: 0xffe2)
        accessory.hold(.shift)
        hand.view.keyUp(.keyboardRightShift)
        accessory.tap(.shift)
        #expect(hand.sent == [.down(0xffe2), .down(shift), .up(0xffe2), .up(shift)])
    }

    @Test func aKeystrokeNeverReleasesTheSameKeyHeldPhysically() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.keyDown(.keyboardEscape, symbol: 0xff1b)
        accessory.tap(.escape)
        hand.view.keyUp(.keyboardEscape)
        hand.view.keyDown(.keyboardA, symbol: 0x61)
        hand.view.insertText("a")
        hand.view.keyUp(.keyboardA)
        #expect(hand.sent == [.down(0xff1b), .down(0xff1b), .up(0xff1b), .down(0x61), .down(0x61), .up(0x61)])
    }

    /// Physical keys pressed while the controller accepts no input hold
    /// nothing once it reopens: locking Command sends its own down, typing the
    /// same letter its own up, and the late key-ups send nothing.
    @Test func aRejectedPhysicalKeyDownHoldsNothing() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.admitsInput = { _ in false }
        hand.view.keyDown(.keyboardLeftGUI, symbol: command)
        hand.view.keyDown(.keyboardA, symbol: 0x61)
        hand.view.admitsInput = nil
        accessory.hold(.command)
        hand.view.keyUp(.keyboardLeftGUI)
        hand.view.insertText("a")
        hand.view.keyUp(.keyboardA)
        accessory.tap(.command)
        #expect(hand.sent == [.down(command)] + stroke(0x61) + [.up(command)])
    }

    @Test func modifiersReportTheirStateToAccessibility() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        let button = try #require(accessory.button(for: .modifier(.command)))
        func check(_ value: String, selected: Bool, action: String) {
            #expect(button.accessibilityLabel == "Command")
            #expect(button.accessibilityValue == value)
            #expect(button.accessibilityTraits.contains(.selected) == selected)
            #expect(button.accessibilityCustomActions?.map(\.name) == [action])
        }
        func perform() {
            guard let action = button.accessibilityCustomActions?.first else { Issue.record("no custom action"); return }
            #expect(action.actionHandler?(action) == true)
        }
        check("Off", selected: false, action: "Lock")
        accessory.tap(.command)
        check("Next action", selected: true, action: "Lock")
        perform()
        check("Locked", selected: true, action: "Unlock")
        #expect(hand.view.modifierState(.command) == .locked)
        perform()
        check("Off", selected: false, action: "Lock")
        #expect(hand.sent == [.down(command), .up(command)])
        let symbols = try #require(accessory.button(for: .symbolsPanel))
        accessory.tap(.symbolsPanel)
        #expect(symbols.accessibilityTraits.contains(.selected))
    }
}

@Suite("Keyboard accessory modifiers on pointer actions")
@MainActor struct AccessoryPointerTests {
    @Test(arguments: [false, true]) func aOneShotSpansADragUntilItsRelease(_ trackpad: Bool) throws {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        if trackpad { longPressDrag(hand) } else { slide(hand) }
        #expect(hand.sent == [.down(command), .press(1), .pointerRelease, .up(command)])
        #expect(hand.view.modifierState(.command) == .off)
    }

    /// Option is held before the press of a drag, across its movement and
    /// past its release: a one-shot until the release, a lock until it is
    /// turned off. No other modifier goes with it.
    @Test(arguments: [false, true], [false, true])
    func optionSpansADragInEitherMode(_ trackpad: Bool, _ locked: Bool) throws {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        if locked { accessory.hold(.option) } else { accessory.tap(.option) }
        if trackpad { longPressDrag(hand) } else { slide(hand) }
        #expect(hand.sent == [.down(option), .press(1), .pointerRelease] + (locked ? [] : [.up(option)]))
        #expect(hand.modifiers() == [.off, locked ? .locked : .off, .off, .off])
        if locked { accessory.tap(.option) }
        #expect(hand.sent.last == .up(option))
        #expect(hand.sent.filter { $0 == .down(option) }.count == 1)
    }

    @Test func pointerMotionAndScrollingLeaveTheOneShotArmed() throws {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        slide(hand)
        let scroll = PanReport()
        for (state, dy) in [(UIGestureRecognizer.State.began, 4.0), (.changed, 6), (.cancelled, 0)] {
            scroll.sampleState = state
            scroll.delta = CGPoint(x: 0, y: dy)
            _ = hand.view.perform(NSSelectorFromString("trackpadScrolled:"), with: scroll)
        }
        #expect(!hand.relatives.isEmpty && !hand.wheels.isEmpty)
        #expect(hand.sent == [.pointerRelease])  // the slide's end, which holds no button
        #expect(hand.view.modifierState(.command) == .armed)
        hand.view.insertText("w")
        #expect(hand.sent == [.pointerRelease, .down(command)] + stroke(0x77) + [.up(command)])
    }

    @Test func aClickSpendsTheOneShotAndADoubleTapKeepsItsCount() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        tap(hand)
        hand.clock.now += 0.2
        tap(hand, taps: 2)
        #expect(hand.sent == [.down(command), .click(1, clicks: 1), .up(command), .click(1, clicks: 2)])
    }

    @Test func controlAppliesToASecondaryClick() throws {
        let hand = Hand(trackpad: false, [])
        let accessory = try keyboard(hand)
        accessory.tap(.control)
        TapSample().send(to: hand.view, "rightTapped:")
        #expect(hand.sent == [.down(control), .click(4, clicks: 0), .up(control)])
    }

    @Test func aHandoverEndsTheModifiedPressAndKeepsPhysicalAndLockedKeys() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        hand.view.pressKey(.keyboardLeftAlt)
        accessory.hold(.shift)
        accessory.tap(.command)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.view.cancelPointer()
        #expect(hand.sent == [.down(option), .down(shift), .down(command), .press(1), .pointerRelease, .up(command)])
        #expect(hand.modifiers() == [.off, .off, .locked, .off])
        hand.view.releaseKey(.keyboardLeftAlt)
        #expect(hand.sent.last == .up(option))
    }

    @Test func anActionTheControllerRejectsKeepsTheModifierArmedAndSendsNoModifier() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        hand.view.admitsInput = { if case .click = $0 { false } else { true } }
        accessory.tap(.command)
        tap(hand)
        #expect(hand.sent == [.click(1, clicks: 1)])
        #expect(hand.view.modifierState(.command) == .armed)
        hand.view.admitsInput = nil
        hand.clock.now += 6
        tap(hand)
        #expect(hand.sent == [.click(1, clicks: 1), .down(command), .click(1, clicks: 1), .up(command)])
    }

    @Test func lockingIsRefusedAndKeysLeaveTheOneShotArmedWhileInputIsClosed() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        hand.view.admitsInput = { _ in false }
        accessory.hold(.shift)
        #expect(hand.view.modifierState(.shift) == .off)
        accessory.tap(.shift)
        hand.view.insertText("a")
        #expect(hand.view.modifierState(.shift) == .armed)
        #expect(hand.sent == stroke(0x61))
    }
}

@Suite("Keyboard accessory overlapping actions")
@MainActor struct AccessoryOverlapTests {
    @Test func aKeyDuringAModifiedDragNeitherEndsItNorSpendsANewModifier() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        slide(hand) {
            accessory.tap(.option)
            hand.view.insertText("x")
        }
        #expect(hand.sent == [.down(command), .press(1)] + stroke(0x78) + [.pointerRelease, .up(command)])
        #expect(hand.modifiers() == [.off, .armed, .off, .off])
        hand.inputs.removeAll()
        hand.view.insertText("y")
        #expect(hand.sent == [.down(option)] + stroke(0x79) + [.up(option)])
    }

    @Test func anArrowPressedOverAnotherEndsTheFirstPress() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        accessory.send(left, .touchDown)
        accessory.send(right, .touchDown)
        accessory.send(left, .touchUpInside)  // the first press already ended
        hand.clock.now += 0.6
        hand.view.advanceKeyRepeat()
        accessory.send(right, .touchUpInside)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        #expect(hand.sent == [.down(command)] + stroke(0xff51) + [.up(command)] + stroke(0xff53) + stroke(0xff53))
    }

    @Test func lockingDuringAnActionKeepsTheModifierHeldPastIt() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        slide(hand) { accessory.hold(.command) }
        #expect(hand.sent == [.down(command), .press(1), .pointerRelease])
        #expect(hand.view.modifierState(.command) == .locked)
        accessory.tap(.command)
        #expect(hand.sent.last == .up(command))
    }

    @Test func turningAModifierOffDuringAnActionReleasesItOnce() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        slide(hand) { accessory.tap(.command) }
        #expect(hand.sent == [.down(command), .press(1), .up(command), .pointerRelease])
        #expect(hand.view.modifierState(.command) == .off)
    }

    @Test func aCancelledActionLeavesItsModifierToTheReleaseBarrier() throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.view.cancelInput()
        hand.lift(0)
        hand.report(.ended)
        hand.sendHold(.ended)
        #expect(hand.sent == [.down(command), .press(1), .release])
        #expect(hand.view.modifierState(.command) == .off)
        hand.view.insertText("k")
        #expect(hand.sent == [.down(command), .press(1), .release] + stroke(0x6b))
    }
}

@Suite("Keyboard accessory resets while emitting")
@MainActor struct AccessoryResetTests {
    @Test(arguments: 1...10) func aResetDuringAModifiedKeystrokeEndsItCleanly(_ at: Int) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        for modifier in VirtualModifier.allCases { accessory.tap(modifier) }
        resetting(hand, at: at)
        hand.view.insertText("cd")  // the reset discards the rest of the text
        let full: [Sent] = [.down(control), .down(option), .down(shift), .down(command)] + stroke(0x43)
            + [.up(command), .up(shift), .up(option), .up(control)]
        #expect(hand.sent == Array(full.prefix(at)) + [.release])
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        hand.inputs.removeAll()
        hand.view.insertText("e")
        #expect(hand.sent == stroke(0x65))
    }

    @Test(arguments: 1...3) func aResetDuringAModifiedArrowEndsItsRepeat(_ at: Int) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        resetting(hand, at: at)
        accessory.send(left, .touchDown)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        accessory.send(left, .touchUpInside)
        #expect(hand.sent == Array(([.down(command)] + stroke(0xff51)).prefix(at)) + [.release])
        #expect(hand.view.modifierState(.command) == .off)
    }

    @Test(arguments: 1...3) func aResetDuringAModifiedClickEndsIt(_ at: Int) throws {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 200)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        resetting(hand, at: at)
        tap(hand)
        #expect(hand.sent == Array([Sent.down(command), .click(1, clicks: 1), .up(command)].prefix(at)) + [.release])
        #expect(hand.view.modifierState(.command) == .off)
    }

    @Test(arguments: 1...2) func aResetDuringAPhysicalKeyForgetsIt(_ at: Int) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        resetting(hand, at: at)
        hand.view.keyDown(.keyboardC, symbol: 0x63)
        hand.view.keyUp(.keyboardC)
        #expect(hand.sent == Array([Sent.down(command), .down(0x63)].prefix(at)) + [.release])
    }

    @Test(arguments: 1...2) func aResetDuringDismissalStopsTheRemainingReleases(_ at: Int) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.hold(.control)
        accessory.hold(.command)
        resetting(hand, at: at)
        accessory.tap(.hide)
        #expect(hand.sent == [.down(control), .down(command)] + Array([Sent.up(command), .up(control)].prefix(at)) + [.release])
        #expect(hand.modifiers() == [.off, .off, .off, .off])
    }

    /// A reset while a new arrow press ends the previous press's one-shot
    /// Command ends the new press too: it sends nothing and never repeats.
    @Test func aResetWhileAnArrowReplacesAnotherEndsBothPresses() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        accessory.send(left, .touchDown)
        resetting(hand, at: 1)
        accessory.send(right, .touchDown)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        accessory.send(right, .touchUpInside)
        accessory.send(left, .touchUpInside)
        #expect(hand.sent == [.down(command)] + stroke(0xff51) + [.up(command), .release])
        hand.view.insertText("e")
        #expect(hand.sent == [.down(command)] + stroke(0xff51) + [.up(command), .release] + stroke(0x65))
    }

    /// A keystroke first ends scroll momentum; a reset there ends the
    /// keystroke too, so its one-shot Command never follows the barrier.
    @Test func aResetWhileEndingMomentumEndsTheInputThatEndedIt() throws {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        flick(hand)
        #expect(hand.sent.isEmpty)
        var ended = 0
        let view = hand.view
        view.onInput = { [weak hand, weak view] input in
            hand?.inputs.append(input)
            guard case .wheel(_, .momentumEnded, _) = input else { return }
            ended += 1
            view?.cancelInput()
        }
        hand.view.insertText("c")
        #expect(ended == 1)
        #expect(hand.sent == [.release])
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        hand.view.insertText("e")
        #expect(hand.sent == [.release] + stroke(0x65))
    }

    /// A reset during a popup key's keystroke keeps the popup, as every reset
    /// does; the next key is sent and closes it as usual.
    @Test func aResetDuringAPopupKeyKeepsThePopup() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand, idiom: .phone)
        accessory.tap(.symbolsPanel)
        resetting(hand, at: 1)
        accessory.tap(AccessoryKey.symbols[0])
        #expect(hand.sent == [.down(0x40), .release])
        #expect(accessory.panel == .symbols)
        accessory.tap(AccessoryKey.symbols[1])
        #expect(hand.sent == [.down(0x40), .release] + stroke(0x23))
        #expect(accessory.panel == nil)
    }
}

@Suite("Keyboard accessory arrow repeat")
@MainActor struct AccessoryRepeatTests {
    @Test func anArrowRepeatsAfterTheDelayAndKeepsItsOneShotForTheWholePress() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        accessory.send(left, .touchDown)
        hand.clock.now += 0.4
        hand.view.advanceKeyRepeat()
        #expect(hand.sent == [.down(command)] + stroke(0xff51))
        hand.clock.now += 0.2
        hand.view.advanceKeyRepeat()
        hand.clock.now += 0.1
        hand.view.advanceKeyRepeat()
        accessory.send(left, .touchUpInside)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        #expect(hand.sent == [.down(command)] + stroke(0xff51) + stroke(0xff51) + stroke(0xff51) + [.up(command)])
    }

    /// A brief tap on Left is one keystroke inside whichever modifier the
    /// accessory holds: Option and Command stay distinct keys, a one-shot ends
    /// with the arrow, a lock outlasts it and nothing repeats.
    @Test func aBriefArrowTapCarriesOnlyItsOwnModifierOnce() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        func briefLeft() {
            accessory.send(left, .touchDown)
            hand.clock.now += 0.1
            hand.view.advanceKeyRepeat()
            accessory.send(left, .touchUpInside)
            hand.clock.now += 1
            hand.view.advanceKeyRepeat()
        }
        accessory.tap(.option)
        briefLeft()
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        accessory.hold(.option)
        briefLeft()
        #expect(hand.modifiers() == [.off, .locked, .off, .off])
        accessory.tap(.option)
        accessory.tap(.command)
        briefLeft()
        briefLeft()
        #expect(hand.sent == [.down(option)] + stroke(0xff51) + [.up(option)]
                + [.down(option)] + stroke(0xff51) + [.up(option)]
                + [.down(command)] + stroke(0xff51) + [.up(command)]
                + stroke(0xff51))
        #expect(hand.modifiers() == [.off, .off, .off, .off])
    }

    @Test func repeatSkipsStepsWhileInputWaitsAndNeverCatchesUp() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        var pending = true
        hand.view.inputPending = { pending }
        accessory.send(left, .touchDown)
        for _ in 0..<5 {
            hand.clock.now += 0.2
            hand.view.advanceKeyRepeat()
        }
        #expect(hand.sent == stroke(0xff51))
        pending = false
        hand.clock.now += 0.1
        hand.view.advanceKeyRepeat()
        hand.view.advanceKeyRepeat()
        #expect(hand.sent == stroke(0xff51) + stroke(0xff51))
        accessory.send(left, .touchUpInside)
    }

    @Test(arguments: [false, true]) func repeatStopsWhenTheKeyboardHidesOrInputIsCancelled(_ cancel: Bool) throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        accessory.send(left, .touchDown)
        if cancel { hand.view.cancelInput() } else { accessory.tap(.hide) }
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        accessory.send(left, .touchUpInside)  // a late release ends nothing
        #expect(hand.sent == [.down(command)] + stroke(0xff51) + [cancel ? .release : .up(command)])
    }

    @Test func repeatsDuringAPhysicalHoldOfTheSameKeyNeverReleaseIt() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.send(left, .touchDown)
        hand.view.keyDown(.keyboardLeftArrow, symbol: 0xff51)
        hand.clock.now += 0.6
        hand.view.advanceKeyRepeat()
        hand.view.keyUp(.keyboardLeftArrow)
        hand.clock.now += 0.1
        hand.view.advanceKeyRepeat()
        accessory.send(left, .touchUpInside)
        #expect(hand.sent == stroke(0xff51) + [.down(0xff51), .down(0xff51), .up(0xff51)] + stroke(0xff51))
    }

    @Test func voiceOverActivatesAnArrowAsOneKeystroke() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.command)
        let button = try #require(accessory.button(for: left))
        #expect(button.accessibilityActivate())
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        #expect(hand.sent == [.down(command)] + stroke(0xff51) + [.up(command)])
    }

    @Test func anArrowHeldWhileItsPopupClosesStops() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand, idiom: .phone)
        accessory.tap(.navigationPanel)
        accessory.send(left, .touchDown)
        accessory.tap(.navigationPanel)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        #expect(hand.sent == stroke(0xff51))
        #expect(accessory.button(for: left) == nil)
    }
}

@Suite("Keyboard accessory dismissal and cancellation")
@MainActor struct AccessoryDismissalTests {
    @Test func hidingTheKeyboardEndsOnlyTheAccessorysContributions() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        var shown: [Bool] = []
        hand.view.onKeyboardShown = { shown.append($0) }
        hand.view.pressKey(.keyboardLeftAlt)
        accessory.hold(.shift)
        accessory.tap(.command)
        accessory.tap(.symbolsPanel)
        accessory.tap(.hide)
        #expect(shown == [false])
        #expect(!hand.view.keyboardShown && hand.view.inputAccessoryView == nil)
        #expect(hand.sent == [.down(option), .down(shift), .up(shift)])
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        #expect(accessory.panel == nil)
        hand.view.releaseKey(.keyboardLeftAlt)
        #expect(hand.sent.last == .up(option))
        hand.view.keyboardShown = true
        #expect(hand.view.inputAccessoryView === accessory && accessory.panel == nil)
    }

    @Test func cancellationForgetsTheAccessoryWithoutDuplicateReleases() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.hold(.command)
        hand.view.keyDown(.keyboardLeftShift, symbol: shift)
        accessory.tap(.option)
        accessory.tap(.symbolsPanel)
        hand.view.cancelInput()
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        #expect(accessory.panel == .symbols)
        hand.view.keyUp(.keyboardLeftShift)
        accessory.tap(.hide)
        #expect(hand.sent == [.down(command), .down(shift), .release])
    }

    /// Touches already on the accessory when input is cancelled belong to the
    /// input that ended: completing them after input reopens sends no key,
    /// locks no modifier, repeats no arrow and changes no panel. Fresh
    /// touches, accessibility activation and Lock work at once.
    @Test func touchesUnderWayAtCancellationDoNothingAfterIt() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.functionsPanel)
        let delete = AccessoryKey.navigationKeys[4], commandKey = AccessoryKey.modifier(.command)
        accessory.send(left, .touchDown)
        for key in [delete, commandKey, .symbolsPanel, .hide] { accessory.send(key, .touchDown) }
        hand.view.admitsInput = { _ in false }
        hand.view.cancelInput()
        hand.view.admitsInput = nil
        accessory.send(delete, .touchUpInside)
        accessory.hold(.command)                 // the long press is recognized
        accessory.send(commandKey, .touchCancel)    // and cancels its key's touch
        accessory.send(.symbolsPanel, .touchUpInside)
        accessory.send(.hide, .touchUpInside)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        accessory.send(left, .touchUpInside)
        #expect(hand.sent == stroke(0xff51) + [.release])
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        #expect(accessory.panel == .functions && hand.view.keyboardShown)

        accessory.send(delete, .touchDown)
        accessory.send(delete, .touchUpInside)
        accessory.send(commandKey, .touchDown)
        accessory.hold(.command)
        accessory.send(commandKey, .touchCancel)
        #expect(hand.view.modifierState(.command) == .locked)
        #expect(try #require(accessory.button(for: left)).accessibilityActivate())
        let unlock = try #require(accessory.button(for: commandKey)?.accessibilityCustomActions?.first)
        #expect(unlock.name == "Unlock" && unlock.actionHandler?(unlock) == true)
        #expect(hand.sent == stroke(0xff51) + [.release] + stroke(0xffff) + [.down(command)] + stroke(0xff51) + [.up(command)])
    }

    /// Touches already on the accessory when the keyboard hides belong to
    /// the input that ended: completing them after it shows again sends no
    /// key and locks no modifier. Hiding closes the panel; fresh touches work.
    @Test func touchesUnderWayAtDismissalDoNothingAfterIt() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        let commandKey = AccessoryKey.modifier(.command)
        accessory.tap(.symbolsPanel)
        for key in [left, .escape, commandKey] { accessory.send(key, .touchDown) }
        accessory.tap(.hide)
        #expect(!hand.view.keyboardShown && accessory.panel == nil)
        hand.view.keyboardShown = true
        accessory.send(.escape, .touchUpInside)
        accessory.hold(.command)
        accessory.send(commandKey, .touchCancel)
        hand.clock.now += 1
        hand.view.advanceKeyRepeat()
        accessory.send(left, .touchUpInside)
        #expect(hand.sent == stroke(0xff51))
        #expect(hand.modifiers() == [.off, .off, .off, .off])
        #expect(accessory.panel == nil)

        accessory.send(.escape, .touchDown)
        accessory.send(.escape, .touchUpInside)
        accessory.tap(.symbolsPanel)
        #expect(hand.sent == stroke(0xff51) + stroke(0xff1b))
        #expect(accessory.panel == .symbols)
    }
}

@Suite("Keyboard accessory panels and layout")
@MainActor struct AccessoryLayoutTests {
    @Test func panelsOpenSwitchAndCloseWithoutInputOrModifierChanges() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        var heightChanges = 0
        let reload = accessory.onHeightChange
        accessory.onHeightChange = { heightChanges += 1; reload?() }
        accessory.tap(.command)
        accessory.hold(.shift)
        var heights: [CGFloat] = []
        for key in [AccessoryKey.symbolsPanel, .functionsPanel, .functionsPanel, .symbolsPanel, .symbolsPanel] {
            accessory.tap(key)
            heights.append(accessory.intrinsicContentSize.height)
        }
        #expect(heights == [96, 140, 52, 96, 52])
        #expect(heightChanges == 5)
        #expect(accessory.panel == nil)
        #expect(hand.sent == [.down(shift)])
        #expect(hand.modifiers() == [.off, .off, .locked, .armed])
    }

    @Test func compactPopupsCloseAfterOneKeyWhileArrowsStayOpen() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand, idiom: .phone)
        accessory.tap(.symbolsPanel)
        accessory.tap(.escape)
        accessory.tap(.tab)
        #expect(accessory.panel == .symbols)
        accessory.tap(AccessoryKey.symbols[0])
        #expect(accessory.panel == nil)
        accessory.tap(.functionsPanel)
        accessory.tap(AccessoryKey.functionKeys[4])
        #expect(accessory.panel == nil)
        accessory.tap(.functionsPanel)
        accessory.tap(AccessoryKey.navigationKeys[0])
        #expect(accessory.panel == nil)
        accessory.tap(.navigationPanel)
        accessory.send(left, .touchDown)
        accessory.send(left, .touchUpInside)
        #expect(accessory.panel == .navigation)
        #expect(hand.sent == stroke(0xff1b) + stroke(0xff09) + stroke(0x40) + stroke(0xffc2) + stroke(0xff50) + stroke(0xff51))
    }

    @Test func aFullPanelStaysOpenWhileTyping() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.symbolsPanel)
        for key in AccessoryKey.symbols.prefix(3) { accessory.tap(key) }
        #expect(accessory.panel == .symbols)
    }

    @Test func aPanelSurvivesCancellationAndWidthChangesWithinItsPresentation() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        accessory.tap(.symbolsPanel)
        resize(accessory, to: 1032)
        hand.view.cancelInput()
        #expect(accessory.panel == .symbols && accessory.layout.presentation == .full)
        resize(accessory, to: 600)
        #expect(accessory.panel == nil && accessory.layout.presentation == .compact)
        resize(accessory, to: 800)
        #expect(accessory.panel == nil && accessory.layout.presentation == .full)
        accessory.idiom = .phone
        accessory.tap(.navigationPanel)
        resize(accessory, to: 390)
        #expect(accessory.panel == .navigation)
    }

    @Test func presentationFollowsTheAvailableWidth() {
        let cases: [(CGFloat, UIUserInterfaceIdiom, AccessoryPresentation)] = [
            (1032, .pad, .full), (834, .pad, .full), (744, .pad, .full), (628, .pad, .full), (627, .pad, .compact),
            (390, .pad, .compact), (320, .pad, .compact),
            (1032, .phone, .compact), (912, .phone, .compact), (390, .phone, .compact), (320, .phone, .compact),
        ]
        for (width, idiom, expected) in cases {
            #expect(AccessoryLayout.presentation(width: width, idiom: idiom) == expected, "\(width) pt, idiom \(idiom.rawValue)")
        }
    }

    /// The compact primary row is one row at any width, its keys sharing the
    /// width; a panel's keys keep the minimum width and wrap. Every key lies
    /// within the actual width.
    @Test func thePrimaryRowStaysOneRowAndPanelKeysKeepTheirMinimumWidth() {
        func rows(_ layout: AccessoryLayout) -> [Int] {
            Dictionary(grouping: layout.slots, by: \.frame.minY).sorted { $0.key < $1.key }.map(\.value.count)
        }
        let primary = [AccessoryKey.escape, .tab] + AccessoryKey.modifiers + [.navigationPanel, .symbolsPanel, .functionsPanel, .hide]
        let full = AccessoryLayout(width: 1032, idiom: .pad, panel: nil)
        #expect(rows(full) == [13] && full.height == 52)
        #expect(rows(AccessoryLayout(width: 1032, idiom: .pad, panel: .symbols)) == [12, 13])
        #expect(rows(AccessoryLayout(width: 1032, idiom: .pad, panel: .functions)) == [12, 5, 13])
        #expect(rows(AccessoryLayout(width: 628, idiom: .pad, panel: nil)) == [13])
        #expect(rows(AccessoryLayout(width: 390, idiom: .phone, panel: nil)) == [10])
        #expect(rows(AccessoryLayout(width: 390, idiom: .phone, panel: .functions)) == [6, 6, 5, 10])
        #expect(rows(AccessoryLayout(width: 390, idiom: .phone, panel: .navigation)) == [4, 10])
        #expect(rows(AccessoryLayout(width: 375, idiom: .phone, panel: nil)) == [10])
        #expect(rows(AccessoryLayout(width: 375, idiom: .phone, panel: .functions)) == [6, 6, 5, 10])
        #expect(rows(AccessoryLayout(width: 320, idiom: .phone, panel: nil)) == [10])
        #expect(rows(AccessoryLayout(width: 320, idiom: .phone, panel: .symbols)) == [6, 6, 10])
        #expect(rows(AccessoryLayout(width: 200, idiom: .phone, panel: nil)) == [10])
        #expect(rows(AccessoryLayout(width: 200, idiom: .phone, panel: .functions)) == [4, 4, 4, 5, 10])
        for width: CGFloat in [200, 320, 375, 390, 420, 600, 912] {
            for panel in [nil, AccessoryPanel.symbols, .functions, .navigation] {
                let layout = AccessoryLayout(width: width, idiom: .phone, panel: panel)
                let row = layout.slots.suffix(primary.count)
                #expect(row.map(\.key) == primary && Set(row.map(\.frame.minY)).count == 1, "\(width) pt")
                #expect(row.allSatisfy { abs($0.frame.width - (width - 8) / 10) < 0.001 }, "\(width) pt")
                #expect(layout.slots.dropLast(primary.count).allSatisfy { $0.frame.width >= AccessoryLayout.compactKeyWidth - 0.001 }, "\(width) pt")
                #expect(layout.slots.allSatisfy { $0.frame.minX >= 4 - 0.001 && $0.frame.maxX <= width - 4 + 0.001 }, "\(width) pt")
                #expect(zip(layout.slots, layout.slots.dropFirst()).allSatisfy {
                    $0.frame.minY != $1.frame.minY || abs($0.frame.maxX - $1.frame.minX) < 0.001
                }, "\(width) pt")
                #expect(layout.slots.allSatisfy { $0.frame.height == 44 })
                #expect(layout.height == CGFloat(Set(layout.slots.map(\.frame.minY)).count) * 44 + 8)
            }
        }
        for panel in [nil, AccessoryPanel.symbols, .functions] {
            let layout = AccessoryLayout(width: 628, idiom: .pad, panel: panel)
            #expect(layout.slots.allSatisfy { $0.frame.width >= AccessoryLayout.fullKeyWidth - 0.001 })
        }
    }

    /// The real compact accessory at narrow widths: closed it is one row of 52
    /// pt; with any popup open every shown key lies within the width and the
    /// primary row stays the bottom row, every key in it reachable.
    @Test func theCompactAccessoryKeepsEveryKeyWithinItsActualWidth() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand, idiom: .phone)
        let primary = [AccessoryKey.escape, .tab] + AccessoryKey.modifiers + [.navigationPanel, .symbolsPanel, .functionsPanel, .hide]
        for width: CGFloat in [200, 320, 375, 390, 420] {
            resize(accessory, to: width)
            #expect(accessory.intrinsicContentSize.height == 52, "\(width) pt")
            for trigger in [AccessoryKey.navigationPanel, .symbolsPanel, .functionsPanel] {
                accessory.tap(trigger)
                let height = accessory.intrinsicContentSize.height
                let shown = accessory.subviews.compactMap { $0 as? AccessoryKeyButton }.filter { !$0.isHidden }
                #expect(shown.allSatisfy { $0.frame.minX >= 0 && $0.frame.maxX <= width + 0.001 && $0.frame.maxY <= height }, "\(width) pt")
                let row = primary.compactMap { accessory.button(for: $0) }
                #expect(row.count == primary.count && row.allSatisfy { $0.frame.maxY == height - 4 }, "\(width) pt")
                accessory.tap(trigger)
            }
        }
        #expect(hand.sent.isEmpty)
    }
}

@Suite("Paste on the desktop")
@MainActor struct DesktopPasteTests {
    private static let pasteCommand = #selector(UIResponderStandardEditActions.paste(_:))
    private static func v(_ modifiers: UIKeyModifierFlags = .command) -> Set<UIPress> {
        [PressSample(.keyboardV, characters: "v", modifiers: modifiers)]
    }

    /// Pastes the view reported, with the clipboard items handed over (nil: to be read).
    @MainActor private final class Pastes {
        var items: [[NSItemProvider]?] = []
    }
    /// The controller's part: `allow` lets the Mac's keystroke through.
    private func receive(_ view: DesktopView, allow: Bool = true) -> Pastes {
        let pastes = Pastes()
        view.onPaste = { providers, keys in
            pastes.items.append(providers)
            if allow { keys() }
        }
        return pastes
    }

    @Test func commandVIsThePasteCommandOnlyWhileAPasteBringsTheClipboardOver() {
        let view = Hand(trackpad: true, []).view
        #expect(view.keyCommands == nil && !view.canPerformAction(Self.pasteCommand, withSender: nil))
        #expect(!view.pastes(characters: "v", modifiers: .command))
        view.pasteBringsClipboard = true
        let commands = view.keyCommands ?? []
        #expect(commands.count == 1 && commands.first?.input == "v" && commands.first?.modifierFlags == .command)
        #expect(commands.first?.action == Self.pasteCommand && commands.first?.wantsPriorityOverSystemBehavior == true)
        #expect(view.canPerformAction(Self.pasteCommand, withSender: nil))
        #expect(view.pastes(characters: "v", modifiers: .command))
        // With Caps Lock on the system does not let that paste read the clipboard unasked.
        #expect(!view.pastes(characters: "V", modifiers: [.command, .alphaShift]))
        for other: UIKeyModifierFlags in [[], .shift, .control, [.command, .shift], [.command, .alternate], [.command, .control],
                                          [.command, .alphaShift]] {
            #expect(!view.pastes(characters: "v", modifiers: other), "\(other.rawValue)")
        }
        #expect(!view.pastes(characters: "c", modifiers: .command))
        view.pasteBringsClipboard = false
        #expect(view.keyCommands == nil && !view.canPerformAction(Self.pasteCommand, withSender: nil))
    }

    /// ⌘V on a hardware keyboard: Command reaches the Mac as its key; the V
    /// is left to UIKit and is never a key of the Mac's, down or up. The
    /// Paste command then sends V inside the Command already held.
    @Test func commandVIsLeftToUIKitAndThePasteSendsVInsideTheHeldCommand() {
        let hand = Hand(trackpad: true, [])
        let view = hand.view
        view.pasteBringsClipboard = true
        let pastes = receive(view)
        view.pressKey(.keyboardLeftGUI)
        view.pressesBegan(Self.v(), with: nil)
        #expect(hand.sent == [.down(command)] && pastes.items.isEmpty)
        view.paste(nil)                                                    // UIKit performs the key command
        #expect(pastes.items.count == 1 && pastes.items[0] == nil)         // the clipboard is the receiver's to read
        #expect(hand.sent == [.down(command)] + stroke(0x76))
        view.pressesEnded(Self.v(), with: nil)
        #expect(hand.sent == [.down(command)] + stroke(0x76))
        view.releaseKey(.keyboardLeftGUI)
        #expect(hand.sent == [.down(command)] + stroke(0x76) + [.up(command)])
    }

    /// The same V with another modifier, or while no paste brings the
    /// clipboard over, is a key like any other.
    @Test(arguments: [false, true]) func anyOtherVIsAKeyOfTheMacs(_ bringsClipboard: Bool) {
        let hand = Hand(trackpad: true, [])
        let view = hand.view
        view.pasteBringsClipboard = bringsClipboard
        let pastes = receive(view)
        let modifiers: UIKeyModifierFlags = bringsClipboard ? [.command, .shift] : .command
        view.pressKey(.keyboardLeftGUI)
        view.pressesBegan(Self.v(modifiers), with: nil)
        view.pressesEnded(Self.v(modifiers), with: nil)
        view.releaseKey(.keyboardLeftGUI)
        #expect(hand.sent == [.down(command)] + stroke(0x76) + [.up(command)] && pastes.items.isEmpty)
    }

    /// ⌘V typed with Caps Lock on is the Mac's own paste: its two keys, and no
    /// paste here, so this device's clipboard is not read.
    @Test func commandVWithCapsLockOnIsTheMacsOwnPaste() {
        let hand = Hand(trackpad: true, [])
        let view = hand.view
        view.pasteBringsClipboard = true
        let pastes = receive(view)
        let v = Self.v([.command, .alphaShift])
        view.pressKey(.keyboardLeftGUI)
        view.pressesBegan(v, with: nil)
        #expect(hand.sent == [.down(command), .down(0x76)] && pastes.items.isEmpty)   // a key of the Mac's, not left to UIKit
        view.pressesEnded(v, with: nil)
        view.releaseKey(.keyboardLeftGUI)
        #expect(hand.sent == [.down(command)] + stroke(0x76) + [.up(command)] && pastes.items.isEmpty)
    }

    /// A paste the controller does not let through sends the Mac nothing.
    @Test func aPasteThatIsNotLetThroughSendsNoKey() {
        let hand = Hand(trackpad: true, [])
        hand.view.pasteBringsClipboard = true
        let pastes = receive(hand.view, allow: false)
        hand.view.paste(nil)
        #expect(pastes.items.count == 1 && hand.sent.isEmpty)
        hand.view.pasteBringsClipboard = false
        hand.view.paste(nil)                                               // not offered: not even reported
        #expect(pastes.items.count == 1)
    }

    /// The V left to UIKit is forgotten when input is cancelled, and its
    /// own cancellation ends nothing that is held on the Mac.
    @Test func theCancellationOfTheVLeftToUIKitKeepsWhatIsHeldOnTheMac() {
        let hand = Hand(trackpad: true, [])
        let view = hand.view
        view.pasteBringsClipboard = true
        view.pressKey(.keyboardLeftGUI)
        view.pressesBegan(Self.v(), with: nil)
        view.pressesCancelled(Self.v(), with: nil)
        #expect(hand.sent == [.down(command)])                             // Command stays held: no release barrier
        view.pressesBegan(Self.v(), with: nil)
        view.cancelInput()
        #expect(hand.sent == [.down(command), .release])
        view.pasteBringsClipboard = false
        view.pressesEnded(Self.v(), with: nil)                             // a late release of a forgotten key
        #expect(hand.sent == [.down(command), .release])
    }

    /// A copy or cut shortcut on its way to the Mac is reported before its key.
    @Test func aCopyOrCutShortcutIsReportedBeforeItReachesTheMac() throws {
        let hand = Hand(trackpad: true, [])
        let view = hand.view
        var reported: [Int] = []
        view.onCopyShortcut = { reported.append(hand.inputs.count) }
        view.insertText("cx")                                              // typed without Command: not a shortcut
        #expect(reported.isEmpty)
        let before = hand.inputs.count
        view.pressKey(.keyboardLeftGUI)
        view.pressesBegan([PressSample(.keyboardC, characters: "c", modifiers: .command)], with: nil)
        view.pressesEnded([PressSample(.keyboardC, characters: "c", modifiers: .command)], with: nil)
        view.pressesBegan([PressSample(.keyboardX, characters: "x", modifiers: .command)], with: nil)
        view.pressesEnded([PressSample(.keyboardX, characters: "x", modifiers: .command)], with: nil)
        view.releaseKey(.keyboardLeftGUI)
        #expect(reported == [before + 1, before + 3])                      // each before its own key-down, once
        let accessory = try keyboard(hand)
        accessory.tap(.command)                                            // the accessory's Command counts too
        view.insertText("c")
        #expect(reported.count == 3)
    }

    /// The Paste key is the system's paste control: it hands the clipboard's
    /// items over, and the Mac gets the whole chord, Command around V.
    @Test func thePasteKeyHandsOverTheClipboardItemsAndSendsTheWholeChord() throws {
        let hand = Hand(trackpad: true, [])
        hand.view.pasteBringsClipboard = true
        let accessory = try keyboard(hand)
        resize(accessory, to: 1032)
        let pastes = receive(hand.view)
        let control = try #require(accessory.pasteControl)
        let target = try #require(control.target)
        #expect(!(target is UIView))                                       // no view becomes a drop target for it
        #expect(target.pasteConfiguration?.acceptableTypeIdentifiers == ClipboardFormats.pasteTypes.map(\.identifier))
        let provider = NSItemProvider()
        target.paste?(itemProviders: [provider])
        #expect(pastes.items.count == 1 && pastes.items[0]?.first === provider)
        #expect(hand.sent == [.down(command)] + stroke(0x76) + [.up(command)])
        #expect(hand.view.pasteConfiguration == nil && accessory.pasteConfiguration == nil)
    }

    /// The paste control is usable only while its target says it can paste.
    /// The key always can: with nothing on this device's clipboard, or
    /// nothing that can be shared, it is still the Mac's own paste.
    @Test func thePasteKeyCanPasteWhateverTheClipboardHolds() throws {
        let hand = Hand(trackpad: true, [])
        hand.view.pasteBringsClipboard = true
        let accessory = try keyboard(hand)
        resize(accessory, to: 1032)
        let pastes = receive(hand.view)
        let target = try #require(accessory.pasteControl?.target)
        let text = NSItemProvider(object: "text" as NSString)
        let unsupported = NSItemProvider()
        unsupported.registerDataRepresentation(forTypeIdentifier: "com.adobe.pdf", visibility: .all) { completion in
            completion(Data("%PDF-1.7".utf8), nil)
            return nil
        }
        for providers in [[], [text], [unsupported]] {
            #expect(target.canPaste?(providers) == true, "\(providers.count)")
        }
        target.paste?(itemProviders: [])
        #expect(pastes.items.count == 1 && pastes.items[0]?.isEmpty == true)   // handed over, though empty: nothing is left to read
        #expect(hand.sent == [.down(command)] + stroke(0x76) + [.up(command)])
    }

    @Test func thePasteKeyIsShownOnlyWhileAPasteBringsTheClipboardOver() throws {
        let hand = Hand(trackpad: true, [])
        let accessory = try keyboard(hand)
        resize(accessory, to: 1032)
        #expect(!accessory.showsPaste && accessory.pasteControl == nil)
        #expect(!accessory.layout.slots.contains { $0.key == .paste })
        hand.view.pasteBringsClipboard = true
        let control = try #require(accessory.pasteControl)
        let slot = try #require(accessory.layout.slots.first { $0.key == .paste })
        #expect(accessory.showsPaste && !control.isHidden && control.superview === accessory)
        #expect(control.frame == slot.frame.insetBy(dx: 2, dy: 2))
        #expect(accessory.button(for: .paste) == nil)                      // never an ordinary key
        hand.view.pasteBringsClipboard = false
        #expect(control.isHidden && !accessory.layout.slots.contains { $0.key == .paste })
        // An accessory made while a paste brings the clipboard over shows it from the start.
        let later = Hand(trackpad: true, [])
        later.view.pasteBringsClipboard = true
        #expect(try keyboard(later).showsPaste)
    }

    /// With the Paste key the primary row is still one row, the key next to
    /// Hide Keyboard and every key within the width; the full row keeps its
    /// key width, so it needs one key more of room.
    @Test func thePasteKeySharesThePrimaryRow() {
        let compact = [AccessoryKey.escape, .tab] + AccessoryKey.modifiers + [.navigationPanel, .symbolsPanel, .functionsPanel, .paste, .hide]
        for width: CGFloat in [200, 320, 375, 390, 420, 600, 912] {
            for panel in [nil, AccessoryPanel.symbols, .functions, .navigation] {
                let layout = AccessoryLayout(width: width, idiom: .phone, panel: panel, paste: true)
                let row = layout.slots.suffix(compact.count)
                #expect(row.map(\.key) == compact && Set(row.map(\.frame.minY)).count == 1, "\(width) pt")
                #expect(row.allSatisfy { abs($0.frame.width - (width - 8) / 11) < 0.001 }, "\(width) pt")
                #expect(layout.slots.allSatisfy { $0.frame.minX >= 4 - 0.001 && $0.frame.maxX <= width - 4 + 0.001 }, "\(width) pt")
                #expect(layout.height == AccessoryLayout(width: width, idiom: .phone, panel: panel).height, "\(width) pt")
            }
        }
        let widest = AccessoryLayout.fullMinimumWidth + AccessoryLayout.fullKeyWidth
        #expect(AccessoryLayout.presentation(width: widest, idiom: .pad, paste: true) == .full)
        #expect(AccessoryLayout.presentation(width: widest - 1, idiom: .pad, paste: true) == .compact)
        #expect(AccessoryLayout.presentation(width: widest - 1, idiom: .pad) == .full)
        for width in [widest, 744, 1032] {
            let full = AccessoryLayout(width: width, idiom: .pad, panel: nil, paste: true)
            #expect(full.slots.count == 14 && full.height == 52 && Set(full.slots.map(\.frame.minY)).count == 1, "\(width) pt")
            #expect(full.slots.suffix(2).map(\.key) == [.paste, .hide], "\(width) pt")
            #expect(full.slots.allSatisfy { $0.frame.width >= AccessoryLayout.fullKeyWidth - 0.001 && $0.frame.maxX <= width - 4 + 0.001 }, "\(width) pt")
        }
    }
}
