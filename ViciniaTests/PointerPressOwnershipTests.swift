// Vicinia — who presses the pointer's buttons: a touch, a pointer device's
// contact, the Apple Pencil or the locked mouse, one at a time; and what a
// press that never reached the Mac leaves behind.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

/// What the view sent to the controller, without scrolling.
private enum Sent: Equatable {
    case move, press(UInt8), pointerRelease, release, down(UInt32), up(UInt32)
}

private extension Hand {
    var sent: [Sent] {
        inputs.compactMap {
            switch $0 {
            case .absolute, .relative: .move
            case .button(_, let mask, _, _): .press(mask)
            case .click(_, let mask, _, _): .press(mask)
            case .key(let key, let down): down ? .down(key) : .up(key)
            case .release: .release
            case .pointerRelease: .pointerRelease
            case .wheel: nil
            }
        }
    }
    /// The drag indicator's states from now on.
    func indicator() -> () -> [Bool] {
        var states: [Bool] = []
        view.onTouchDrag = { states.append($0) }
        return { states }
    }
    /// A long press on finger 0 until `liftHeld`: it presses in Direct mode
    /// and arms the drag in Trackpad mode.
    func pressAndHold() {
        land(0)
        clock.now += 0.4
        sendHold(.began)
    }
    func liftHeld() {
        lift(0)
        sendHold(.ended)
    }
    /// One finger taps, or two do, as the tap's recognizer reports it.
    func tap(fingers count: Int = 1) {
        land(0)
        let sample = TapSample()
        sample.point = fingers.points[0]
        sample.send(to: view, count == 1 ? "tapped:" : "rightTapped:")
        lift(0)
    }
}

/// The event of a pointer device's touch, with the buttons it reports.
@MainActor private final class ButtonEvent: UIEvent {
    var buttons: UIEvent.ButtonMask = []
    override var buttonMask: UIEvent.ButtonMask { buttons }
}

/// A contact other than a finger: a pointer device's, from its first button
/// down until it lets go of every button, or the Apple Pencil's.
@MainActor private final class Contact {
    private let view: DesktopView
    private let touch: FingerTouch
    private let event = ButtonEvent()
    init(_ view: DesktopView, _ type: UITouch.TouchType, at point: CGPoint = CGPoint(x: 200, y: 150)) {
        self.view = view
        touch = FingerTouch(FingerSet([point]), 0)
        touch.touchType = type
    }
    func began(_ buttons: UIEvent.ButtonMask = [.primary]) {
        touch.touchPhase = .began
        event.buttons = buttons
        view.touchesBegan([touch], with: event)
    }
    /// The contact ends; UIKit may report other touches in the same set.
    func ended(with others: [UITouch] = []) {
        touch.touchPhase = .ended
        event.buttons = []
        view.touchesEnded(Set([touch] + others), with: event)
    }
    /// UIKit takes the contact away.
    func cancelled() {
        touch.touchPhase = .cancelled
        event.buttons = []
        view.touchesCancelled([touch], with: event)
    }
}

private let command: UInt32 = 0xffeb

@Suite("Pointer press admission")
@MainActor struct PointerPressAdmissionTests {
    /// A Pencil that lands while input is closed presses nothing. Its lift,
    /// once input is open again, releases nothing: a press another source
    /// began meanwhile keeps its button and its armed modifier.
    @Test func aPencilRefusedAtLandingReleasesNothingWhenItLifts() {
        let hand = Hand(trackpad: false, [])
        let pencil = Contact(hand.view, .pencil), mouse = Contact(hand.view, .indirectPointer)
        hand.view.admitsInput = { _ in false }
        pencil.began()
        #expect(hand.sent == [.move])
        hand.view.admitsInput = nil
        hand.view.toggleModifier(.command)
        mouse.began()
        pencil.ended()
        #expect(hand.sent == [.move, .down(command), .press(1), .move])
        #expect(hand.view.modifierState(.command) == .armed)
        mouse.ended()
        #expect(hand.sent == [.move, .down(command), .press(1), .move, .press(0), .up(command)])
    }

