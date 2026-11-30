// Vicinia — who owns the direct touches: an established pointer keeps its
// finger, a pair forms only from an uncommitted sequence, asymmetric pinches
// zoom, and every sequence ends cleanly whatever the callback order.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

/// A pan sample that reports what UIKit would for the live fingers: their
/// count, centroid and the centroid's displacement.
@MainActor final class PanReport: UIPanGestureRecognizer {
    var sampleState: UIGestureRecognizer.State = .possible
    var delta = CGPoint.zero
    var points: [CGPoint] = []
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override var numberOfTouches: Int { points.count }
    override func translation(in view: UIView?) -> CGPoint { delta }
    override func setTranslation(_ translation: CGPoint, in view: UIView?) { delta = translation }
    override func location(in view: UIView?) -> CGPoint { centroid(points) }
    override func location(ofTouch index: Int, in view: UIView?) -> CGPoint { points[index] }
}

/// A pinch sample over the live fingers: its scale is the first two fingers'
/// separation relative to the one at touch-down or at the handler's last reset.
@MainActor final class PinchReport: UIPinchGestureRecognizer {
    var sampleState: UIGestureRecognizer.State = .possible
    var points: [CGPoint] = []
    private var reference: CGFloat?
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override var numberOfTouches: Int { points.count }
    private var separation: CGFloat { points.count >= 2 ? hypot(points[0].x - points[1].x, points[0].y - points[1].y) : 0 }
    override var scale: CGFloat {
        get { points.count >= 2 ? reference.map { separation / $0 } ?? 1 : 1 }
        set { if separation > 0, newValue > 0 { reference = separation / newValue } }
    }
    override func location(in view: UIView?) -> CGPoint { centroid(points) }
    override func location(ofTouch index: Int, in view: UIView?) -> CGPoint { points[index] }
    func touchDown() { reference = separation }
}

@MainActor final class LongPressReport: UILongPressGestureRecognizer {
    var sampleState: UIGestureRecognizer.State = .possible
    var point = CGPoint.zero
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override func location(in view: UIView?) -> CGPoint { point }
}

func centroid(_ points: [CGPoint]) -> CGPoint {
    guard !points.isEmpty else { return .zero }
    let n = CGFloat(points.count)
    return CGPoint(x: points.map(\.x).reduce(0, +) / n, y: points.map(\.y).reduce(0, +) / n)
}

/// One view, its fingers and the recognizer samples, on a controlled clock.
@MainActor final class Hand {
    let view: DesktopView
    let fingers: FingerSet
    let pan = PanReport()
    let pinch = PinchReport()
    let hold = LongPressReport()
    let clock = TestUptime()
    private(set) var touches: [Int: FingerTouch] = [:]
    var inputs: [ViewInput] = []
    var zooms: [CGFloat] = []

