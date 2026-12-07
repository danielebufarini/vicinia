// Vicinia — the long-press drag indicator: shown exactly while a long press
// holds the remote button, drawn under the cursor hotspot at a constant size.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

@MainActor private final class TapReport: UITapGestureRecognizer {
    override var state: UIGestureRecognizer.State {
        get { .ended }
        set {}
    }
    override func location(in view: UIView?) -> CGPoint { CGPoint(x: 200, y: 200) }
}

@Suite("Long-press drag indicator")
struct LongPressIndicatorTests {
    @MainActor private func watched(trackpad: Bool, _ points: [CGPoint] = [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300), CGPoint(x: 100, y: 100)],
                                    view: DesktopView? = nil) -> (Hand, () -> [Bool]) {
        let hand = view.map { Hand(trackpad: trackpad, points, view: $0) } ?? Hand(trackpad: trackpad, points)
        var states: [Bool] = []
        hand.view.onTouchDrag = { states.append($0) }
        return (hand, { states })
    }

    /// The indicator appears when the long press is recognized (in Trackpad
    /// mode before anything is pressed), stays through the drag, and goes when
    /// the finger lifts.
    @MainActor @Test(arguments: [true, false])
    func aRecognizedLongPressShowsTheIndicatorUntilItEnds(_ trackpad: Bool) {
        let (hand, states) = watched(trackpad: trackpad)
        hand.land(0)
        hand.clock.now += 0.2
        #expect(states().isEmpty)                                                     // still pending
        hand.clock.now += 0.2
        hand.sendHold(.began)
        #expect(states() == [true] && hand.presses == (trackpad ? [] : [1]))
        hand.move(0, by: CGPoint(x: 8, y: 0), pan: .began)
        #expect(hand.presses == [1])
        for _ in 0..<5 { hand.move(0, by: CGPoint(x: 6, y: 2)) }
        hand.sendHold(.changed)
        #expect(states() == [true])
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(states() == [true, false] && hand.releases == 0 && hand.pointerReleases == 1)
    }

    /// Clicks, scrolling, pinching and momentum never show it, nor does
    /// unpressed Trackpad pointer motion. A Direct one-finger drag holds the
    /// button, so it shows it from its press to its release.
    @MainActor @Test(arguments: [true, false])
    func ordinaryInputNeverShowsTheIndicator(_ trackpad: Bool) {
        let (hand, states) = watched(trackpad: trackpad)
        hand.land(0)
        hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        for _ in 0..<5 { hand.move(0, by: CGPoint(x: 4, y: 0)) }
        hand.lift(0); hand.report(.ended)
        #expect(states() == (trackpad ? [] : [true, false]))
        let drag = states()
        _ = hand.view.perform(NSSelectorFromString("tapped:"), with: TapReport())
        hand.land(1); hand.land(2)
        hand.move([1, 2], by: CGPoint(x: 0, y: -15), pan: .began)
        for _ in 0..<6 { hand.move([1, 2], by: CGPoint(x: 0, y: -15)) }
        hand.lift(1); hand.lift(2); hand.report(.ended)                               // a flick: momentum follows
        for _ in 0..<5 { hand.clock.now += 0.016; hand.view.advanceMomentum() }
        #expect(hand.inputs.contains { if case .wheel(_, .momentum, _) = $0 { true } else { false } })
        let pinch = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 300), CGPoint(x: 520, y: 300)], view: hand.view)
        pinch.land(0); pinch.land(1); pinch.pinchDown()
        for step in 0..<6 { pinch.move(1, by: CGPoint(x: -6, y: 0), pan: nil, pinch: step == 0 ? .began : .changed) }
        #expect(!pinch.zooms.isEmpty)
        #expect(states() == drag)
    }

    /// Every cancellation of the drag hides it at once, and nothing that
    /// arrives afterwards shows it again.
    @MainActor @Test(arguments: ["input", "pointer", "mode", "local pan"])
    func cancellationHidesTheIndicator(_ how: String) {
        let (hand, states) = watched(trackpad: true)
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        switch how {
        case "input": hand.view.cancelInput()
        case "pointer": hand.view.cancelPointer()
        case "mode": hand.view.trackpad = false
        default: hand.view.panEnabled = true
        }
        #expect(states() == [true, false])
        hand.sendHold(.changed)
        hand.lift(0)
        hand.sendHold(.ended)
        #expect(states() == [true, false])
        #expect(hand.presses.isEmpty && !hand.inputs.contains { if case .click = $0 { true } else { false } })
    }

    /// A long press that UIKit still delivers after the sequence became a pair
    /// or was cancelled neither presses nor shows the indicator.
    @MainActor @Test(arguments: [true, false])
    func aLateLongPressShowsNothing(_ afterCancellation: Bool) {
        let (hand, states) = watched(trackpad: false)
        hand.land(0)
        if afterCancellation { hand.view.cancelInput() } else { hand.land(1) }
        hand.clock.now += 0.4
        hand.sendHold(.began)
        #expect(states().isEmpty && hand.presses.isEmpty)
    }

    /// The session's renderer draws the indicator only during the drag, and
    /// closing the session clears it.
    /// The session streams, so its controller admits the drag.
    @MainActor @Test func theRendererFollowsTheDragAndTheSession() async throws {
        let rigs = SessionControlTests()
        try await rigs.withController(pinHost: "127.0.0.79") { rig in
            let controller = rig.controller
            let renderer = try #require(controller.renderer)
            let hand = rigs.controllerHand(rig, trackpad: true)
            hand.fingers.points = [CGPoint(x: 300, y: 300), CGPoint(x: 400, y: 200)]
            hand.land(0)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            #expect(renderer.showsPressIndicator)
            hand.lift(0)
            hand.sendHold(.ended)
            #expect(!renderer.showsPressIndicator)
            hand.land(1)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            #expect(renderer.showsPressIndicator)
            controller.stop()
            #expect(!renderer.showsPressIndicator)
        }
    }

    /// The indicator is centred on the cursor hotspot wherever local zoom and
    /// pan put it, and keeps its size in view points.
    @MainActor @Test(arguments: [1.0, 2.0])
    func theIndicatorKeepsItsSizeAndFollowsTheCursor(_ displayScale: CGFloat) throws {
        let controller = SessionController()
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        controller.attach(view)
        defer { controller.stop() }
        let renderer = try #require(controller.renderer)
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 1600, canvasHeight: 800,
                                  pictureWidth: 1600, pictureHeight: 200, cropTop: 0, visibleHeight: 200)
        renderer.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 1, layout: layout,
                                        stripes: [nil, nil, nil, nil], changedStripes: [], newestSubmitNanos: 0)
        renderer.displayScale = displayScale
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 800 * displayScale, height: 400 * displayScale)
        let cursor = CGPoint(x: 512, y: 300)
        let side = DesktopRenderer.pressIndicatorDiameter * displayScale
        for (zoom, pan) in [(1.0, CGPoint.zero), (2.5, CGPoint(x: 40, y: -30))] as [(CGFloat, CGPoint)] {
            renderer.fit()
            renderer.changeZoom(by: zoom)
            renderer.changePan(by: pan)
            let transform = try #require(renderer.viewportTransform)
            let rect = renderer.pressIndicatorRect(cursorAt: cursor, in: transform)
            let hotspot = transform.viewPoint(fromDesktop: cursor)
            #expect(abs(rect.width - side) < 1e-9 && abs(rect.height - side) < 1e-9)
            #expect(abs(rect.midX - hotspot.x * displayScale) < 1e-9 && abs(rect.midY - hotspot.y * displayScale) < 1e-9)
        }
    }

    /// The texture keeps the approved soft white fill and adds a thin white
    /// contour inside a thin dark one at the rim; outside the disc it is clear.
    @MainActor @Test func theIndicatorHasAThinDarkAndWhiteRim() {
        let side = DesktopRenderer.pressTextureSide
        let texels = DesktopRenderer.pressIndicatorTexels()
        #expect(texels.count == side * side * 4)
        func texel(atRadius r: Double) -> (grey: UInt8, alpha: UInt8) {
            let x = min(side - 1, Int(((r + 1) / 2 * Double(side)).rounded(.down))), y = side / 2
            let i = (y * side + x) * 4
            return (texels[i], texels[i + 3])
        }
        let line = 2 / Double(DesktopRenderer.pressIndicatorDiameter)
        let centre = texel(atRadius: 0.0)
        #expect(centre.grey == 255 && abs(Int(centre.alpha) - Int((0.45 * 255).rounded())) <= 1)
        let white = texel(atRadius: 1 - 1.5 * line), dark = texel(atRadius: 1 - 0.5 * line)
        #expect(white.grey >= 240 && white.alpha >= 200)
        #expect(dark.grey <= 100 && dark.alpha >= 100 && dark.alpha <= 140)
        #expect(texels[3] == 0)                                                         // a corner, outside the disc
    }
}