    /// A reset of input ends the Pencil's press. The Pencil still on the
    /// screen then only moves the pointer, and its lift releases nothing of
    /// a press begun after the reset.
    @Test func aPencilPressEndedByAResetReleasesNothingWhenItLifts() {
        let hand = Hand(trackpad: false, [])
        let pencil = Contact(hand.view, .pencil), mouse = Contact(hand.view, .indirectPointer)
        pencil.began()
        hand.view.cancelInput()
        mouse.began()
        pencil.ended()
        #expect(hand.sent == [.move, .press(1), .release, .press(1), .move])
        mouse.ended()
        #expect(hand.sent.last == .press(0))
    }

    /// The Pencil alone: it presses where it lands and its lift releases the
    /// pointer only.
    @Test func aPencilPressesAndItsLiftReleasesThePointer() {
        let hand = Hand(trackpad: false, [])
        let pencil = Contact(hand.view, .pencil)
        pencil.began()
        pencil.ended()
        #expect(hand.sent == [.move, .press(1), .move, .pointerRelease])
    }

    /// A button of the locked mouse pressed while input is closed is not
    /// remembered: the next press carries its own button only, and the stale
    /// release sends nothing.
    @Test func aLockedMousePressRefusedWhileClosedLeavesNoButton() {
        let hand = Hand(trackpad: true, [])
        hand.view.admitsInput = { _ in false }
        hand.view.mouseButton(1, pressed: true)
        hand.view.admitsInput = nil
        hand.view.mouseButton(4, pressed: true)
        hand.view.mouseButton(1, pressed: false)
        #expect(hand.sent == [.press(4)])
        hand.view.mouseButton(4, pressed: false)
        #expect(hand.sent == [.press(4), .press(0)])
    }

    /// A reset of input ends the locked mouse's press. The release of that
    /// button later sends nothing: a touch that pressed after the reset keeps
    /// its button and its armed modifier until its own lift.
    @Test func aLockedMouseReleaseAfterAResetReleasesNothing() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        hand.view.mouseButton(1, pressed: true)
        hand.view.cancelInput()
        hand.view.toggleModifier(.command)
        hand.pressAndHold()
        hand.view.mouseButton(1, pressed: false)
        #expect(hand.sent == [.press(1), .release, .down(command), .press(1)])
        #expect(hand.view.modifierState(.command) == .armed)
        hand.liftHeld()
        #expect(hand.sent == [.press(1), .release, .down(command), .press(1), .pointerRelease, .up(command)])
    }

    /// The locked mouse alone: each change sends the buttons it holds.
    @Test func theLockedMouseSendsTheButtonsItHolds() {
        let hand = Hand(trackpad: true, [])
        hand.view.mouseButton(1, pressed: true)
        hand.view.mouseButton(4, pressed: true)
        hand.view.mouseButton(1, pressed: false)
        hand.view.mouseButton(4, pressed: false)
        #expect(hand.sent == [.press(1), .press(5), .press(4), .press(0)])
    }
}

