// Vicinia — direct two-finger gestures on the desktop: remote scroll or local
// pinch, finger transitions, and scroll inertia after a flick.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

/// Finger positions shared by one test's touches and sample recognizers.
@MainActor final class FingerSet {
    var points: [CGPoint]
    init(_ points: [CGPoint]) { self.points = points }
    var centroid: CGPoint {
        let n = CGFloat(points.count)
        return CGPoint(x: points.map(\.x).reduce(0, +) / n, y: points.map(\.y).reduce(0, +) / n)
    }
    func move(by d: CGPoint) { points = points.map { CGPoint(x: $0.x + d.x, y: $0.y + d.y) } }
}

/// A direct touch that reports the current position of one finger. Its type
/// can be changed to stand for another kind of touch, such as an Apple Pencil.
/// Its timestamp stays 0 (no usable timing) unless a test sets it. Its tap
/// count is UIKit's for a touch that repeats no earlier tap, unless a test sets it.
@MainActor final class FingerTouch: UITouch {
    private let fingers: FingerSet
    private let index: Int
    var touchPhase = UITouch.Phase.began
    var touchType = UITouch.TouchType.direct
    var touchTimestamp: TimeInterval = 0
    var touchTapCount = 1
    init(_ fingers: FingerSet, _ index: Int) { self.fingers = fingers; self.index = index; super.init() }
    override func location(in view: UIView?) -> CGPoint { fingers.points[min(index, fingers.points.count - 1)] }
    override var phase: UITouch.Phase { touchPhase }
    override var type: UITouch.TouchType { touchType }
    override var timestamp: TimeInterval { touchTimestamp }
    override var tapCount: Int { touchTapCount }
}

/// Feeds pan samples through the production target/action. Every finger still
/// down moves by the reported translation.
@MainActor final class FingerPanSample: UIPanGestureRecognizer {
    var fingers = FingerSet([])
    var sampleState: UIGestureRecognizer.State = .possible
    var delta = CGPoint.zero
    var touches = 0
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override var numberOfTouches: Int { touches }
    override func translation(in view: UIView?) -> CGPoint { delta }
    override func setTranslation(_ translation: CGPoint, in view: UIView?) { delta = translation }
    override func location(in view: UIView?) -> CGPoint { fingers.centroid }
    override func location(ofTouch index: Int, in view: UIView?) -> CGPoint { fingers.points[index] }
    func send(to view: DesktopView, _ state: UIGestureRecognizer.State, _ d: CGPoint = .zero, touches: Int? = nil,
              _ selector: String = "moved:") {
        fingers.move(by: d)
        self.touches = touches ?? fingers.points.count
        sampleState = state; delta = d
        _ = view.perform(NSSelectorFromString(selector), with: self)
    }
}

/// Feeds pinch samples through the production target/action. Like UIKit's,
/// the scale is the fingers' separation relative to the one at touch-down or
/// at the handler's last reset.
@MainActor final class FingerPinchSample: UIPinchGestureRecognizer {
    var fingers = FingerSet([])
    var sampleState: UIGestureRecognizer.State = .possible
    private var reference: CGFloat?
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override var numberOfTouches: Int { fingers.points.count }
    private var separation: CGFloat {
        guard fingers.points.count == 2 else { return 0 }
        return hypot(fingers.points[0].x - fingers.points[1].x, fingers.points[0].y - fingers.points[1].y)
    }
    override var scale: CGFloat {
        get { reference.map { separation / $0 } ?? 1 }
        set { if separation > 0, newValue > 0 { reference = separation / newValue } }
    }
    override func location(in view: UIView?) -> CGPoint { fingers.centroid }
    override func location(ofTouch index: Int, in view: UIView?) -> CGPoint { fingers.points[index] }
    func touchDown() { reference = separation }
    func send(to view: DesktopView, _ state: UIGestureRecognizer.State) {
        sampleState = state
        _ = view.perform(NSSelectorFromString("pinchChanged:"), with: self)
    }
}

/// What a view sends towards the Mac, as text, and the scroll displacements.
@MainActor final class InputRecord {
    private(set) var events: [String] = []
    private(set) var scrolls: [CGPoint] = []
    init(_ view: DesktopView) {
        view.onInput = { [weak self] event in
            guard let self else { return }
            switch event {
            case .wheel(let d, let phase, let continuous):
                events.append("wheel \(phase) \(d.x),\(d.y)\(continuous ? "" : " discrete")")
                if d != .zero { scrolls.append(d) }
            case .absolute(let p): events.append("absolute@\(p.x),\(p.y)")
            case .relative: events.append("relative")
            case .button(let p, let mask, _, _): events.append("button\(mask)@\(p.x),\(p.y)")
            case .click(_, let mask, _, _): events.append("click\(mask)")
            case .key: events.append("key")
            case .release: events.append("release")
            case .pointerRelease: events.append("pointerRelease")
            }
        }
    }
    var pointerOrButtons: [String] {
        events.filter { $0.hasPrefix("absolute") || $0 == "relative" || $0.hasPrefix("button") || $0.hasPrefix("click") }
    }
}

/// A finger touches down: the pan recognizer's delegate sees the new touch.
@MainActor @discardableResult
func land(_ view: DesktopView, _ fingers: FingerSet, _ index: Int) -> FingerTouch {
    let touch = FingerTouch(fingers, index)
    _ = (view as UIGestureRecognizerDelegate).gestureRecognizer?(view.panRecognizer, shouldReceive: touch)
    return touch
}

