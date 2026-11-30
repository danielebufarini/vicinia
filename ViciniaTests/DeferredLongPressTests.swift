// Vicinia — a classified pinch zooms from its own two fingers, a Trackpad long
// press arms a drag without pressing until the finger moves, and the drag
// indicator follows every touch drag.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

/// Zoom steps as the view reports them: scale, focal point before, focal point after.
@MainActor private final class ZoomSteps {
    var steps: [(scale: CGFloat, from: CGPoint, to: CGPoint)] = []
    init(_ view: DesktopView) { view.onZoom = { [weak self] s, f, t in self?.steps.append((s, f, t)) } }
    var product: CGFloat { steps.map(\.scale).reduce(1, *) }
}

private func separation(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
private func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }

@Suite("Geometry zoom")
struct GeometryZoomTests {
    /// An asymmetric pinch reported by the pan alone zooms by the fingers' own
    /// separation since they landed: the pinch recognizer never has to begin.
    @MainActor @Test(arguments: [CGFloat(-4), CGFloat(4)])
    func aPairZoomsWithoutThePinchRecognizer(_ step: CGFloat) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.move(1, by: CGPoint(x: step, y: 0), pan: .began)
        for _ in 0..<8 { hand.move(1, by: CGPoint(x: step, y: 0)) }
        #expect(!zooms.steps.isEmpty)
        #expect(abs(zooms.product - separation(hand.fingers.points[0], hand.fingers.points[1]) / 220) < 1e-9)
        #expect(hand.wheels.isEmpty && hand.releases == 0 && hand.pointerReleases == 1)
    }

    /// Whichever recognizer reports first, and however often both report the
    /// same positions, each position of the fingers is applied exactly once.
    @MainActor @Test(arguments: [true, false])
    func eachPositionZoomsOnceWhicheverRecognizerReports(_ pinchFirst: Bool) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.pinchDown()
        var positions = 0
        for step in 0..<10 {
            hand.fingers.points[1].x -= 4
            let state: UIGestureRecognizer.State = step == 0 ? .began : .changed
            if pinchFirst { hand.sendPinch(state); hand.report(state); hand.sendPinch(.changed) }
            else { hand.report(state); hand.sendPinch(state); hand.report(.changed) }
            if !zooms.steps.isEmpty { positions += 1 }
        }
        #expect(zooms.steps.count == positions)
        #expect(abs(zooms.product - 180.0 / 220) < 1e-9)
    }

    /// The focal points chain without gaps: each step starts where the last
    /// ended, the first at the fingers' landing midpoint, and the last ends at
    /// their current midpoint.
    @MainActor @Test func theFocalPointFollowsTheFingers() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.move(1, by: CGPoint(x: -5, y: 2), pan: .began)
        for i in 0..<8 { hand.move(i % 2 == 0 ? [1] : [0, 1], by: CGPoint(x: -5, y: 3)) }
        #expect(zooms.steps.count > 2)
        #expect(zooms.steps.first?.from == CGPoint(x: 410, y: 300))
        for (previous, next) in zip(zooms.steps, zooms.steps.dropFirst()) { #expect(previous.to == next.from) }
        #expect(zooms.steps.last?.to == midpoint(hand.fingers.points[0], hand.fingers.points[1]))
    }

    /// An oblique approach and a slightly rolling anchor zoom too.
    @MainActor @Test(arguments: [(CGPoint(x: -3, y: 4), CGPoint.zero), (CGPoint(x: -4, y: 1), CGPoint(x: -1, y: 0))])
    func obliqueAndRollingPinchesZoom(_ mover: CGPoint, _ anchor: CGPoint) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        for step in 0..<10 {
            hand.fingers.points[0].x += anchor.x; hand.fingers.points[0].y += anchor.y
            hand.move(1, by: mover, pan: step == 0 ? .began : .changed)
        }
        #expect(!zooms.steps.isEmpty && hand.wheels.isEmpty)
        #expect(abs(zooms.product - separation(hand.fingers.points[0], hand.fingers.points[1]) / 220) < 1e-9)
    }

    /// Fingers almost on top of each other give no scale at all, never an
    /// infinite or undefined one.
    @MainActor @Test func coincidingFingersGiveNoScale() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 320, y: 300)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.move(1, by: CGPoint(x: -10, y: 0), pan: .began)
        hand.move(1, by: CGPoint(x: -9.6, y: 0))
        hand.move(1, by: CGPoint(x: 0.2, y: 0))
        hand.move(1, by: CGPoint(x: 5, y: 0))
        #expect(zooms.steps.allSatisfy { $0.scale.isFinite && $0.scale > 0 })
    }

    /// A third finger pauses the zoom; once it lifts, zooming resumes from
    /// where the pair then is, without a jump.
    @MainActor @Test func aThirdFingerPausesTheZoom() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 700, y: 560)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: .began)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0)) }
        let before = zooms.steps.count
        #expect(before > 0)
        hand.land(2)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0)) }
        #expect(zooms.steps.count == before)
        hand.lift(2)
        let paused = separation(hand.fingers.points[0], hand.fingers.points[1])
        hand.move(1, by: CGPoint(x: -6, y: 0))
        hand.move(1, by: CGPoint(x: -6, y: 0))
        #expect(abs(zooms.steps.dropFirst(before).map(\.scale).reduce(1, *)
                    - separation(hand.fingers.points[0], hand.fingers.points[1]) / paused) < 1e-9)
    }

    /// A lifted finger or an external cancellation ends the zoom for good.
    @MainActor @Test(arguments: [true, false])
    func theZoomEndsWithItsPair(_ cancelled: Bool) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        let zooms = ZoomSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: .began)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0)) }
        let count = zooms.steps.count
        if cancelled { hand.view.cancelInput() } else { hand.lift(1) }
        for _ in 0..<3 { hand.move(0, by: CGPoint(x: 6, y: 2), pinch: .changed) }
        #expect(zooms.steps.count == count)
    }
}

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
    /// with nothing sent, and the pair can zoom: the delayed asymmetric pinch.
    @MainActor @Test func aSecondFingerBeforeTheMovementMakesAPairWithoutAClick() {
        let hand = armed()
        let zooms = ZoomSteps(hand.view)
        hand.land(1)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        hand.move(1, by: CGPoint(x: -4, y: 0), pan: .began)
        for _ in 0..<6 { hand.move(1, by: CGPoint(x: -4, y: 0)) }
        hand.sendHold(.changed)
        hand.lift(0); hand.lift(1)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(!zooms.steps.isEmpty)
        #expect(hand.presses.isEmpty && clicks(hand) == 0 && hand.wheels.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)                      // the zoom's takeover barrier only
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

@Suite("Touch-drag indicator")
struct TouchDragIndicatorTests {
    @MainActor private func session(trackpad: Bool) throws -> (SessionController, Hand, DesktopRenderer) {
        let controller = SessionController()
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        controller.attach(view)
        let renderer = try #require(controller.renderer)
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 200), CGPoint(x: 520, y: 200), CGPoint(x: 100, y: 100)], view: view)
        return (controller, hand, renderer)
    }

    /// Armed, then dragging: the indicator shows from the moment the long
    /// press is recognized until the finger lifts.
    @MainActor @Test func anArmedLongPressShowsTheIndicatorThroughItsDrag() throws {
        let (controller, hand, renderer) = try session(trackpad: true)
        defer { controller.stop() }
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

    /// A Direct drag holds the button from its press: text selection, window
    /// moves and resizing show the same indicator until the release.
    @MainActor @Test func aDirectDragShowsTheIndicator() throws {
        let (controller, hand, renderer) = try session(trackpad: false)
        defer { controller.stop() }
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
        pinch.land(0); pinch.land(1)
        pinch.move(1, by: CGPoint(x: -6, y: 0), pan: .began)
        for _ in 0..<4 { pinch.move(1, by: CGPoint(x: -6, y: 0)); watch() }
        #expect(!shown)
    }

    /// Every way the drag can end hides it at once.
    @MainActor @Test(arguments: ["pointer", "input", "stop"])
    func everyEndHidesTheIndicator(_ how: String) throws {
        let (controller, hand, renderer) = try session(trackpad: true)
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