    init(trackpad: Bool, _ points: [CGPoint], view: DesktopView = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))) {
        self.view = view
        view.trackpad = trackpad
        fingers = FingerSet(points)
        let clock = clock
        view.uptime = { clock.now }
        view.onInput = { [weak self] in self?.inputs.append($0) }
        view.onZoom = { [weak self] scale, _, _ in self?.zooms.append(scale) }
    }

    /// Finger `i` lands; the delegate sees it as UIKit's recognizers would.
    @discardableResult func land(_ i: Int) -> FingerTouch {
        let touch = FingerTouch(fingers, i)
        for g in [view.panRecognizer, view.pinchRecognizer, view.longPressRecognizer] as [UIGestureRecognizer] {
            _ = (view as UIGestureRecognizerDelegate).gestureRecognizer?(g, shouldReceive: touch)
        }
        touches[i] = touch
        return touch
    }
    func lift(_ i: Int) { touches[i]?.touchPhase = .ended }
    var livePoints: [CGPoint] { touches.keys.sorted().filter { touches[$0]?.touchPhase != .ended }.map { fingers.points[$0] } }

    /// Fingers move; the pan and the pinch report as UIKit does.
    func move(_ moving: [Int], by d: CGPoint, pan state: UIGestureRecognizer.State? = .changed,
              pinch pinchState: UIGestureRecognizer.State? = nil) {
        clock.now += 0.016
        if reported == nil { reported = centroid(livePoints) }
        for i in moving { fingers.points[i].x += d.x; fingers.points[i].y += d.y }
        if let state { report(state) }
        if let pinchState { sendPinch(pinchState) }
    }
    func move(_ i: Int, by d: CGPoint, pan state: UIGestureRecognizer.State? = .changed,
              pinch pinchState: UIGestureRecognizer.State? = nil) {
        move([i], by: d, pan: state, pinch: pinchState)
    }
    /// The translation is the centroid's displacement since the last report,
    /// including its jump when a finger lands or lifts.
    private var reported: CGPoint?
    func report(_ state: UIGestureRecognizer.State) {
        let after = centroid(livePoints)
        pan.points = state == .ended ? [] : livePoints
        pan.sampleState = state
        pan.delta = reported.map { CGPoint(x: after.x - $0.x, y: after.y - $0.y) } ?? .zero
        reported = state == .ended ? nil : after
        _ = view.perform(NSSelectorFromString("moved:"), with: pan)
    }
    func pinchDown() { pinch.points = livePoints; pinch.touchDown() }
    func sendPinch(_ state: UIGestureRecognizer.State) {
        pinch.points = livePoints
        pinch.sampleState = state
        _ = view.perform(NSSelectorFromString("pinchChanged:"), with: pinch)
    }
    func sendHold(_ state: UIGestureRecognizer.State) {
        hold.point = fingers.points[0]
        hold.sampleState = state
        _ = view.perform(NSSelectorFromString("held:"), with: hold)
    }
    func mayBegin(_ g: UIGestureRecognizer) -> Bool { view.gestureRecognizerShouldBegin(g) }

    var relatives: [CGPoint] { inputs.compactMap { if case .relative(let d) = $0 { d } else { nil } } }
    var absolutes: [CGPoint] { inputs.compactMap { if case .absolute(let p) = $0 { p } else { nil } } }
    var presses: [UInt8] { inputs.compactMap { if case .button(_, let mask, _, _) = $0 { mask } else { nil } } }
    var releases: Int { inputs.filter { if case .release = $0 { true } else { false } }.count }
    var pointerReleases: Int { inputs.filter { if case .pointerRelease = $0 { true } else { false } }.count }
    var wheels: [(CGPoint, ScrollPhase)] { inputs.compactMap { if case .wheel(let d, let p, _) = $0 { (d, p) } else { nil } } }
    func since(_ mark: Int) -> Hand.Slice { Slice(inputs: Array(inputs.dropFirst(mark))) }
    struct Slice {
        let inputs: [ViewInput]
        var relatives: [CGPoint] { inputs.compactMap { if case .relative(let d) = $0 { d } else { nil } } }
        var absolutes: [CGPoint] { inputs.compactMap { if case .absolute(let p) = $0 { p } else { nil } } }
        var presses: Int { inputs.filter { if case .button = $0 { true } else { false } }.count }
        var releases: Int { inputs.filter { if case .release = $0 { true } else { false } }.count }
        var pointerReleases: Int { inputs.filter { if case .pointerRelease = $0 { true } else { false } }.count }
        var wheels: Int { inputs.filter { if case .wheel = $0 { true } else { false } }.count }
    }
}