@Suite("Pointer press ownership")
@MainActor struct PointerPressOwnershipTests {
    /// While a touch holds the button, a pointer device's contact only moves
    /// the pointer: it neither presses nor, when it ends, releases. The drag
    /// stays shown until the finger lifts, which releases once.
    @Test func aPointerContactDuringATouchDragOnlyMovesThePointer() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator(), mouse = Contact(hand.view, .indirectPointer)
        hand.pressAndHold()
        mouse.began()
        mouse.ended()
        #expect(hand.sent == [.press(1), .move, .move])
        #expect(states() == [true])
        hand.liftHeld()
        #expect(hand.sent == [.press(1), .move, .move, .pointerRelease])
        #expect(states() == [true, false])
    }

    /// While a pointer device's contact holds a button, a touch presses
    /// nothing and shows no drag, and its lift releases nothing: the button
    /// goes up when the contact lets go.
    @Test func aTouchDuringAPointerContactsPressPressesNothing() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator(), mouse = Contact(hand.view, .indirectPointer)
        mouse.began()
        hand.pressAndHold()
        hand.liftHeld()
        #expect(hand.sent == [.press(1)])
        #expect(states().isEmpty)
        mouse.ended()
        #expect(hand.sent == [.press(1), .press(0)])
    }

    /// The same between the Pencil and a pointer device: the first to press
    /// keeps the button, and the other's contact only moves the pointer.
    @Test func aPointerContactDuringAPencilPressOnlyMovesThePointer() {
        let hand = Hand(trackpad: false, [])
        let pencil = Contact(hand.view, .pencil), mouse = Contact(hand.view, .indirectPointer)
        pencil.began()
        mouse.began()
        mouse.ended()
        #expect(hand.sent == [.move, .press(1), .move, .move])
        pencil.ended()
        #expect(hand.sent == [.move, .press(1), .move, .move, .move, .pointerRelease])
    }

    /// The same between a touch and the locked mouse, either way round.
    @Test func aTouchAndTheLockedMousePressOneAtATime() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator()
        hand.pressAndHold()
        hand.view.mouseButton(4, pressed: true)
        hand.view.mouseButton(4, pressed: false)
        #expect(hand.sent == [.press(1)] && states() == [true])
        hand.liftHeld()
        #expect(hand.sent == [.press(1), .pointerRelease])

        let other = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let otherStates = other.indicator()
        other.view.mouseButton(4, pressed: true)
        other.pressAndHold()
        other.liftHeld()
        #expect(other.sent == [.press(4)] && otherStates().isEmpty)
        other.view.mouseButton(4, pressed: false)
        #expect(other.sent == [.press(4), .press(0)])
    }

    /// While another source holds a button, a tap and a two-finger tap click
    /// nothing: a click would let the held button go and press it again.
    /// Once the button is free a tap clicks as ever.
    @Test func aTapWhileAnotherSourceHoldsAButtonClicksNothing() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        let mouse = Contact(hand.view, .indirectPointer)
        mouse.began([.secondary])
        hand.tap()
        hand.tap(fingers: 2)
        #expect(hand.sent == [.press(4)])
        mouse.ended()
        hand.view.mouseButton(1, pressed: true)
        hand.tap()
        hand.tap(fingers: 2)
        hand.view.mouseButton(1, pressed: false)
        #expect(hand.sent == [.press(4), .press(0), .press(1), .press(0)])
        hand.tap()
        #expect(hand.sent == [.press(4), .press(0), .press(1), .press(0), .press(1)])
    }

    /// A Trackpad long press while another source holds a button does not
    /// arm a drag, so none is shown, and its lift clicks nothing.
    @Test func aTrackpadLongPressWhileAnotherSourceHoldsAButtonDoesNotArm() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator()
        hand.view.mouseButton(1, pressed: true)
        hand.pressAndHold()
        hand.liftHeld()
        #expect(hand.sent == [.press(1)] && states().isEmpty)
        hand.view.mouseButton(1, pressed: false)
        #expect(hand.sent == [.press(1), .press(0)])
    }

    /// A long press armed before another source pressed has sent nothing,
    /// and its lift then clicks nothing: the button stays that source's.
    @Test func anArmedLongPressClicksNothingOnceAnotherSourcePresses() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.pressAndHold()
        hand.view.mouseButton(4, pressed: true)
        hand.liftHeld()
        #expect(hand.sent == [.press(4)])
        hand.view.mouseButton(4, pressed: false)
        #expect(hand.sent == [.press(4), .press(0)])
    }

    /// A contact that begins with a button the Mac has none for presses
    /// nothing and keeps no other source from pressing: a touch presses and
    /// drags, and the contact's end releases nothing.
    @Test func aContactWithNoButtonOfTheMacsOnlyMovesThePointer() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator(), mouse = Contact(hand.view, .indirectPointer)
        mouse.began([.button(4)])
        hand.pressAndHold()
        mouse.ended()
        #expect(hand.sent == [.move, .press(1), .move] && states() == [true])
        hand.liftHeld()
        #expect(hand.sent == [.move, .press(1), .move, .pointerRelease])
    }

    /// UIKit may deliver fingers and the Pencil in one set of touches. Each
    /// contact is handled, whichever comes first: the Pencil's lift is not lost.
    @Test func thePencilsLiftAmongFingersReleasesItsButton() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let pencil = Contact(hand.view, .pencil)
        pencil.began()
        pencil.ended(with: (0..<8).map { _ in FingerTouch(hand.fingers, 0) })
        #expect(hand.sent == [.move, .press(1), .move, .pointerRelease])
    }

    /// UIKit cancels a contact whose press was refused. It holds nothing, so
    /// nothing ends: a press another source began, the modifier armed for
    /// it and a key held on the keyboard all stay.
    @Test(arguments: [UITouch.TouchType.pencil, .indirectPointer])
    func aCancelledContactThatHoldsNoButtonEndsNothing(_ type: UITouch.TouchType) {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let contact = Contact(hand.view, type)
        hand.view.admitsInput = { _ in false }
        contact.began()
        hand.view.admitsInput = nil
        hand.inputs.removeAll()
        hand.view.toggleModifier(.command)
        hand.pressAndHold()
        hand.view.keyDown(.keyboardA, symbol: 0x61)
        contact.cancelled()
        #expect(hand.sent == [.down(command), .press(1), .down(0x61)])
        #expect(hand.view.modifierState(.command) == .armed)
        hand.liftHeld()
        hand.view.keyUp(.keyboardA)
        #expect(hand.sent == [.down(command), .press(1), .down(0x61), .pointerRelease, .up(command), .up(0x61)])
    }

    /// UIKit cancels the contact that holds the button: the button goes up,
    /// as at its lift, and with it the modifier armed for the press. A key
    /// held on the keyboard is not the contact's and stays down, and the
    /// button is free for another source.
    @Test(arguments: [UITouch.TouchType.pencil, .indirectPointer])
    func aCancelledContactReleasesItsButtonAndNoKey(_ type: UITouch.TouchType) {
        let hand = Hand(trackpad: false, [])
        let contact = Contact(hand.view, type)
        hand.view.toggleModifier(.command)
        contact.began()
        hand.view.keyDown(.keyboardA, symbol: 0x61)
        contact.cancelled()
        let landing: [Sent] = type == .pencil ? [.move] : []
        #expect(hand.sent == landing + [.down(command), .press(1), .down(0x61), .pointerRelease, .up(command)])
        hand.view.mouseButton(4, pressed: true)
        hand.view.keyUp(.keyboardA)
        #expect(hand.sent.suffix(2) == [.press(4), .up(0x61)])
    }

    /// A Direct long press off the desktop presses nothing on the Mac, so no
    /// drag is shown for it.
    @Test func aDirectHoldOffTheDesktopShowsNoDrag() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator()
        // The controller refuses an absolute press that is off the desktop.
        hand.view.admitsInput = { input in
            if case .button(_, let mask, false, _) = input, mask != 0 { false } else { true }
        }
        hand.pressAndHold()
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.move(0, by: CGPoint(x: 6, y: 0))
        #expect(states().isEmpty)
        hand.liftHeld()
        hand.report(.ended)
        #expect(states().isEmpty)
    }

    /// A Direct drag that begins off the desktop likewise shows no drag.
    @Test func aDirectDragOffTheDesktopShowsNoDrag() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        let states = hand.indicator()
        hand.view.admitsInput = { input in
            if case .button(_, let mask, false, _) = input, mask != 0 { false } else { true }
        }
        hand.land(0)
        hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        hand.move(0, by: CGPoint(x: 9, y: 5))
        hand.lift(0)
        hand.report(.ended)
        #expect(states().isEmpty)
    }
}