@Suite("Two-finger gestures")
struct TwoFingerGestureTests {
    @MainActor private func pair(trackpad: Bool = true) -> (DesktopView, InputRecord, FingerSet, FingerPanSample) {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.trackpad = trackpad
        let record = InputRecord(view)
        let fingers = FingerSet([CGPoint(x: 300, y: 200), CGPoint(x: 420, y: 200)])
        let pan = FingerPanSample(); pan.fingers = fingers
        return (view, record, fingers, pan)
    }

    /// Two fingers that drift slightly apart while they travel scroll the Mac
    /// once UIKit has recognized their pan: the pinch may no longer begin, so
    /// the local view never zooms.
    @MainActor @Test func incidentalSeparationDuringAPannedScrollNeverZooms() {
        let (view, record, fingers, pan) = pair()
        var zooms = 0
        view.onZoom = { _, _, _ in zooms += 1 }
        let pinch = FingerPinchSample(); pinch.fingers = fingers
        land(view, fingers, 0); land(view, fingers, 1); pinch.touchDown()
        for step in 0..<8 {
            fingers.points[1].x += 0.5
            pan.send(to: view, step == 0 ? .began : .changed, CGPoint(x: 0, y: 4))
        }
        #expect(!view.gestureRecognizerShouldBegin(view.pinchRecognizer))
        pinch.send(to: view, .began)
        pinch.send(to: view, .changed)
        #expect(zooms == 0)
        let scrolls = record.events.filter { $0.hasPrefix("wheel") }
        #expect(scrolls.first == "wheel began 0.0,4.0")
        #expect(scrolls.count == 7)                      // the began translation is recognition travel
        #expect(!record.events.contains("release") && !record.events.contains("pointerRelease")) // no local takeover barrier
    }

    /// In Direct mode a first finger that already travels when the second one
    /// lands presses nothing: the pair scrolls and the Mac sees no click.
    @MainActor @Test func secondFingerStartsAScrollWithoutAClick() {
        let (view, record, _, pan) = pair(trackpad: false)
        let fingers = FingerSet([CGPoint(x: 300, y: 300)])
        pan.fingers = fingers
        land(view, fingers, 0)
        pan.send(to: view, .began, CGPoint(x: 0, y: 12))
        pan.send(to: view, .changed, CGPoint(x: 0, y: 3))
        fingers.points.append(CGPoint(x: 420, y: 315))
        land(view, fingers, 1)
        for _ in 0..<4 { pan.send(to: view, .changed, CGPoint(x: 0, y: 6)) }
        pan.send(to: view, .ended, touches: 0)
        #expect(record.pointerOrButtons.isEmpty)
        #expect(record.events.contains { $0.hasPrefix("wheel began") })
    }

    /// A deliberate one-finger drag that ends quickly is still a press at its
    /// start, a move to its end and a release.
    @MainActor @Test func quickOneFingerDragStillPressesMovesAndReleases() {
        let (view, record, _, pan) = pair(trackpad: false)
        let fingers = FingerSet([CGPoint(x: 300, y: 300)])
        pan.fingers = fingers
        land(view, fingers, 0)
        pan.send(to: view, .began, CGPoint(x: 0, y: 12))
        pan.send(to: view, .changed, CGPoint(x: 5, y: 3))
        pan.send(to: view, .ended, touches: 0)
        #expect(record.events == ["button1@300.0,312.0", "absolute@305.0,315.0", "pointerRelease"])
    }

    /// When one finger of a scrolling pair lifts, the scroll ends once and the
    /// remaining finger neither moves the pointer nor starts another scroll.
    @MainActor @Test(arguments: [false, true])
    func liftingOneFingerEndsTheScrollWithoutPointerMotion(_ trackpad: Bool) {
        let (view, record, fingers, pan) = pair(trackpad: trackpad)
        land(view, fingers, 0)
        let second = land(view, fingers, 1)
        pan.send(to: view, .began, CGPoint(x: 0, y: 5))
        pan.send(to: view, .changed, CGPoint(x: 0, y: 10))
        pan.send(to: view, .changed, CGPoint(x: 0, y: 10))
        fingers.points.removeLast(); second.touchPhase = .ended
        pan.send(to: view, .changed, CGPoint(x: 0, y: 6))
        pan.send(to: view, .changed, CGPoint(x: 0, y: 6))
        pan.send(to: view, .ended, touches: 0)
        #expect(record.pointerOrButtons.isEmpty)
        #expect(record.events.filter { $0.hasPrefix("wheel began") }.count == 1)
        #expect(record.events.filter { $0.hasPrefix("wheel ended") }.count == 1)
    }

    /// With the view on screen, a flick keeps scrolling in its direction after
    /// the fingers lift, and nothing else reaches the Mac.
    @MainActor @Test func aFlickKeepsScrollingAfterTheFingersLift() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let view = DesktopView(frame: window.bounds)
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let record = InputRecord(view)
        let fingers = FingerSet([CGPoint(x: 300, y: 400), CGPoint(x: 420, y: 400)])
        let pan = FingerPanSample(); pan.fingers = fingers
        land(view, fingers, 0); land(view, fingers, 1)
        pan.send(to: view, .began, CGPoint(x: 0, y: -5))
        for _ in 0..<6 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            pan.send(to: view, .changed, CGPoint(x: 0, y: -15))
        }
        pan.send(to: view, .ended, touches: 0)
        let lifted = (events: record.events.count, scrolls: record.scrolls.count)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        let inertia = record.scrolls.dropFirst(lifted.scrolls)
        #expect(inertia.count >= 3)
        #expect(inertia.allSatisfy { $0.y < 0 && $0.x == 0 })
        #expect(record.events.dropFirst(lifted.events).allSatisfy { $0.hasPrefix("wheel") })
    }
}