@Suite("Pointer ownership")
struct PointerOwnershipTests {
    /// Seconds into a Trackpad stroke a still contact appears, in line with the
    /// motion or across it. The pointer keeps following its own finger, by its
    /// own displacement, while the contact stays and after it lifts.
    @MainActor @Test(arguments: [CGPoint(x: 700, y: 300), CGPoint(x: 300, y: 520)])
    func aLateContactNeverTakesOverAnEstablishedTrackpadPointer(_ contact: CGPoint) {
        let hand = Hand(trackpad: true, [CGPoint(x: 200, y: 300), contact])
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        for _ in 0..<180 { hand.move(0, by: CGPoint(x: 1, y: 0)) }                    // about three seconds
        let mark = hand.inputs.count
        hand.land(1)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        hand.move(0, by: CGPoint(x: 3, y: 0), pinch: .began)
        for _ in 0..<6 { hand.move(0, by: CGPoint(x: 3, y: 0), pinch: .changed) }
        hand.lift(1)
        hand.move(0, by: CGPoint(x: 3, y: 0), pinch: .ended)
        let during = hand.since(mark)
        hand.lift(0)
        hand.report(.ended)
        #expect(hand.zooms.isEmpty)
        #expect(during.relatives == Array(repeating: CGPoint(x: 3, y: 0), count: 8))
        #expect(during.wheels == 0 && during.presses == 0 && during.releases == 0 && during.pointerReleases == 0)
        #expect(hand.since(mark).releases == 0 && hand.since(mark).pointerReleases == 1) // only the stroke's own end
    }

    /// The same in Direct mode: a drag that has pressed keeps its button and
    /// follows its own finger exactly, never the centroid.
    @MainActor @Test func aLateContactNeverTakesOverAnEstablishedDirectDrag() {
        let hand = Hand(trackpad: false, [CGPoint(x: 200, y: 300), CGPoint(x: 600, y: 300)])
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        hand.move(0, by: CGPoint(x: 2, y: 0))
        #expect(hand.presses == [1])
        for _ in 0..<60 { hand.move(0, by: CGPoint(x: 1, y: 0)) }
        let mark = hand.inputs.count
        hand.land(1)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        var expected: [CGPoint] = []
        for step in 0..<6 {
            hand.move(0, by: CGPoint(x: 3, y: 0), pinch: step == 0 ? .began : .changed)
            expected.append(hand.fingers.points[0])
        }
        hand.lift(1)
        hand.move(0, by: CGPoint(x: 3, y: 0))
        expected.append(hand.fingers.points[0])
        let during = hand.since(mark)
        #expect(hand.zooms.isEmpty)
        #expect(during.absolutes == expected)
        #expect(during.wheels == 0 && during.presses == 0 && during.releases == 0 && during.pointerReleases == 0)
        hand.lift(0)
        hand.report(.ended)
        #expect(hand.since(mark).releases == 0 && hand.since(mark).pointerReleases == 1)
    }

    /// When the pointer's finger lifts first, its interaction ends with one
    /// release; the finger left behind never becomes the pointer, and a new
    /// sequence after every finger lifted works at once.
    @MainActor @Test(arguments: [true, false])
    func thePointerFingerLiftingFirstEndsTheSequenceSafely(_ trackpad: Bool) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 200, y: 300), CGPoint(x: 600, y: 300), CGPoint(x: 100, y: 100)])
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        for _ in 0..<10 { hand.move(0, by: CGPoint(x: 2, y: 0)) }
        hand.land(1)
        let mark = hand.inputs.count
        hand.lift(0)
        hand.move(1, by: CGPoint(x: 5, y: 5))
        hand.move(1, by: CGPoint(x: 5, y: 5))
        let after = hand.since(mark)
        #expect(after.releases == 0 && after.pointerReleases == 1)
        #expect(after.relatives.isEmpty && after.absolutes.isEmpty && after.presses == 0 && after.wheels == 0)
        hand.lift(1)
        hand.report(.ended)
        #expect(hand.since(mark).releases == 0 && hand.since(mark).pointerReleases == 1)
        hand.land(2)
        hand.move(2, by: CGPoint(x: 0, y: 12), pan: .began)
        hand.move(2, by: CGPoint(x: 4, y: 0))
        let fresh = hand.since(mark)
        #expect(trackpad ? fresh.relatives == [CGPoint(x: 4, y: 0)] : fresh.absolutes.isEmpty)   // Direct still waits for its press
    }
}

