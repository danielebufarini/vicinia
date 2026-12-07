// Vicinia — a Trackpad long press arms a drag without pressing until the
// finger moves, a second finger can still pinch or scroll over it, and the
// drag indicator follows every touch drag.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

@Suite("Deferred long press")
struct DeferredLongPressTests {
    @MainActor private func clicks(_ hand: Hand) -> Int { hand.inputs.filter { if case .click = $0 { true } else { false } }.count }
    @MainActor private func armed(_ trackpad: Bool = true) -> Hand {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 100, y: 100)])
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        return hand
    }

    /// In Trackpad mode the recognized long press sends nothing to the Mac.
    @MainActor @Test func aTrackpadLongPressSendsNothingYet() {
        let hand = armed()
        #expect(hand.inputs.isEmpty)
    }

    /// The armed finger's first real movement presses once, where the pointer
    /// is, before any motion; the drag then follows that finger and releases once.
    @MainActor @Test func theFirstMovementPressesOnceBeforeTheMotion() {
        let hand = armed()
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        for _ in 0..<3 { hand.move(0, by: CGPoint(x: 4, y: 1)) }
        #expect(hand.presses == [1])
        #expect(hand.inputs.first.map { if case .button(_, 1, true, _) = $0 { true } else { false } } == true)
        #expect(hand.relatives == Array(repeating: CGPoint(x: 4, y: 1), count: 3))
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(hand.releases == 0 && hand.pointerReleases == 1 && clicks(hand) == 0)
    }

    /// A second finger landing while the long press is only armed cancels it
    /// with nothing sent, and the pair is UIKit's: its pinch zooms (the delayed
    /// asymmetric pinch) or its pan scrolls. Neither ever clicks.
    @MainActor @Test(arguments: [true, false])
    func aSecondFingerBeforeTheMovementMakesAPairWithoutAClick(_ pinch: Bool) {
        let hand = armed()
        hand.land(1)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        if pinch {
            hand.pinchDown()
            for step in 0..<7 { hand.move(1, by: CGPoint(x: -4, y: 0), pan: nil, pinch: step == 0 ? .began : .changed) }
        } else {
            hand.move([0, 1], by: CGPoint(x: 0, y: 12), pan: .began)
            for _ in 0..<6 { hand.move([0, 1], by: CGPoint(x: 0, y: 4)) }
        }
        hand.sendHold(.changed)
        hand.lift(0); hand.lift(1)
        hand.sendHold(.ended)
        if pinch { hand.sendPinch(.ended) } else { hand.report(.ended) }
        #expect(pinch ? !hand.zooms.isEmpty && hand.wheels.isEmpty : hand.zooms.isEmpty && !hand.wheels.isEmpty)
        #expect(hand.presses.isEmpty && clicks(hand) == 0 && hand.relatives.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == (pinch ? 1 : 0))        // the zoom's takeover barrier only
    }

    /// Once the movement has pressed, a second finger is ignored: no pinch,
    /// no scroll, no early release, and the pointer keeps its own finger.
    @MainActor @Test func aSecondFingerAfterThePressIsIgnored() {
        let hand = armed()
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.move(0, by: CGPoint(x: 4, y: 0))
        hand.land(1)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        let mark = hand.inputs.count
        hand.move(1, by: CGPoint(x: -8, y: 0))
        hand.move(0, by: CGPoint(x: 3, y: 0))
        #expect(hand.since(mark).relatives == [CGPoint(x: 3, y: 0)])
        #expect(hand.since(mark).releases == 0 && hand.since(mark).pointerReleases == 0 && hand.wheels.isEmpty)
    }

    /// Lifting the armed finger without moving it clicks exactly once.
    @MainActor @Test func liftingWithoutMovingClicksOnce() {
        let hand = armed()
        hand.lift(0)
        hand.sendHold(.ended)
        #expect(clicks(hand) == 1 && hand.presses.isEmpty && hand.releases == 0 && hand.pointerReleases == 0)
        #expect(hand.inputs.count == 1)
    }

    /// Cancellation before the press sends nothing, and nothing that arrives
    /// later brings the armed press back.
    @MainActor @Test(arguments: ["recognizer", "input", "pointer", "mode"])
    func cancellingAnArmedLongPressSendsNothing(_ how: String) {
        let hand = armed()
        switch how {
        case "recognizer": hand.sendHold(.cancelled)
        case "input": hand.view.cancelInput()
        case "pointer": hand.view.cancelPointer()
        default: hand.view.trackpad = false
        }
        let mark = hand.inputs.count
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.move(0, by: CGPoint(x: 4, y: 0))
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        let after = hand.since(mark)
        #expect(after.presses == 0 && clicks(hand) == 0)
        #expect(hand.inputs.allSatisfy { if case .button = $0 { false } else { true } })
    }

    /// An armed long press does not survive its sequence: after input is
    /// revoked and the fingers lift, a new touch is an ordinary pointer.
    @MainActor @Test func noArmedStateCrossesSequences() {
        let hand = armed()
        hand.view.cancelInput()
        hand.lift(0)
        hand.report(.ended)
        hand.land(2)
        hand.move(2, by: CGPoint(x: 0, y: 12), pan: .began)
        hand.move(2, by: CGPoint(x: 4, y: 0))
        hand.lift(2)
        hand.report(.ended)
        #expect(hand.presses.isEmpty && clicks(hand) == 0)
        #expect(hand.relatives == [CGPoint(x: 4, y: 0)])
    }

    /// A second finger already down keeps the long press from arming at all.
    @MainActor @Test func anEligiblePairNeverArms() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0)
        hand.clock.now += 0.2
        hand.land(1)
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        hand.clock.now += 0.2
        hand.sendHold(.began)
        hand.lift(0); hand.lift(1)
        hand.sendHold(.ended)
        #expect(hand.inputs.isEmpty)
    }

    /// Direct mode keeps its long press: it presses at once.
    @MainActor @Test func aDirectLongPressStillPressesAtOnce() {
        let hand = armed(false)
        #expect(hand.presses == [1])
    }
}

