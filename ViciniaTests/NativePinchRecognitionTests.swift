// Vicinia — UIKit's own recognition decides between a two-finger pinch and a
// two-finger pan; the view applies what UIKit recognized and protects only
// what a single finger has already committed.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

/// Zoom steps as the view reports them: scale, focal point before, focal point after.
@MainActor private final class FocalSteps {
    var steps: [(scale: CGFloat, from: CGPoint, to: CGPoint)] = []
    init(_ view: DesktopView) { view.onZoom = { [weak self] s, f, t in self?.steps.append((s, f, t)) } }
    var product: CGFloat { steps.map(\.scale).reduce(1, *) }
}

private func separation(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

/// A pinch sample over explicit positions, as UIKit reports a pinch whose
/// touches the view's own ledger may not have seen land.
@MainActor private func send(_ view: DesktopView, pinch sample: PinchReport, _ state: UIGestureRecognizer.State, _ points: [CGPoint]) {
    sample.points = points
    sample.sampleState = state
    _ = view.perform(NSSelectorFromString("pinchChanged:"), with: sample)
}

/// A pan sample over explicit positions and translation.
@MainActor private func send(_ view: DesktopView, pan sample: PanReport, _ state: UIGestureRecognizer.State, _ points: [CGPoint],
                             _ delta: CGPoint = .zero) {
    sample.points = points
    sample.sampleState = state
    sample.delta = delta
    _ = view.perform(NSSelectorFromString("moved:"), with: sample)
}

@MainActor private func clicks(_ hand: Hand) -> Int { hand.inputs.filter { if case .click = $0 { true } else { false } }.count }

@Suite("Native pinch recognition")
struct NativePinchRecognitionTests {
    // MARK: The recognizer graph (UIKit configuration, not touch recognition)

    /// The pan and the pinch race as in V1.1.1: whichever UIKit recognizes
    /// first owns the fingers, in every input mode.
    @MainActor @Test(arguments: [false, true])
    func thePanAndThePinchAreExclusive(_ localPan: Bool) {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.panEnabled = localPan
        #expect(!view.gestureRecognizer(view.panRecognizer, shouldRecognizeSimultaneouslyWith: view.pinchRecognizer))
        #expect(!view.gestureRecognizer(view.pinchRecognizer, shouldRecognizeSimultaneouslyWith: view.panRecognizer))
    }

    /// A recognized long press does not keep UIKit from recognizing a pinch
    /// afterwards, so a second finger can still pinch over an armed long press.
    /// The long press and the pan still follow the same finger; local pan
    /// keeps its own graph.
    @MainActor @Test func aPinchMayStillBeginOverARecognizedLongPress() {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        #expect(view.gestureRecognizer(view.longPressRecognizer, shouldRecognizeSimultaneouslyWith: view.pinchRecognizer))
        #expect(view.gestureRecognizer(view.pinchRecognizer, shouldRecognizeSimultaneouslyWith: view.longPressRecognizer))
        #expect(view.gestureRecognizer(view.panRecognizer, shouldRecognizeSimultaneouslyWith: view.longPressRecognizer))
        view.panEnabled = true
        #expect(!view.gestureRecognizer(view.longPressRecognizer, shouldRecognizeSimultaneouslyWith: view.pinchRecognizer))
        #expect(view.gestureRecognizer(view.panRecognizer, shouldRecognizeSimultaneouslyWith: view.longPressRecognizer))
    }

    // MARK: Admission and output (production callbacks with sample recognizers)

    /// The view's ledger saw only the first finger land. A pinch UIKit
    /// recognizes is still admitted and zooms by its own scale, from the
    /// sample after recognition; nothing but the takeover barrier reaches the Mac.
    @MainActor @Test(arguments: [true, false])
    func aPinchWhoseSecondLandingTheViewNeverSawStillZooms(_ trackpad: Bool) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300)])
        hand.land(0)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        let sample = PinchReport()
        let a = CGPoint(x: 300, y: 300)
        var b = CGPoint(x: 520, y: 300)
        sample.points = [a, b]; sample.touchDown()
        b.x += 6
        send(hand.view, pinch: sample, .began, [a, b])
        let recognized = separation(a, b)
        for _ in 0..<4 { b.x += 6; send(hand.view, pinch: sample, .changed, [a, b]) }
        #expect(hand.zooms.count == 4)
        #expect(abs(hand.zooms.reduce(1, *) - separation(a, b) / recognized) < 1e-9)
        #expect(hand.presses.isEmpty && hand.wheels.isEmpty && hand.relatives.isEmpty && hand.absolutes.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
    }

    /// The pan reports two fingers whose second landing the ledger never saw,
    /// and they spread as they travel. UIKit chose the pan, so the pair is a
    /// scroll: there is no zoom state that only a pinch could feed.
    @MainActor @Test func aPairOnlyThePanReportedScrollsAndNeverWaitsForAZoom() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.land(0)
        let sample = PanReport()
        var points = [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)]
        send(hand.view, pan: sample, .began, points)
        for _ in 0..<5 {
            points[1].x += 12
            send(hand.view, pan: sample, .changed, points, CGPoint(x: 6, y: 0))
        }
        #expect(hand.zooms.isEmpty)
        #expect(hand.wheels.first.map { $0.0 == CGPoint(x: 6, y: 0) && $0.1 == .began } == true)
        #expect(hand.wheels.count == 5)
        #expect(hand.presses.isEmpty && hand.relatives.isEmpty && hand.releases == 0 && hand.pointerReleases == 0)
    }

    /// A pinch UIKit recognizes before the pan keeps the pair even though the
    /// fingers also travel together: the native first-recognizer-wins rule.
    /// The Mac sees only the takeover barrier, never a scroll or a press.
    @MainActor @Test(arguments: [true, false])
    func aPinchUIKitRecognizesFirstZoomsEvenWhileTheFingersTravel(_ trackpad: Bool) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        for step in 0..<6 {
            hand.fingers.points[0].y += 6
            hand.fingers.points[1].x += 1; hand.fingers.points[1].y += 6
            hand.sendPinch(step == 0 ? .began : .changed)
        }
        #expect(!hand.zooms.isEmpty)
        #expect(hand.wheels.isEmpty && hand.presses.isEmpty && hand.relatives.isEmpty && hand.absolutes.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
    }

    /// A pair UIKit recognized as a pan scrolls; a pinch can no longer take it
    /// over, however far the fingers then spread.
    @MainActor @Test func aPairUIKitPansFirstScrollsAndAPinchCannotTakeItOver() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        hand.land(0); hand.land(1)
        hand.move([0, 1], by: CGPoint(x: 0, y: 10), pan: .began)
        for _ in 0..<3 { hand.move([0, 1], by: CGPoint(x: 0, y: 10)) }
        #expect(hand.wheels.count == 3)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        for step in 0..<4 { hand.move(1, by: CGPoint(x: 12, y: 0), pan: nil, pinch: step == 0 ? .began : .changed) }
        #expect(hand.zooms.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == 0 && hand.presses.isEmpty)
    }

    /// The delayed pinch over an armed Trackpad long press, asymmetric or
    /// symmetric: the second finger cancels the armed press locally, UIKit's
    /// pinch zooms, and the Mac sees no press, click or scroll.
    @MainActor @Test(arguments: [false, true])
    func aDelayedPinchOverAnArmedLongPressZoomsWithoutAClick(_ symmetric: Bool) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        #expect(hand.inputs.isEmpty)
        hand.land(1)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        for step in 0..<6 {
            hand.fingers.points[1].x += 5
            if symmetric { hand.fingers.points[0].x -= 5 }
            hand.sendPinch(step == 0 ? .began : .changed)
        }
        hand.sendHold(.changed)
        hand.lift(0); hand.lift(1)
        hand.sendPinch(.ended)
        hand.sendHold(.ended)
        #expect(!hand.zooms.isEmpty)
        #expect(hand.presses.isEmpty && clicks(hand) == 0 && hand.wheels.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
    }

    /// Pinch after pinch, in and out: every one zooms, each with one takeover
    /// barrier and nothing else.
    @MainActor @Test(arguments: [true, false])
    func consecutivePinchesEachZoom(_ trackpad: Bool) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        for round in 0..<4 {
            let before = hand.zooms.count
            hand.land(0); hand.land(1)
            #expect(hand.mayBegin(hand.view.pinchRecognizer))
            hand.pinchDown()
            let step = CGFloat(round % 2 == 0 ? -6 : 6)
            for i in 0..<4 { hand.move(1, by: CGPoint(x: step, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
            hand.lift(0); hand.lift(1)
            hand.sendPinch(.ended)
            #expect(hand.zooms.count == before + 3)
        }
        #expect(hand.presses.isEmpty && hand.wheels.isEmpty && clicks(hand) == 0)
        #expect(hand.releases == 0 && hand.pointerReleases == 4)
    }

    /// After a two-finger scroll, with or without the momentum of a flick, the
    /// next pair pinches at once. Its fingers stop the momentum first; nothing
    /// else of the pinch reaches the Mac.
    @MainActor @Test(arguments: [true, false])
    func aPinchAfterAScrollZooms(_ flick: Bool) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 400), CGPoint(x: 420, y: 400)])
        hand.land(0); hand.land(1)
        hand.move([0, 1], by: CGPoint(x: 0, y: -5), pan: .began)
        for _ in 0..<6 { hand.move([0, 1], by: CGPoint(x: 0, y: -15)) }
        if !flick { hand.clock.now += 0.2 }                                           // fingers held still, then lifted
        hand.lift(0); hand.lift(1)
        hand.report(.ended)
        hand.clock.now += 0.016
        hand.view.advanceMomentum()
        let coasting = hand.wheels.contains { $0.1 == .momentum }
        #expect(coasting == flick)
        let mark = hand.inputs.count
        hand.land(0); hand.land(1)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        for i in 0..<4 { hand.move(1, by: CGPoint(x: 8, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        let pinch = hand.since(mark)
        #expect(!hand.zooms.isEmpty)
        #expect(pinch.wheels == (flick ? 1 : 0))                                     // the momentum's own end only
        #expect(pinch.presses == 0 && pinch.releases == 0 && pinch.pointerReleases == 1)
    }

    /// An external cancellation, or UIKit cancelling the pinch, ends the zoom
    /// for the rest of the sequence. After every finger lifts, the next pair
    /// pinches afresh.
    @MainActor @Test(arguments: ["input", "recognizer"])
    func aCancelledZoomStaysOverAndTheNextSequencePinchesAfresh(_ how: String) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        for i in 0..<4 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        let zooms = hand.zooms.count
        #expect(zooms == 3)
        if how == "input" { hand.view.cancelInput() } else { hand.sendPinch(.cancelled) }
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: how == "input" ? .changed : nil) }
        #expect(hand.zooms.count == zooms)
        hand.lift(0); hand.lift(1)
        if how == "input" { hand.sendPinch(.ended) }
        hand.land(0); hand.land(1)
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        for i in 0..<4 { hand.move(1, by: CGPoint(x: 6, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        #expect(hand.zooms.count == zooms + 3)
        #expect(hand.presses.isEmpty && hand.wheels.isEmpty)
    }

    /// The focal points chain without gaps: each step starts where the last
    /// ended, the first where UIKit recognized the pinch, and the last ends at
    /// the fingers' current centroid.
    @MainActor @Test func theFocalPointFollowsThePinch() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        let zooms = FocalSteps(hand.view)
        hand.land(0); hand.land(1)
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -5, y: 2), pan: nil, pinch: .began)
        let recognized = centroid(hand.fingers.points)
        for i in 0..<8 { hand.move(i % 2 == 0 ? [1] : [0, 1], by: CGPoint(x: -5, y: 3), pan: nil, pinch: .changed) }
        #expect(zooms.steps.count == 8)
        #expect(zooms.steps.first?.from == recognized)
        for (previous, next) in zip(zooms.steps, zooms.steps.dropFirst()) { #expect(previous.to == next.from) }
        #expect(zooms.steps.last?.to == centroid(hand.fingers.points))
    }

    /// The scale UIKit reports when it recognizes the pinch is the travel it
    /// needed to recognize it, as in V1.1.1: it is dropped, and each later
    /// change zooms by the pinch's own scale since the previous one.
    @MainActor @Test func theScaleAtRecognitionIsDropped() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -4, y: 0), pan: nil, pinch: .began)
        let recognized = separation(hand.fingers.points[0], hand.fingers.points[1])
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -4, y: 0), pan: nil, pinch: .changed) }
        #expect(hand.zooms.count == 3)
        #expect(abs(hand.zooms.reduce(1, *) - separation(hand.fingers.points[0], hand.fingers.points[1]) / recognized) < 1e-9)
    }

    /// A third finger pauses the zoom. Once it lifts, the first sample of the
    /// pair alone only restarts the step, and zooming resumes from there
    /// without a jump.
    @MainActor @Test func aThirdFingerPausesThePinchAndItResumesWithoutAJump() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 700, y: 560)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        for i in 0..<4 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        let before = hand.zooms.count
        #expect(before == 3)
        hand.land(2)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .changed) }
        #expect(hand.zooms.count == before)
        hand.lift(2)
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .changed)
        #expect(hand.zooms.count == before)
        let resumed = separation(hand.fingers.points[0], hand.fingers.points[1])
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .changed)
        #expect(hand.zooms.count == before + 1)
        #expect(abs(hand.zooms[before] - separation(hand.fingers.points[0], hand.fingers.points[1]) / resumed) < 1e-9)
    }

    /// One of the pair's own fingers lifting while a third stays ends the zoom
    /// for the rest of the sequence, even though two fingers are still down.
    @MainActor @Test func anOriginalFingerLiftingWhileAThirdStaysEndsTheZoom() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 700, y: 560)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        for i in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        let zooms = hand.zooms.count
        #expect(zooms == 2)
        hand.land(2)
        hand.lift(0)
        for _ in 0..<3 { hand.move([1, 2], by: CGPoint(x: -6, y: 4), pan: nil, pinch: .changed) }
        #expect(hand.zooms.count == zooms)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
    }

    // MARK: A pinch that follows only two of the fingers down

    /// UIKit's pinch may keep following the pair alone while a third finger is
    /// down. The view's own count of the fingers still pauses the zoom; once the
    /// third lifts, the first sample only restarts the step, and zooming resumes
    /// from there without a jump.
    @MainActor @Test func aThirdFingerThePinchDoesNotFollowStillPausesTheZoom() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 700, y: 560)])
        func pairOnly() { send(hand.view, pinch: hand.pinch, .changed, [hand.fingers.points[0], hand.fingers.points[1]]) }
        hand.land(0); hand.land(1)
        hand.pinchDown()
        for i in 0..<4 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        let before = hand.zooms.count
        #expect(before == 3)
        hand.land(2)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil); pairOnly() }
        #expect(hand.zooms.count == before)
        hand.lift(2)
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil); pairOnly()
        #expect(hand.zooms.count == before)
        let resumed = separation(hand.fingers.points[0], hand.fingers.points[1])
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil); pairOnly()
        #expect(hand.zooms.count == before + 1)
        #expect(abs(hand.zooms[before] - separation(hand.fingers.points[0], hand.fingers.points[1]) / resumed) < 1e-9)
        #expect(hand.wheels.isEmpty && hand.presses.isEmpty && hand.relatives.isEmpty && hand.absolutes.isEmpty)
    }

    /// A finger already resting when UIKit's pinch begins on two others pauses
    /// the zoom from the start. Once it lifts, the pair zooms from where it then
    /// is, without a jump.
    @MainActor @Test func aContactAlreadyRestingWhenThePinchBeginsPausesItUntilItLifts() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 700, y: 560)])
        func pairOnly(_ state: UIGestureRecognizer.State) {
            send(hand.view, pinch: hand.pinch, state, [hand.fingers.points[0], hand.fingers.points[1]])
        }
        hand.land(0); hand.land(1); hand.land(2)
        hand.pinch.points = [hand.fingers.points[0], hand.fingers.points[1]]
        hand.pinch.touchDown()
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        for i in 0..<4 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil); pairOnly(i == 0 ? .began : .changed) }
        #expect(hand.zooms.isEmpty)
        hand.lift(2)
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil); pairOnly(.changed)
        #expect(hand.zooms.isEmpty)
        let resumed = separation(hand.fingers.points[0], hand.fingers.points[1])
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil); pairOnly(.changed)
        #expect(hand.zooms.count == 1)
        #expect(abs((hand.zooms.first ?? 0) - separation(hand.fingers.points[0], hand.fingers.points[1]) / resumed) < 1e-9)
        #expect(hand.wheels.isEmpty && hand.presses.isEmpty && hand.relatives.isEmpty && hand.absolutes.isEmpty)
    }

    /// One of the pair's own fingers lifting ends the zoom for the rest of the
    /// sequence, even when UIKit's pinch then follows the remaining original
    /// finger and the third one.
    @MainActor @Test func anOriginalFingerLiftingEndsTheZoomEvenWhenThePinchFollowsTheThird() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 700, y: 560)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        for i in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: i == 0 ? .began : .changed) }
        let zooms = hand.zooms.count
        #expect(zooms == 2)
        hand.land(2)
        hand.lift(0)
        for _ in 0..<3 {
            hand.move([1, 2], by: CGPoint(x: -6, y: 4), pan: nil)
            send(hand.view, pinch: hand.pinch, .changed, [hand.fingers.points[1], hand.fingers.points[2]])
        }
        #expect(hand.zooms.count == zooms)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
    }

    /// UIKit's pinch reporting fewer than two touches never zooms, whether it
    /// begins that way or drops to one later, even while the view's own count
    /// still has both fingers of the pair down. The zoom is over for the rest of
    /// the sequence, so the pair reported again later does not zoom either.
    @MainActor @Test(arguments: [true, false])
    func aPinchReportingFewerThanTwoTouchesNeverZoomsWhileBothFingersAreDown(_ atBegin: Bool) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        func report(_ state: UIGestureRecognizer.State, _ fingers: [Int]) {
            hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil)
            send(hand.view, pinch: hand.pinch, state, fingers.map { hand.fingers.points[$0] })
        }
        hand.land(0); hand.land(1)
        hand.pinchDown()
        if atBegin {
            report(.began, [0])
        } else {
            report(.began, [0, 1]); report(.changed, [0, 1])
            #expect(hand.zooms.count == 1)
        }
        let zooms = hand.zooms.count
        for _ in 0..<3 { report(.changed, [0]) }
        #expect(hand.zooms.count == zooms)
        for _ in 0..<3 { report(.changed, [0, 1]) }
        #expect(hand.zooms.count == zooms)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        #expect(hand.wheels.isEmpty && hand.presses.isEmpty && hand.relatives.isEmpty && hand.absolutes.isEmpty)
    }

    /// Through the session controller, a recognized pinch changes the local
    /// viewport's zoom by the pinch's scale and keeps the remote point under
    /// the moving centroid; no incoming video is needed for it.
    @MainActor @Test func aRecognizedPinchZoomsTheViewportAboutItsCentroid() throws {
        let controller = SessionController()
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        controller.attach(view)
        defer { controller.stop() }
        let renderer = try #require(controller.renderer)
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 1600, canvasHeight: 800,
                                  pictureWidth: 1600, pictureHeight: 200, cropTop: 0, visibleHeight: 200)
        renderer.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 1, layout: layout,
                                        stripes: [nil, nil, nil, nil], changedStripes: [], newestSubmitNanos: 0)
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 800, height: 400)
        let wired = view.onZoom
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 200), CGPoint(x: 400, y: 200)], view: view)
        view.onZoom = wired
        hand.land(0); hand.land(1)
        hand.pinchDown()
        let start = centroid(hand.fingers.points)
        let remote = try #require(renderer.viewportTransform?.desktopPoint(fromView: start))
        hand.sendPinch(.began)
        for _ in 0..<5 { hand.move(1, by: CGPoint(x: 20, y: 0), pan: nil, pinch: .changed) }
        let after = try #require(renderer.viewportTransform)
        #expect(abs(renderer.zoom - 2) < 1e-9)                                     // 200 / 100 points apart
        let end = centroid(hand.fingers.points)
        #expect(abs(after.viewPoint(fromDesktop: remote).x - end.x) < 1e-6)
        #expect(abs(after.viewPoint(fromDesktop: remote).y - end.y) < 1e-6)
    }
}