@Suite("Finger transitions")
struct FingerTransitionTests {
    /// A second finger landing within the window after a first that already
    /// moves the Trackpad pointer still makes a pair, which scrolls.
    @MainActor @Test func anEarlySecondFingerStillMakesAPairInTrackpadMode() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        hand.land(0)
        hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
        hand.clock.now += 0.02
        hand.land(1)
        for _ in 0..<4 { hand.move([0, 1], by: CGPoint(x: 0, y: 6)) }
        #expect(hand.zooms.isEmpty)
        #expect(hand.wheels.first?.1 == .began)
    }

    /// A finger resting for a second has committed nothing: a second finger
    /// makes it the anchor of a pinch, and the long press may no longer begin.
    @MainActor @Test func aRestingFingerIsTheAnchorOfALaterPinch() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0)
        hand.clock.now += 1
        hand.land(1)
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        for step in 0..<6 { hand.move(1, by: CGPoint(x: -4, y: 0), pinch: step == 0 ? .began : .changed) }
        #expect(!hand.zooms.isEmpty)
        #expect(hand.presses.isEmpty && hand.wheels.isEmpty)
    }

    /// A long press that has pressed owns the sequence: a second finger is
    /// ignored (no release, no pinch, no scroll) and the drag follows the
    /// first finger until it lifts and releases once.
    @MainActor @Test(arguments: [true, false])
    func aCommittedLongPressDragKeepsItsFinger(_ trackpad: Bool) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        // A Trackpad long press presses once its finger starts to drag.
        if trackpad { hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began) }
        #expect(hand.presses == [1])
        let second = hand.land(1)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        #expect((hand.view as UIGestureRecognizerDelegate).gestureRecognizer?(hand.view.longPressRecognizer, shouldReceive: second) == false)
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: .began, pinch: .began)
        for _ in 0..<5 { hand.move(1, by: CGPoint(x: -6, y: 0), pinch: .changed) }
        let mark = hand.inputs.count
        hand.move(0, by: CGPoint(x: 5, y: 0))
        let drag = hand.since(mark)
        if trackpad { #expect(drag.relatives == [CGPoint(x: 5, y: 0)]) } else { #expect(drag.absolutes == [hand.fingers.points[0]]) }
        #expect(hand.zooms.isEmpty && hand.wheels.isEmpty && hand.releases == 0 && hand.pointerReleases == 0)
        hand.lift(0)
        hand.sendHold(.ended)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
        hand.lift(1)
        hand.report(.ended)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
    }

    /// After one finger of a scrolling pair lifts, the sequence stays spent: a
    /// finger landing again cannot start a pinch, a scroll or the pointer.
    @MainActor @Test func aSpentPairNeverComesBack() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300), CGPoint(x: 600, y: 320)])
        hand.land(0); hand.land(1)
        hand.move([0, 1], by: CGPoint(x: 0, y: 10), pan: .began)
        hand.move([0, 1], by: CGPoint(x: 0, y: 10))
        hand.lift(1)
        hand.move(0, by: CGPoint(x: 0, y: 4))
        let mark = hand.inputs.count
        hand.land(2)
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        hand.move(2, by: CGPoint(x: 6, y: 0), pinch: .began)
        for _ in 0..<4 { hand.move(2, by: CGPoint(x: 6, y: 0), pinch: .changed) }
        #expect(hand.zooms.isEmpty)
        #expect(hand.since(mark).inputs.isEmpty)
    }

    /// A third finger does not join the pair: the pair is classified by its own
    /// two fingers, its output pauses while the third is down and resumes
    /// without a jump when it lifts.
    @MainActor @Test func aThirdFingerNeitherClassifiesNorJumps() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300), CGPoint(x: 700, y: 560)])
        hand.land(0); hand.land(1); hand.land(2)
        hand.move([0, 1], by: CGPoint(x: 0, y: 6), pan: .began)
        for _ in 0..<3 { hand.move([0, 1], by: CGPoint(x: 0, y: 6)) }
        #expect(hand.wheels.isEmpty)
        hand.lift(2)
        hand.move([0, 1], by: CGPoint(x: 0, y: 6))
        hand.move([0, 1], by: CGPoint(x: 0, y: 6))
        #expect(hand.zooms.isEmpty)
        #expect(hand.wheels.first.map { $0.0 == CGPoint(x: 0, y: 6) && $0.1 == .began } == true)
    }
}