@Suite("Touch-drag indicator", .serialized)
struct TouchDragIndicatorTests {
    @MainActor private func session(trackpad: Bool) throws -> (SessionController, Hand, DesktopRenderer) {
        let controller = SessionController()
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        controller.attach(view)
        let renderer = try #require(controller.renderer)
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 200), CGPoint(x: 520, y: 200), CGPoint(x: 100, y: 100)], view: view)
        return (controller, hand, renderer)
    }

    /// A streaming session, whose controller admits the drag's press: its
    /// controller, a hand on its view whose input still reaches it, and its renderer.
    @MainActor private func live(trackpad: Bool,
                                 _ body: @MainActor (SessionController, Hand, DesktopRenderer) async throws -> Void) async throws {
        let rigs = SessionControlTests()
        try await rigs.withController(pinHost: "127.0.0.78") { rig in
            let renderer = try #require(rig.controller.renderer)
            let hand = rigs.controllerHand(rig, trackpad: trackpad)
            hand.fingers.points = [CGPoint(x: 300, y: 200), CGPoint(x: 520, y: 200), CGPoint(x: 100, y: 100)]
            try await body(rig.controller, hand, renderer)
        }
    }

    /// Armed, then dragging: the indicator shows from the moment the long
    /// press is recognized until the finger lifts.
    @MainActor @Test func anArmedLongPressShowsTheIndicatorThroughItsDrag() async throws {
        try await live(trackpad: true) { _, hand, renderer in
            hand.land(0)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            #expect(renderer.showsPressIndicator)
            hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
            hand.move(0, by: CGPoint(x: 4, y: 0))
            #expect(renderer.showsPressIndicator)
            hand.lift(0)
            hand.sendHold(.ended)
            hand.report(.ended)
            #expect(!renderer.showsPressIndicator)
        }
    }

    /// A Direct drag holds the button from its press: text selection, window
    /// moves and resizing show the same indicator until the release.
    @MainActor @Test func aDirectDragShowsTheIndicator() async throws {
        try await live(trackpad: false) { _, hand, renderer in
            hand.land(0)
            hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
            #expect(!renderer.showsPressIndicator)                                        // the press is still held back
            hand.clock.now += DesktopView.secondFingerWindow
            hand.move(0, by: CGPoint(x: 4, y: 0))
            #expect(renderer.showsPressIndicator)
            hand.move(0, by: CGPoint(x: 4, y: 0))
            hand.lift(0)
            hand.report(.ended)
            #expect(!renderer.showsPressIndicator)
        }
    }

    /// Unpressed pointer motion, a click, a scroll, a pinch and an ignored
    /// extra finger never show it.
    @MainActor @Test func ordinaryInputNeverShowsTheIndicator() throws {
        let (controller, hand, renderer) = try session(trackpad: true)
        defer { controller.stop() }
        var shown = false
        let watch = { shown = shown || renderer.showsPressIndicator }
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        for _ in 0..<4 { hand.move(0, by: CGPoint(x: 4, y: 0)); watch() }
        hand.land(1); hand.move(1, by: CGPoint(x: -6, y: 0)); watch()               // ignored extra finger
        hand.lift(0); hand.lift(1); hand.report(.ended); watch()
        let pair = Hand(trackpad: true, [CGPoint(x: 300, y: 200), CGPoint(x: 420, y: 200)], view: hand.view)
        pair.land(0); pair.land(1)
        pair.move([0, 1], by: CGPoint(x: 0, y: 10), pan: .began)
        for _ in 0..<4 { pair.move([0, 1], by: CGPoint(x: 0, y: 10)); watch() }
        pair.lift(0); pair.lift(1); pair.report(.ended); watch()
        let pinch = Hand(trackpad: true, [CGPoint(x: 300, y: 200), CGPoint(x: 520, y: 200)], view: hand.view)
        pinch.land(0); pinch.land(1); pinch.pinchDown()
        for step in 0..<5 { pinch.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: step == 0 ? .began : .changed); watch() }
        #expect(!pinch.zooms.isEmpty)
        #expect(!shown)
    }

    /// Every way the drag can end hides it at once.
    @MainActor @Test(arguments: ["pointer", "input", "stop"])
    func everyEndHidesTheIndicator(_ how: String) async throws {
        try await live(trackpad: true) { controller, hand, renderer in
            hand.land(0)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
            #expect(renderer.showsPressIndicator)
            switch how {
            case "pointer": hand.view.cancelPointer()
            case "input": hand.view.cancelInput()
            default: controller.stop()
            }
            #expect(!renderer.showsPressIndicator)
            hand.move(0, by: CGPoint(x: 4, y: 0))
            hand.sendHold(.changed)
            #expect(!renderer.showsPressIndicator)
            if how != "stop" { controller.stop() }
        }
    }
}

