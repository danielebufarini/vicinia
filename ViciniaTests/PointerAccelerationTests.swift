// Vicinia — the speed-dependent gain of touch Trackpad strokes: exact motion
// for slow, precise movement, a smooth and bounded increase for quick
// strokes, and unchanged Direct input, timing fallbacks and stroke ends.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

private typealias Gain = PointerAcceleration

@Suite("Pointer gain")
struct PointerGainTests {
    /// Unity up to the precision speed, the ceiling from the full speed on, and
    /// unity for anything that is not a usable speed; bounded in between.
    @Test func unityFloorCeilingAndUnusableSpeeds() {
        for speed in [0, Gain.unitySpeed / 2, Gain.unitySpeed] { #expect(Gain.gain(forSpeed: speed) == 1) }
        for speed in [Gain.fullSpeed, 2 * Gain.fullSpeed, 1e9] { #expect(Gain.gain(forSpeed: speed) == Gain.maximumGain) }
        for speed: CGFloat in [-1, -Gain.fullSpeed, .nan, .infinity, -.infinity] { #expect(Gain.gain(forSpeed: speed) == 1) }
        let bounded = (0...Int(6 * Gain.fullSpeed)).allSatisfy { step in
            let gain = Gain.gain(forSpeed: CGFloat(step) / 2)
            return gain >= 1 && gain <= Gain.maximumGain
        }
        #expect(bounded)
    }

    /// Never decreasing and without a jump: between speeds 1 pt/s apart the
    /// gain changes by no more than the ramp's steepest slope, and it meets
    /// both ends of the ramp continuously.
    @Test func continuousAndNeverDecreasing() {
        let steepest = 1.5 * (Gain.maximumGain - 1) / (Gain.fullSpeed - Gain.unitySpeed)
        var previous = Gain.gain(forSpeed: 0)
        var smooth = true
        for speed in 1...Int(2 * Gain.fullSpeed) {
            let gain = Gain.gain(forSpeed: CGFloat(speed))
            smooth = smooth && gain >= previous && gain - previous <= steepest + 1e-12
            previous = gain
        }
        #expect(smooth)
        #expect(abs(Gain.gain(forSpeed: Gain.unitySpeed + 1e-6) - 1) < 1e-9)
        #expect(abs(Gain.gain(forSpeed: Gain.fullSpeed - 1e-6) - Gain.maximumGain) < 1e-9)
    }

    /// Over the same interval a longer finger displacement always moves the
    /// pointer farther: the transfer strictly increases with the finger's travel.
    @Test func moreFingerTravelAlwaysMovesThePointerFarther() {
        var previous: CGFloat = 0
        var increasing = true
        for tenth in 1...400 {
            let moved = Gain.scaled(CGPoint(x: CGFloat(tenth) / 10, y: 0), over: 1.0 / 120).x
            increasing = increasing && moved > previous
            previous = moved
        }
        #expect(increasing)
    }

    /// Without a positive, finite interval the displacement is left as it is.
    @Test func noUsableIntervalLeavesTheDisplacementUnchanged() {
        let delta = CGPoint(x: 20, y: -7)
        for interval: TimeInterval in [0, -1.0 / 120, .nan, .infinity] { #expect(Gain.scaled(delta, over: interval) == delta) }
        #expect(Gain.scaled(.zero, over: 1.0 / 120) == .zero)
    }
}

/// Touch Trackpad strokes through the view, with the pointer finger's samples
/// timed as UIKit times them.
@Suite("Accelerated Trackpad strokes")
struct AcceleratedTrackpadStrokeTests {
    private let frame: TimeInterval = 1.0 / 120

    /// A hand whose first finger has landed, timed by the hand's clock.
    @MainActor private func timed(trackpad: Bool = true) -> (Hand, FingerTouch) {
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 400, y: 300)])
        let finger = hand.land(0)
        finger.touchTimestamp = hand.clock.now
        return (hand, finger)
    }
    /// The pointer finger moves by `delta` over `interval` seconds and the pan reports it.
    @MainActor private func sample(_ hand: Hand, _ finger: FingerTouch, _ delta: CGPoint, over interval: TimeInterval,
                                   _ state: UIGestureRecognizer.State = .changed) {
        hand.clock.now += interval
        finger.touchTimestamp = hand.clock.now
        hand.fingers.points[0].x += delta.x
        hand.fingers.points[0].y += delta.y
        hand.report(state)
    }
    /// UIKit recognizes the pan after some travel, which is never sent.
    @MainActor private func began(_ hand: Hand, _ finger: FingerTouch) {
        sample(hand, finger, CGPoint(x: 12, y: 0), over: 0.05, .began)
    }
    private func times(_ delta: CGPoint, _ gain: CGFloat) -> CGPoint { CGPoint(x: delta.x * gain, y: delta.y * gain) }

    /// Slow, precise movement keeps the exact finger-to-pointer mapping.
    @MainActor @Test func slowMovementKeepsTheExactMotion() {
        let (hand, finger) = timed()
        began(hand, finger)
        let steps = [CGPoint(x: 0.5, y: 0), CGPoint(x: 0.25, y: -0.5), CGPoint(x: -1, y: 0.5)]
        for delta in steps { sample(hand, finger, delta, over: frame) }
        #expect(hand.relatives == steps)
    }

    /// A quick stroke moves the pointer `maximumGain` times as far as the finger.
    @MainActor @Test func aQuickStrokeIsScaledToTheCeiling() {
        let (hand, finger) = timed()
        began(hand, finger)
        for _ in 0..<3 { sample(hand, finger, CGPoint(x: -20, y: 0), over: frame) }
        #expect(hand.relatives == Array(repeating: CGPoint(x: -20 * Gain.maximumGain, y: 0), count: 3))
    }

    /// Both directions on both axes and the diagonals are scaled by one factor,
    /// so the pointer keeps the finger's exact direction, inside the ramp too.
    @MainActor @Test func everyDirectionIsScaledAlike() {
        let (hand, finger) = timed()
        began(hand, finger)
        let quick = [CGPoint(x: 20, y: 0), CGPoint(x: -20, y: 0), CGPoint(x: 0, y: 20), CGPoint(x: 0, y: -20),
                     CGPoint(x: 15, y: 15), CGPoint(x: -15, y: 15)]
        for delta in quick { sample(hand, finger, delta, over: frame) }
        #expect(hand.relatives == quick.map { times($0, Gain.maximumGain) })
        let ramp = CGPoint(x: 3, y: 4)                                                // 600 pt/s
        sample(hand, finger, ramp, over: frame)
        let gain = Gain.gain(forSpeed: 5 / CGFloat(frame))
        let moved = hand.relatives.last ?? .zero
        #expect(gain > 1 && gain < Gain.maximumGain)
        #expect(abs(moved.x - ramp.x * gain) < 1e-9 && abs(moved.y - ramp.y * gain) < 1e-9)
        #expect(abs(moved.x / moved.y - ramp.x / ramp.y) < 1e-12)
    }

    /// Each displacement is scaled by its own speed: a slow sample right after
    /// quick ones moves exactly as the finger does, and a reversal goes straight
    /// back at the reversing finger's own speed.
    @MainActor @Test func slowingDownAndTurningTakeEffectAtOnce() {
        let (hand, finger) = timed()
        began(hand, finger)
        for delta in [CGPoint(x: 20, y: 0), CGPoint(x: 20, y: 0), CGPoint(x: 0.5, y: 0), CGPoint(x: -20, y: 0), CGPoint(x: -0.5, y: 0)] {
            sample(hand, finger, delta, over: frame)
        }
        let quick = 20 * Gain.maximumGain
        #expect(hand.relatives == [CGPoint(x: quick, y: 0), CGPoint(x: quick, y: 0), CGPoint(x: 0.5, y: 0),
                                   CGPoint(x: -quick, y: 0), CGPoint(x: -0.5, y: 0)])
    }

    /// A sample with the previous sample's timestamp, a timestamp running
    /// backwards, and touches that report no timing all keep the exact motion.
    @MainActor @Test func unusableTimingKeepsTheExactMotion() {
        let (hand, finger) = timed()
        began(hand, finger)
        hand.fingers.points[0].x += 20
        hand.report(.changed)
        hand.clock.now += frame
        finger.touchTimestamp -= 0.01
        hand.fingers.points[0].x += 20
        hand.report(.changed)
        #expect(hand.relatives == [CGPoint(x: 20, y: 0), CGPoint(x: 20, y: 0)])
        let untimed = Hand(trackpad: true, [CGPoint(x: 400, y: 300)])
        untimed.land(0)
        untimed.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
        for _ in 0..<3 { untimed.move(0, by: CGPoint(x: 40, y: 0)) }
        #expect(untimed.relatives == Array(repeating: CGPoint(x: 40, y: 0), count: 3))
    }

    /// Nothing moves the pointer once the finger lifts, and the next stroke is
    /// timed afresh from its own recognized sample.
    @MainActor @Test func nothingMovesAfterTheLiftAndTheNextStrokeIsTimedAfresh() {
        let (hand, finger) = timed()
        began(hand, finger)
        sample(hand, finger, CGPoint(x: 20, y: 0), over: frame)
        hand.lift(0)
        sample(hand, finger, CGPoint(x: 20, y: 0), over: frame, .ended)
        #expect(hand.relatives.count == 1)
        #expect(hand.inputs.last.map { if case .pointerRelease = $0 { true } else { false } } == true)
        hand.clock.now += 2
        let next = hand.land(0)
        next.touchTimestamp = hand.clock.now
        began(hand, next)
        sample(hand, next, CGPoint(x: 20, y: 0), over: frame)
        sample(hand, next, CGPoint(x: 0.5, y: 0), over: frame)
        #expect(Array(hand.relatives.dropFirst()) == [CGPoint(x: 20 * Gain.maximumGain, y: 0), CGPoint(x: 0.5, y: 0)])
    }

    /// The reference sample is never paired with another sample's time. A
    /// pointer handover mid-stroke keeps the finger's own last sample, so the
    /// next quick sample is scaled by its own interval. A cancelled stroke moves
    /// nothing more, and the next sequence starts from its own samples. Without
    /// the finger's own touch the pan's translation is sent unscaled.
    @MainActor @Test func rebasesNeverPairAPositionWithAnotherSamplesTime() {
        let (hand, finger) = timed()
        began(hand, finger)
        sample(hand, finger, CGPoint(x: 0.5, y: 0), over: frame)
        hand.view.cancelPointer()
        sample(hand, finger, CGPoint(x: 20, y: 0), over: frame)
        #expect(hand.relatives == [CGPoint(x: 0.5, y: 0), CGPoint(x: 20 * Gain.maximumGain, y: 0)])
        hand.view.cancelInput()
        sample(hand, finger, CGPoint(x: 20, y: 0), over: frame)
        #expect(hand.relatives.count == 2)
        hand.lift(0)
        hand.clock.now += 1
        let next = hand.land(0)
        next.touchTimestamp = hand.clock.now
        began(hand, next)
        sample(hand, next, CGPoint(x: 0.5, y: 0), over: frame)
        #expect(hand.relatives.last == CGPoint(x: 0.5, y: 0))
        let unowned = Hand(trackpad: true, [CGPoint(x: 400, y: 300)])
        unowned.pan.points = [CGPoint(x: 400, y: 300)]
        unowned.pan.sampleState = .began
        _ = unowned.view.perform(NSSelectorFromString("moved:"), with: unowned.pan)
        unowned.pan.delta = CGPoint(x: 40, y: 0)
        unowned.pan.sampleState = .changed
        _ = unowned.view.perform(NSSelectorFromString("moved:"), with: unowned.pan)
        #expect(unowned.relatives == [CGPoint(x: 40, y: 0)])
    }

    /// An armed Trackpad long press presses once, where the pointer is, before
    /// any motion; its drag then moves with the same gain as any stroke, and
    /// the indicator shows from the arming to the lift.
    @MainActor @Test func anArmedDragPressesFirstThenMovesWithTheGain() {
        let (hand, finger) = timed()
        var states: [Bool] = []
        hand.view.onTouchDrag = { states.append($0) }
        hand.clock.now += 0.4
        hand.sendHold(.began)
        began(hand, finger)
        #expect(hand.inputs.count == 1 && hand.presses == [1])
        sample(hand, finger, CGPoint(x: 20, y: 0), over: frame)
        sample(hand, finger, CGPoint(x: 0.5, y: 0), over: frame)
        hand.lift(0)
        hand.sendHold(.ended)
        hand.report(.ended)
        #expect(hand.presses == [1])
        #expect(hand.relatives == [CGPoint(x: 20 * Gain.maximumGain, y: 0), CGPoint(x: 0.5, y: 0)])
        #expect(states == [true, false])
    }

    /// Direct input keeps its absolute positions at any speed.
    @MainActor @Test func directInputIsNeverScaled() {
        let (hand, finger) = timed(trackpad: false)
        began(hand, finger)
        hand.clock.now += DesktopView.secondFingerWindow
        var expected: [CGPoint] = []
        for _ in 0..<3 {
            sample(hand, finger, CGPoint(x: 20, y: 0), over: frame)
            expected.append(hand.fingers.points[0])
        }
        #expect(hand.presses == [1])
        #expect(hand.absolutes == expected)
    }
}