@Suite("Asymmetric pinch")
struct AsymmetricPinchTests {
    /// Fingers start `s0` apart along x; the second moves `d` at `angle` degrees
    /// from the line between them, the first by `share` of that along `anchor` degrees.
    private func decide(s0: CGFloat = 120, angle: Double, d: CGFloat, share: CGFloat = 0, anchor: Double = 0) -> TwoFingerArbiter.Decision? {
        let a0 = CGPoint(x: 0, y: 0), b0 = CGPoint(x: s0, y: 0)
        let b1 = CGPoint(x: b0.x + d * cos(angle * .pi / 180), y: d * sin(angle * .pi / 180))
        let a1 = CGPoint(x: share * d * cos(anchor * .pi / 180), y: share * d * sin(anchor * .pi / 180))
        return TwoFingerArbiter(a0, b0).decide(a1, b1)
    }

    @Test func aStillFingerAndAMovingOneArePinches() {
        #expect(decide(angle: 0, d: 10) == .zoom)                          // outwards
        #expect(decide(angle: 180, d: 10) == .zoom)                        // inwards
        #expect(decide(angle: 65, d: 20) == .zoom)                         // oblique, outwards
        #expect(decide(s0: 60, angle: 125, d: 16.5) == .zoom)              // oblique, inwards, close fingers
    }

    @Test func aSlightlyMovingAnchorIsStillAPinch() {
        #expect(decide(angle: 35, d: 14, share: 0.25, anchor: 35) == .zoom)      // rolls along with the other
        #expect(decide(angle: 0, d: 12, share: 0.25) == .zoom)
        #expect(decide(angle: 180, d: 12, share: 0.3, anchor: 0) == .zoom)       // closes towards the other
    }

    @Test func fingersTravellingTogetherScroll() {
        #expect(decide(angle: 0, d: 12, share: 0.4) == .scroll)                  // one lags behind
        #expect(decide(angle: 90, d: 12, share: 0.9, anchor: 90) == .scroll)
        #expect(decide(angle: 45, d: 12, share: 1, anchor: 45) == .scroll)
    }

    /// One finger circling a still one changes neither the separation nor
    /// moves both fingers: nothing is decided yet.
    @Test func oneFingerCirclingAStillOneIsUndecided() {
        #expect(decide(angle: 90, d: 20) == nil)
    }

    /// Whichever recognizer reports first, an asymmetric pinch zooms, the Mac
    /// sees one takeover release and no scroll.
    @MainActor @Test(arguments: [true, false])
    func anAsymmetricPinchZoomsWithOneRelease(_ pinchFirst: Bool) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0)
        hand.clock.now += 0.2
        hand.land(1)
        hand.pinchDown()
        for step in 0..<10 {
            let early: UIGestureRecognizer.State? = step == 0 ? .began : .changed
            let late: UIGestureRecognizer.State? = step < 3 ? nil : step == 3 ? .began : .changed
            hand.move(1, by: CGPoint(x: -4, y: 0), pan: pinchFirst ? late : early, pinch: pinchFirst ? early : late)
        }
        #expect(!hand.zooms.isEmpty)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
        #expect(hand.wheels.isEmpty)
    }

    /// The movement gathered while the pair was still undecided, from where the
    /// fingers landed, is applied in full once it is classified.
    @MainActor @Test func movementGatheredWhileUndecidedIsApplied() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0); hand.land(1)                                                    // separation 220
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -2, y: 0), pan: nil, pinch: .began)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -2, y: 0), pan: nil, pinch: .changed) }
        #expect(hand.zooms.count == 1 && abs(hand.zooms[0] - 212.0 / 220) < 1e-9)
        hand.move(1, by: CGPoint(x: -2, y: 0), pan: nil, pinch: .changed)
        #expect(abs(hand.zooms.reduce(1, *) - 210.0 / 220) < 1e-9)
    }

    /// A zoom needs both of the pair's fingers: once one lifts, the pinch's
    /// samples from the finger left behind change nothing.
    @MainActor @Test func aZoomNeedsBothFingers() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .began)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .changed) }
        let zooms = hand.zooms.count
        #expect(zooms > 0)
        hand.lift(1)
        for _ in 0..<3 { hand.move(0, by: CGPoint(x: 9, y: 4), pan: nil, pinch: .changed) }
        #expect(hand.zooms.count == zooms)
    }
}