/// The barriers among `inputs` that end what the Mac holds, whether they also
/// release held keys or only the pointer.
private func endBarriers(_ inputs: [ViewInput]) -> Int {
    inputs.filter { switch $0 { case .release, .pointerRelease: true; default: false } }.count
}

/// A pointer-lock handover releases what the current contact sequence holds on
/// the Mac. Whatever it pressed, held back or armed is then revoked until every
/// finger lifts: the finger may still move the pointer, but it never acquires
/// the primary button again. A sequence that owned nothing keeps its later long
/// press, and the next sequence starts afresh.
@Suite("Pointer handover during a touch")
struct PointerHandoverTouchTests {
    @MainActor private func watched(trackpad: Bool) -> (Hand, () -> [Bool]) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 100, y: 100)])
        var states: [Bool] = []
        hand.view.onTouchDrag = { states.append($0) }
        return (hand, { states })
    }
    @MainActor private func clicks(_ hand: Hand) -> Int { hand.inputs.filter { if case .click = $0 { true } else { false } }.count }

    /// A Direct long press released by a handover is not pressed again when the
    /// same finger then starts to pan: it moves the pointer without the button.
    @MainActor @Test func aReleasedDirectLongPressNeverPressesAgain() {
        let (hand, states) = watched(trackpad: false)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        #expect(hand.presses == [1])
        hand.view.cancelPointer()
        let mark = hand.inputs.count
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        var expected: [CGPoint] = []
        for _ in 0..<2 {
            hand.move(0, by: CGPoint(x: 4, y: 0))
            expected.append(hand.fingers.points[0])
        }
        let lift = hand.inputs.count
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(hand.presses == [1])
        #expect(states() == [true, false])
        #expect(hand.since(mark).absolutes == expected)
        #expect(endBarriers(Array(hand.inputs.dropFirst(lift))) == 1)
    }

    /// A Direct drag whose press a handover released admits no long press that
    /// UIKit recognizes afterwards.
    @MainActor @Test func aReleasedDirectDragAdmitsNoLateLongPress() {
        let (hand, states) = watched(trackpad: false)
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        hand.move(0, by: CGPoint(x: 2, y: 0))
        #expect(hand.presses == [1])
        hand.view.cancelPointer()
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        hand.clock.now += 0.4
        hand.sendHold(.began)
        #expect(hand.presses == [1])
        #expect(states() == [true, false])
    }

    /// A Direct press still held back for a possible second finger is revoked
    /// by a handover: neither the pan nor a later long press sends it.
    @MainActor @Test func aRevokedHeldBackDirectPressIsNeverSent() {
        let (hand, states) = watched(trackpad: false)
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.view.cancelPointer()
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.move(0, by: CGPoint(x: 4, y: 0))
        let moved = hand.fingers.points[0]
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(hand.presses.isEmpty && states().isEmpty)
        #expect(hand.absolutes == [moved])
    }

    /// A Trackpad stroke that has committed its finger, with or without a
    /// handover, is never taken over by a long press UIKit recognizes late:
    /// nothing arms, presses or clicks, and the finger keeps moving the pointer.
    @MainActor @Test(arguments: [false, true])
    func aCommittedTrackpadStrokeNeverArms(_ handover: Bool) {
        let (hand, states) = watched(trackpad: true)
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        hand.move(0, by: CGPoint(x: 2, y: 0))
        if handover { hand.view.cancelPointer() }
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        hand.sendHold(.began)
        hand.move(0, by: CGPoint(x: 3, y: 0))
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(hand.presses.isEmpty && clicks(hand) == 0 && states().isEmpty)
        #expect(hand.relatives == [CGPoint(x: 2, y: 0), CGPoint(x: 3, y: 0)])
    }

    /// Without any handover: a Direct pan that began while a second finger
    /// could still land holds its press back, and a long press recognized on
    /// the same still finger adds no second press. The drag presses once,
    /// where it began.
    @MainActor @Test func aHeldBackDirectPressIsNotDoubledByALongPress() {
        let (hand, _) = watched(trackpad: false)
        hand.land(0)
        hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
        let origin = hand.fingers.points[0]
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.move(0, by: CGPoint(x: 4, y: 0))
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        let pressed = hand.inputs.compactMap { if case .button(let p, 1, _, _) = $0 { p } else { nil } }
        #expect(pressed == [origin])
        #expect(hand.presses == [1])
    }

    /// After a handover and a full lift, the next sequence long-presses as
    /// usual: Direct presses once; Trackpad arms and its drag presses once.
    @MainActor @Test(arguments: [false, true])
    func theNextSequenceLongPressesAsUsual(_ trackpad: Bool) {
        let (hand, _) = watched(trackpad: trackpad)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.view.cancelPointer()
        hand.lift(0)
        hand.sendHold(.ended)
        let mark = hand.inputs.count
        hand.land(2)
        #expect(hand.mayBegin(hand.view.longPressRecognizer))
        hand.clock.now += 0.4
        hand.sendHold(.began)
        if trackpad { hand.move(2, by: CGPoint(x: 12, y: 0), pan: .began) }
        #expect(hand.since(mark).presses == 1)
    }

    /// A handover over a resting finger that owns nothing keeps its later long
    /// press: Direct presses; Trackpad arms, then presses when the finger moves.
    @MainActor @Test(arguments: [false, true])
    func aHandoverOverARestingFingerKeepsItsLongPress(_ trackpad: Bool) {
        let (hand, states) = watched(trackpad: trackpad)
        hand.land(0)
        hand.clock.now += 0.2
        hand.view.cancelPointer()
        #expect(hand.mayBegin(hand.view.longPressRecognizer))
        hand.clock.now += 0.2
        hand.sendHold(.began)
        #expect(states() == [true])
        #expect(hand.presses == (trackpad ? [] : [1]))
        if trackpad {
            hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
            #expect(hand.presses == [1])
        }
    }

    /// A handover over an uncommitted Trackpad pointer leaves pair admission
    /// unchanged: a second finger within the window still makes a pair.
    @MainActor @Test func aHandoverKeepsPairAdmission() {
        let (hand, _) = watched(trackpad: true)
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.view.cancelPointer()
        hand.land(1)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        hand.move(1, by: CGPoint(x: -6, y: 0))
        #expect(hand.relatives.isEmpty && hand.presses.isEmpty)
    }

    /// Repeated handovers during and after a press each release the pointer
    /// once and press nothing.
    @MainActor @Test func repeatedHandoversReleaseOnceEachAndPressNothing() {
        let (hand, _) = watched(trackpad: false)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        let mark = hand.inputs.count
        for _ in 0..<3 { hand.view.cancelPointer() }
        hand.lift(0)
        hand.sendHold(.ended)
        for _ in 0..<2 { hand.view.cancelPointer() }
        let after = hand.since(mark).inputs
        #expect(after.count == 5)
        #expect(after.allSatisfy { if case .pointerRelease = $0 { true } else { false } })
        #expect(hand.presses == [1])
    }
}