@Suite("Gesture lifecycle")
struct GestureLifecycleTests {
    @MainActor private func zoomingPair(trackpad: Bool = true) -> Hand {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 100, y: 100)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: .began, pinch: .began)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pinch: .changed) }
        #expect(!hand.zooms.isEmpty)
        return hand
    }
    /// A new finger is a pointer right away: the sequence before it is over.
    @MainActor private func expectFreshPointer(_ hand: Hand) {
        let mark = hand.inputs.count
        hand.land(2)
        hand.move(2, by: CGPoint(x: 0, y: 12), pan: .began)
        hand.move(2, by: CGPoint(x: 4, y: 0))
        #expect(hand.since(mark).relatives == [CGPoint(x: 4, y: 0)])
    }

    @MainActor @Test func thePanEndingBeforeThePinchEndsTheSequence() {
        let hand = zoomingPair()
        hand.lift(0); hand.lift(1)
        hand.report(.ended)
        let zooms = hand.zooms.count
        hand.sendPinch(.changed)
        #expect(hand.zooms.count == zooms)
        hand.sendPinch(.ended)
        expectFreshPointer(hand)
    }

    @MainActor @Test func thePinchEndingBeforeThePanEndsTheSequence() {
        let hand = zoomingPair()
        hand.sendPinch(.cancelled)
        let mark = hand.inputs.count
        hand.move([0, 1], by: CGPoint(x: 0, y: 12))
        #expect(hand.since(mark).inputs.isEmpty)
        hand.lift(0); hand.lift(1)
        hand.report(.ended)
        expectFreshPointer(hand)
    }

    @MainActor @Test func aPinchOnlySequenceEndsWithThePinch() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 100, y: 100)])
        hand.land(0); hand.land(1)
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .began)
        for _ in 0..<3 { hand.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: .changed) }
        hand.lift(0); hand.lift(1)
        hand.sendPinch(.ended)
        expectFreshPointer(hand)
    }

    /// A pan that UIKit cancels while fingers stay down ends its scroll as
    /// cancelled; nothing in that sequence acts again until the fingers lift.
    @MainActor @Test func aCancelledPanLeavesTheSequenceSpent() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300), CGPoint(x: 100, y: 100)])
        hand.land(0); hand.land(1)
        hand.move([0, 1], by: CGPoint(x: 0, y: 10), pan: .began)
        hand.move([0, 1], by: CGPoint(x: 0, y: 10))
        hand.report(.cancelled)
        #expect(hand.wheels.last?.1 == .cancelled)
        let mark = hand.inputs.count
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: 20, y: 0), pan: nil, pinch: .began)
        hand.move(1, by: CGPoint(x: 20, y: 0), pan: nil, pinch: .changed)
        #expect(hand.zooms.isEmpty && hand.since(mark).inputs.isEmpty)
        hand.lift(0); hand.lift(1)
        expectFreshPointer(hand)
    }

    /// External cancellation (focus loss, input revocation) ends the sequence:
    /// late pinch, pan and long-press callbacks act on nothing, and neither
    /// may begin; the next sequence starts afresh.
    @MainActor @Test func externalCancellationEndsTheSequence() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 100, y: 100)])
        hand.land(0); hand.land(1)
        hand.view.cancelInput()
        let mark = hand.inputs.count
        #expect(!hand.mayBegin(hand.view.pinchRecognizer))
        #expect(!hand.mayBegin(hand.view.longPressRecognizer))
        hand.pinchDown()
        hand.move(1, by: CGPoint(x: -6, y: 0), pan: .began, pinch: .began)
        for _ in 0..<4 { hand.move(1, by: CGPoint(x: -6, y: 0), pinch: .changed) }
        hand.move([0, 1], by: CGPoint(x: 0, y: 12))
        hand.sendHold(.began)
        #expect(hand.zooms.isEmpty && hand.since(mark).inputs.isEmpty)
        hand.lift(0); hand.lift(1)
        hand.report(.ended)
        expectFreshPointer(hand)
    }

    /// A mode change during a stroke ends it: the finger no longer drives input.
    @MainActor @Test func aModeChangeEndsTheStroke() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        hand.move(0, by: CGPoint(x: 3, y: 0))
        hand.view.trackpad = false
        let mark = hand.inputs.count
        for _ in 0..<3 { hand.move(0, by: CGPoint(x: 3, y: 0)) }
        hand.lift(0)
        hand.report(.ended)
        #expect(hand.since(mark).inputs.isEmpty)
    }

    /// Local pan keeps UIKit's own pinch and long-press admission.
    @MainActor @Test func localPanAdmitsThePinchAsBefore() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.view.panEnabled = true
        #expect(hand.mayBegin(hand.view.pinchRecognizer))
    }
}

/// The physical keyboard and the touches have independent lifecycles. The end
/// of a stroke, a drag, a long-press drag, a local zoom or a Pencil contact
/// releases only what the touch held on the Mac (its button, its scroll). Keys
/// held on the keyboard stay down until their own key-up.
@Suite("Held keys across touch gestures")
struct HeldKeysAcrossTouchesTests {
    @MainActor private func keys(_ inputs: [ViewInput]) -> [String] {
        inputs.compactMap { if case .key(let k, let down) = $0 { "\(k)\(down ? "↓" : "↑")" } else { nil } }
    }
    /// One Trackpad stroke: lands, begins, passes the second-finger window and moves.
    @MainActor private func stroke(_ hand: Hand) {
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        for _ in 0..<3 { hand.move(0, by: CGPoint(x: 4, y: 0)) }
        hand.lift(0)
        hand.report(.ended)
    }

    @MainActor @Test func aTrackpadStrokeKeepsShiftHeld() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
        stroke(hand)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
        #expect(hand.inputs.last.map { if case .pointerRelease = $0 { true } else { false } } == true)
        #expect(keys(hand.inputs) == ["65505↓"])
        hand.view.keyUp(.keyboardLeftShift)
        #expect(keys(hand.inputs) == ["65505↓", "65505↑"])
    }

    @MainActor @Test func aDirectDragKeepsShiftHeld() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        hand.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
        stroke(hand)
        #expect(hand.presses == [1])
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
        #expect(keys(hand.inputs) == ["65505↓"])
        hand.view.keyUp(.keyboardLeftShift)
        #expect(keys(hand.inputs) == ["65505↓", "65505↑"])
    }

    /// Both input modes, whichever of the long press and the pan reports the lift first.
    @MainActor @Test(arguments: [false, true], [false, true])
    func aLongPressDragKeepsOptionHeld(_ trackpad: Bool, _ holdEndsFirst: Bool) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300)])
        hand.view.keyDown(.keyboardLeftAlt, symbol: 0xffe9)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.move(0, by: CGPoint(x: 4, y: 0))
        hand.sendHold(.changed)
        hand.lift(0)
        if holdEndsFirst { hand.sendHold(.ended); hand.report(.ended) } else { hand.report(.ended); hand.sendHold(.ended) }
        #expect(hand.presses == [1])
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
        #expect(keys(hand.inputs) == ["65513↓"])
        hand.view.keyUp(.keyboardLeftAlt)
        #expect(keys(hand.inputs) == ["65513↓", "65513↑"])
    }

    /// Strokes and clicks alternate while Shift stays down: every click is
    /// delivered, and Shift goes down and up exactly once.
    @MainActor @Test func shiftStaysHeldAcrossStrokesAndClicks() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
        for _ in 0..<3 {
            stroke(hand)
            hand.land(0)
            TapSample().send(to: hand.view, "tapped:")
            hand.lift(0)
        }
        #expect(hand.inputs.filter { if case .click = $0 { true } else { false } }.count == 3)
        #expect(hand.releases == 0 && hand.pointerReleases == 3)
        #expect(keys(hand.inputs) == ["65505↓"])
        hand.view.keyUp(.keyboardLeftShift)
        #expect(keys(hand.inputs) == ["65505↓", "65505↑"])
    }

    @MainActor @Test func anOrdinaryHeldKeyStaysDownAcrossAStroke() {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300)])
        hand.view.keyDown(.keyboardA, symbol: 0x61)
        stroke(hand)
        #expect(hand.releases == 0 && hand.pointerReleases == 1)
        #expect(keys(hand.inputs) == ["97↓"])
        hand.view.keyUp(.keyboardA)
        #expect(keys(hand.inputs) == ["97↓", "97↑"])
    }

    /// A pair classified as a local zoom, and a pinch in local-pan mode, take
    /// the fingers from the Mac but leave the held keys down.
    @MainActor @Test(arguments: ["zoom", "local pan"])
    func aLocalZoomKeepsCommandHeld(_ how: String) {
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)])
        if how == "local pan" { hand.view.panEnabled = true }
        let mark = hand.inputs.count
        hand.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
        hand.land(0)
        hand.land(1)
        if how == "zoom" {
            hand.move(1, by: CGPoint(x: -4, y: 0), pan: .began)
            for _ in 0..<8 { hand.move(1, by: CGPoint(x: -4, y: 0)) }
        } else {
            hand.pinchDown()
            hand.move(1, by: CGPoint(x: -4, y: 0), pan: nil, pinch: .began)
            hand.move(1, by: CGPoint(x: -4, y: 0), pan: nil, pinch: .changed)
        }
        #expect(!hand.zooms.isEmpty)
        #expect(hand.since(mark).releases == 0 && hand.since(mark).pointerReleases == 1)
        #expect(keys(hand.inputs) == ["65515↓"])
        hand.view.keyUp(.keyboardLeftGUI)
        #expect(keys(hand.inputs) == ["65515↓", "65515↑"])
    }

    /// An Apple Pencil contact presses and releases the primary button only.
    @MainActor @Test func aPencilLiftKeepsShiftHeld() {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        var inputs: [ViewInput] = []
        view.onInput = { inputs.append($0) }
        view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
        let pencil = FingerTouch(FingerSet([CGPoint(x: 200, y: 150)]), 0)
        pencil.touchType = .pencil
        view.touchesBegan([pencil], with: nil)
        pencil.touchPhase = .ended
        view.touchesEnded([pencil], with: nil)
        let kinds = inputs.map { input -> String in
            switch input {
            case .key(let k, let down): "\(k)\(down ? "↓" : "↑")"
            case .absolute: "absolute"
            case .button(_, let mask, _, _): "button\(mask)"
            case .release: "release"
            case .pointerRelease: "pointerRelease"
            default: "other"
            }
        }
        #expect(kinds == ["65505↓", "absolute", "button1", "absolute", "pointerRelease"])
        view.keyUp(.keyboardLeftShift)
        #expect(keys(inputs) == ["65505↓", "65505↑"])
    }

    /// A pointer handover during a Direct long-press drag, then the lift: both
    /// release only the pointer.
    @MainActor @Test func aHandoverDuringADragKeepsShiftHeld() {
        let hand = Hand(trackpad: false, [CGPoint(x: 300, y: 300)])
        hand.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.view.cancelPointer()
        for _ in 0..<2 { hand.move(0, by: CGPoint(x: 4, y: 0)) }
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(hand.releases == 0 && hand.pointerReleases == 2)
        #expect(keys(hand.inputs) == ["65505↓"])
        hand.view.keyUp(.keyboardLeftShift)
        #expect(keys(hand.inputs) == ["65505↓", "65505↑"])
    }
}
