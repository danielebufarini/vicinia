// Vicinia — scroll momentum (its model, release velocity, wire form and
// lifecycle in the view), the two-finger classification rule, gesture
// ownership and finger transitions.
// SPDX-License-Identifier: MIT
import Foundation
import Testing
import UIKit
@testable import Vicinia

@Suite("Scroll momentum model")
struct ScrollMomentumModelTests {
    private let tau = CGFloat(ScrollMomentum.timeConstant)

    private func run(_ m: inout ScrollMomentum, from start: TimeInterval, every dt: TimeInterval) -> [CGPoint] {
        var steps: [CGPoint] = [], t = start
        while !m.isFinished, steps.count < 10_000 { t += dt; steps.append(m.step(to: t)) }
        return steps
    }

    @Test func slowOrInvalidReleasesHaveNone() {
        #expect(ScrollMomentum(release: CGPoint(x: 0, y: 149.9), at: 0) == nil)
        #expect(ScrollMomentum(release: CGPoint(x: 90, y: -120), at: 0) != nil)        // 150 diagonally
        #expect(ScrollMomentum(release: .zero, at: 0) == nil)
        #expect(ScrollMomentum(release: CGPoint(x: CGFloat.nan, y: 900), at: 0) == nil)
    }

    /// The same flick at 60 or 120 frames per second: smooth decay, the same
    /// bounded distance and duration.
    @Test(arguments: [1.0 / 60, 1.0 / 120])
    func momentumDecaysAndTravelsAtMostVelocityTimesItsTimeConstant(_ dt: TimeInterval) throws {
        var m = try #require(ScrollMomentum(release: CGPoint(x: 0, y: -1200), at: 10))
        let steps = run(&m, from: 10, every: dt)
        let total = steps.reduce(0) { $0 + $1.y }
        #expect(steps.allSatisfy { $0.x == 0 && $0.y < 0 })
        #expect(zip(steps, steps.dropFirst()).allSatisfy { abs($1.y) < abs($0.y) })
        #expect(total >= -1200 * tau - 1e-6 && total <= -(1200 - ScrollMomentum.stopSpeed) * tau + 1e-6)
        #expect(Double(steps.count) * dt <= ScrollMomentum.timeConstant * log(1200 / 10) + dt + 1e-9)
    }

    @Test func diagonalMomentumKeepsItsDirection() throws {
        var m = try #require(ScrollMomentum(release: CGPoint(x: 300, y: -400), at: 0))
        let steps = run(&m, from: 0, every: 1.0 / 60)
        #expect(!steps.isEmpty && steps.allSatisfy { abs($0.x / $0.y + 0.75) < 1e-9 })
    }

    @Test func aLateFrameMovesByBoundedTimeNotByTheBacklog() throws {
        var m = try #require(ScrollMomentum(release: CGPoint(x: 0, y: 1000), at: 0))
        let t = ScrollMomentum.timeConstant
        let late = m.step(to: 1)
        #expect(abs(late.y - CGFloat(1000 * t * (1 - exp(-ScrollMomentum.maximumStep / t)))) < 1e-6)
        #expect(abs(m.velocity.y - CGFloat(1000 * exp(-1 / t))) < 1e-6)
        #expect(m.step(to: 0.5) == .zero)                                               // time never runs backwards
    }

    @Test func speedIsBounded() throws {
        let m = try #require(ScrollMomentum(release: CGPoint(x: 0, y: -1e6), at: 0))
        #expect(abs(m.velocity.y + ScrollMomentum.maximumSpeed) < 1e-6 && m.velocity.x == 0)
    }

    @Test func repeatedFlicksBuildUpSpeedButAReversalDoesNot() throws {
        let carried = CGPoint(x: 0, y: -800)
        #expect(try #require(ScrollMomentum(release: CGPoint(x: 0, y: -1000), carrying: carried, at: 0)).velocity
                == CGPoint(x: 0, y: -1800))
        #expect(try #require(ScrollMomentum(release: CGPoint(x: 0, y: 1000), carrying: carried, at: 0)).velocity
                == CGPoint(x: 0, y: 1000))
        #expect(ScrollMomentum(release: CGPoint(x: 0, y: -100), carrying: carried, at: 0) == nil)  // a slow release stops
        let capped = try #require(ScrollMomentum(release: CGPoint(x: 0, y: -5000), carrying: CGPoint(x: 0, y: -5000), at: 0))
        #expect(abs(capped.velocity.y + ScrollMomentum.maximumSpeed) < 1e-6)
    }
}

@Suite("Scroll release velocity")
struct ScrollVelocityTests {
    @Test func steadyMotionGivesItsSpeed() {
        var v = ScrollVelocity()
        for i in 0..<12 { v.add(CGPoint(x: 1, y: -5), at: Double(i) / 120) }
        let r = v.velocity(at: 11.0 / 120 + 0.002)
        #expect(abs(r.x - 120) < 1e-6 && abs(r.y + 600) < 1e-6)
    }

    @Test func fingersHeldStillBeforeLiftingHaveNoVelocity() {
        var v = ScrollVelocity()
        for i in 0..<12 { v.add(CGPoint(x: 0, y: 8), at: Double(i) / 120) }
        #expect(v.velocity(at: 11.0 / 120 + ScrollVelocity.stillness + 0.001) == .zero)
        #expect(v.velocity(at: 11.0 / 120 + ScrollVelocity.stillness - 0.001) != .zero)
    }

    @Test func onlyTheLastMomentsCount() {
        var v = ScrollVelocity()
        for i in 0..<10 { v.add(CGPoint(x: 0, y: 40), at: Double(i) / 120) }           // fast, then
        for i in 10..<30 { v.add(CGPoint(x: 0, y: 1), at: Double(i) / 120) }          // slow for 167 ms
        #expect(abs(v.velocity(at: 29.0 / 120).y - 120) < 1e-6)
    }

    @Test func aSingleSampleHasNoVelocity() {
        var v = ScrollVelocity()
        v.add(CGPoint(x: 0, y: 30), at: 1)
        #expect(v.velocity(at: 1) == .zero)
    }
}

@Suite("Two-finger classification")
struct TwoFingerArbiterTests {
    private let a = CGPoint(x: 300, y: 200), b = CGPoint(x: 420, y: 200)                 // 120 apart
    private func moved(_ p: CGPoint, _ dx: CGFloat, _ dy: CGFloat) -> CGPoint { CGPoint(x: p.x + dx, y: p.y + dy) }

    @Test func nothingIsDecidedBeforeTheDecisionDistance() {
        let pair = TwoFingerArbiter(a, b)
        #expect(pair.decide(moved(a, 0, 7.9), moved(b, 0, 7.9)) == nil)                   // travel 7.9
        #expect(pair.decide(moved(a, -3.9, 0), moved(b, 3.9, 0)) == nil)                  // spread 7.8
    }

    @Test func travelWithIncidentalSeparationIsAScroll() {
        let pair = TwoFingerArbiter(a, b)
        #expect(pair.decide(moved(a, 0, 12), moved(b, 5, 12)) == .scroll)               // travel 12.3, spread 5
        #expect(pair.decide(moved(a, -8, 0), moved(b, -8, 0)) == .scroll)                // horizontal
        #expect(pair.decide(moved(a, 6, 6), moved(b, 6, 6)) == .scroll)                  // diagonal
    }

    @Test func spreadingOrClosingFingersAreAPinch() {
        let pair = TwoFingerArbiter(a, b)
        #expect(pair.decide(moved(a, -4, 0), moved(b, 4, 0)) == .zoom)                   // both outwards
        #expect(pair.decide(a, moved(b, -10, 0)) == .zoom)                               // one towards the other
        #expect(pair.decide(a, moved(b, 10, 10)) == .zoom)                               // one at 45°
    }

    /// Fingers that spread a little while both travel the same way scroll.
    @Test func aTieIsAScroll() {
        #expect(TwoFingerArbiter(a, b).decide(moved(a, -5, 10), moved(b, 5, 10)) == .scroll)
    }
}

@Suite("Momentum wire form")
struct MomentumWireTests {
    private let geometry = DesktopGeometry(logical: CGRect(x: 10, y: 20, width: 100, height: 50),
                                           backing: CGRect(x: 20, y: 40, width: 200, height: 100))
    private let p = CGPoint(x: 35, y: 30)                                                // wire (70, 60)
    private typealias R = ScrollWireReader

    private func ready(precision: Bool = true) -> InputState {
        var input = InputState(); input.precisionScroll = precision; input.activate(geometry)
        return input
    }
    private func step(_ points: CGPoint, _ phase: ScrollPhase) -> RemoteInput {
        .scroll(p, ScrollMotion(points: points, pulses: points, phase: phase, continuous: true))
    }
    private func send(_ input: inout InputState, _ event: RemoteInput) -> [[UInt8]] {
        R.messages(input.encode(event, epoch: input.epoch))
    }
    private func momentum(_ m: [UInt8]) -> UInt32 { R.u32(m, 42) }
    private func flick(_ input: inout InputState) {
        _ = send(&input, step(CGPoint(x: 0, y: 2), .began)); _ = send(&input, step(.zero, .ended))
        _ = send(&input, step(CGPoint(x: 0, y: 9), .momentum))
    }

    @Test func momentumEventFixture() {
        let bytes = PrecisionScrollWire.scrollWheel(points: CGPoint(x: 0, y: -12), momentum: .changed, at: (70, 60))
        #expect(bytes == [0x17, 0x00, 0x00, 0x36, 0x00, 0x01, 0x00, 0x0B,
                          0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00,                          // lines 0, -1 (-1.2), 0
                          0x00, 0x00, 0x00, 0x00, 0xFF, 0xFE, 0xCC, 0xCD, 0x00, 0x00, 0x00, 0x00, // 16.16: 0, -1.2, 0
                          0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xF4, 0x00, 0x00, 0x00, 0x00, // points 0, -12, 0
                          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,              // no scroll phase, momentum changed
                          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,              // count 0, continuous
                          0x00, 0x46, 0x00, 0x3C])
    }

    @Test func momentumFollowsANormalEndAsScrollWheelEventsOnly() {
        var input = ready()
        var all = send(&input, step(CGPoint(x: 0, y: -3), .began)) + send(&input, step(.zero, .ended))
        all += send(&input, step(CGPoint(x: 0, y: -12.4), .momentum))
        all += send(&input, step(.zero, .momentum))                                     // nothing moved
        all += send(&input, step(CGPoint(x: 0, y: -6.3), .momentum))
        all += send(&input, step(.zero, .momentumEnded))
        #expect(all.map(R.subtype) == [11, 8, 11, 8, 11, 11, 11])
        let tail = Array(all.suffix(3))
        #expect(tail.map(R.phase) == [0, 0, 0] && tail.map(momentum) == [1, 2, 3])
        #expect(tail.map(R.points) == [[0, -12], [0, -7], [0, 0]])                      // remainder carried
        #expect(send(&input, step(.zero, .momentumEnded)).isEmpty)                       // ended once
        #expect(input.momentumSteps == 3)
    }

    /// A remainder left when the fingers lift is not lost: it continues into the momentum.
    @Test func fractionalDisplacementCarriesFromTheGestureIntoItsMomentum() {
        var input = ready()
        var whole: Int32 = 0
        for (d, phase) in [(0.4, ScrollPhase.began), (0, .ended), (0.4, .momentum), (0, .momentumEnded)] {
            whole += send(&input, step(CGPoint(x: 0, y: d), phase)).filter { R.subtype($0) == 11 }.map { R.points($0)[1] }.reduce(0, +)
        }
        #expect(whole == 1)                                                              // 0.8 exact
    }

    /// Only a normal end, in this epoch, with nothing but pointer motion since.
    @Test func momentumNeedsTheGestureItContinues() {
        func momentumAfter(_ prepare: (inout InputState) -> Void) -> [[UInt8]] {
            var input = ready()
            _ = send(&input, step(CGPoint(x: 0, y: 2), .began))
            prepare(&input)
            return send(&input, step(CGPoint(x: 0, y: 5), .momentum))
        }
        let end = step(.zero, .ended)
        #expect(momentumAfter { _ = send(&$0, end) }.count == 1)
        #expect(momentumAfter { _ = send(&$0, end); _ = $0.encode(.move(p), epoch: $0.epoch) }.count == 1)
        #expect(momentumAfter { _ = $0 }.isEmpty)                                         // still open
        #expect(momentumAfter { _ = send(&$0, step(.zero, .cancelled)) }.isEmpty)
        #expect(momentumAfter { _ = send(&$0, end); _ = $0.encode(.buttons(p, 1), epoch: $0.epoch) }.isEmpty)
        #expect(momentumAfter { _ = send(&$0, end); _ = $0.encode(.key(0x61, true), epoch: $0.epoch) }.isEmpty)
        #expect(momentumAfter { _ = send(&$0, end); _ = send(&$0, step(.zero, .momentumEnded)) }.isEmpty)
        #expect(momentumAfter { _ = send(&$0, end); _ = $0.release() }.isEmpty)
        #expect(momentumAfter { _ = send(&$0, end); $0.invalidate(); $0.activate(geometry) }.isEmpty)
    }

    @Test func aNewTouchEndsMomentumBeforeItsGestureBegins() {
        var input = ready()
        flick(&input)
        let reversed = send(&input, step(CGPoint(x: 0, y: -4), .began))
        #expect(reversed.map(R.subtype) == [11, 11, 8])
        #expect(reversed.map(R.phase) == [0, 1, 1] && momentum(reversed[0]) == 3)
        #expect(R.points(reversed[1]) == [0, -4])
    }

    @Test func barriersEndMomentumOnceBeforeReleasingButtons() throws {
        var input = ready()
        _ = input.encode(.buttons(p, 1), epoch: input.epoch)
        flick(&input)
        input.invalidate()
        let released = R.messages(input.release())
        try #require(released.count == 2)
        #expect(R.subtype(released[0]) == 11 && momentum(released[0]) == 3 && R.points(released[0]) == [0, 0])
        #expect(released[1] == RFB.pointer(x: 70, y: 60, buttons: 0))
        #expect(input.release().isEmpty)
        var handover = ready()
        flick(&handover)
        #expect(R.messages(handover.encode(.pointerRelease, epoch: handover.epoch)).map(momentum) == [3])
        var untrusted = ready()
        flick(&untrusted)
        untrusted.discard()
        #expect(untrusted.release().isEmpty)
    }

    @Test func aHostWithoutPrecisionScrollGetsNoMomentum() {
        var input = ready(precision: false)
        _ = send(&input, step(CGPoint(x: 0, y: 2), .began)); _ = send(&input, step(.zero, .ended))
        #expect(send(&input, step(CGPoint(x: 0, y: 40), .momentum)).isEmpty)
        #expect(send(&input, step(.zero, .momentumEnded)).isEmpty)
        #expect(input.wheelPulses == 2 && input.momentumSteps == 0)
    }
}

/// System uptime under the test's control.
@MainActor final class TestUptime {
    var now: TimeInterval = 1_000
}

@Suite("Scroll momentum gestures")
struct ScrollMomentumGestureTests {
    private let tau = CGFloat(ScrollMomentum.timeConstant)

    @MainActor private func rig(trackpad: Bool = true) -> (DesktopView, InputRecord, FingerPanSample, TestUptime) {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.trackpad = trackpad
        let uptime = TestUptime()
        view.uptime = { uptime.now }
        let pan = FingerPanSample()
        return (view, InputRecord(view), pan, uptime)
    }

    /// Two fingers land, travel `d` per 1/120 s and lift (unless `lift` is false).
    @MainActor @discardableResult
    private func flick(_ view: DesktopView, _ pan: FingerPanSample, _ uptime: TestUptime, by d: CGPoint,
                       steps: Int = 6, lift: Bool = true) -> [FingerTouch] {
        pan.fingers = FingerSet([CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        let touches = [land(view, pan.fingers, 0), land(view, pan.fingers, 1)]
        pan.send(to: view, .began, CGPoint(x: d.x / 2, y: d.y / 2))
        for _ in 0..<steps { uptime.now += 1.0 / 120; pan.send(to: view, .changed, d) }
        if lift {
            pan.send(to: view, .ended, touches: 0)
            touches.forEach { $0.touchPhase = .ended }
        }
        return touches
    }

    @MainActor private func frames(_ view: DesktopView, _ uptime: TestUptime, _ count: Int) {
        for _ in 0..<count { uptime.now += 1.0 / 60; view.advanceMomentum() }
    }

    @MainActor @Test func aFlickCarriesOnAsMomentumThatDecaysAndEndsOnce() {
        let (view, record, pan, uptime) = rig()
        flick(view, pan, uptime, by: CGPoint(x: 0, y: -10))                              // 1200 points per second
        #expect(record.events.last == "wheel ended 0.0,0.0")
        let lifted = (events: record.events.count, scrolls: record.scrolls.count)
        frames(view, uptime, 400)
        let after = Array(record.events.dropFirst(lifted.events))
        let inertia = Array(record.scrolls.dropFirst(lifted.scrolls))
        #expect(after.last == "wheel momentumEnded 0.0,0.0")
        #expect(after.dropLast().allSatisfy { $0.hasPrefix("wheel momentum ") })
        #expect(inertia.count > 20 && inertia.allSatisfy { $0.x == 0 && $0.y < 0 })
        #expect(zip(inertia, inertia.dropFirst()).allSatisfy { abs($1.y) < abs($0.y) })
        let total = inertia.reduce(0) { $0 + $1.y }
        #expect(total >= -1200 * tau - 1e-6 && total <= -(1200 - ScrollMomentum.stopSpeed) * tau + 1e-6)
    }

    @MainActor @Test func slowOrStoppedReleasesStopWhereTheFingersLeft() {
        let (view, record, pan, uptime) = rig()
        flick(view, pan, uptime, by: CGPoint(x: 0, y: -1))                               // 120 points per second
        let slow = record.events.count
        frames(view, uptime, 10)
        #expect(record.events.count == slow)
        let touches = flick(view, pan, uptime, by: CGPoint(x: 0, y: -10), lift: false)
        uptime.now += ScrollVelocity.stillness + 0.01                                      // held still, then lifted
        pan.send(to: view, .ended, touches: 0)
        touches.forEach { $0.touchPhase = .ended }
        let stopped = record.events.count
        frames(view, uptime, 10)
        #expect(record.events.count == stopped)
    }

    @MainActor @Test func aNewTouchStopsMomentumAtOnceAndItsTapIsNotAClick() {
        let (view, record, pan, uptime) = rig()
        flick(view, pan, uptime, by: CGPoint(x: 0, y: -10))
        frames(view, uptime, 2)
        let before = record.events.count
        let stopping = land(view, FingerSet([CGPoint(x: 500, y: 300)]), 0)
        #expect(Array(record.events.dropFirst(before)) == ["wheel momentumEnded 0.0,0.0"])
        frames(view, uptime, 5)
        stopping.touchPhase = .ended
        TapSample().send(to: view, "tapped:")
        #expect(record.events.count == before + 1)
        land(view, FingerSet([CGPoint(x: 500, y: 300)]), 0)                               // a later, ordinary tap clicks
        TapSample().send(to: view, "tapped:")
        #expect(record.events.last == "click1")
    }

    @MainActor @Test func cancellationEndsMomentumBeforeItsBarrier() {
        let (view, record, pan, uptime) = rig()
        flick(view, pan, uptime, by: CGPoint(x: 0, y: -10))
        frames(view, uptime, 1)
        var before = record.events.count
        view.cancelInput()                                                               // focus loss, background, epoch, close
        #expect(Array(record.events.dropFirst(before)) == ["wheel momentumEnded 0.0,0.0", "release"])
        frames(view, uptime, 3)
        #expect(record.events.count == before + 2)
        flick(view, pan, uptime, by: CGPoint(x: 0, y: 10))
        frames(view, uptime, 1)
        before = record.events.count
        view.cancelPointer()                                                             // pointer-lock handover
        #expect(Array(record.events.dropFirst(before)) == ["wheel momentumEnded 0.0,0.0", "pointerRelease"])
    }

    @MainActor @Test func aKeyOrPressEndsMomentumButPointerMotionDoesNot() {
        let (view, record, pan, uptime) = rig()
        flick(view, pan, uptime, by: CGPoint(x: 0, y: -10))
        frames(view, uptime, 1)
        let hover = UIHoverGestureRecognizer()
        _ = view.perform(NSSelectorFromString("hovered:"), with: hover)
        frames(view, uptime, 1)
        #expect(record.events.suffix(2).first?.hasPrefix("absolute") == true)
        #expect(record.events.last?.hasPrefix("wheel momentum ") == true)
        let before = record.events.count
        view.stroke(0x61)
        #expect(Array(record.events.dropFirst(before)) == ["wheel momentumEnded 0.0,0.0", "key", "key"])
    }

    @MainActor @Test func aTrackpadFlickGetsMomentumAndAMouseWheelNever() {
        let (view, record, pan, uptime) = rig()
        pan.fingers = FingerSet([CGPoint(x: 300, y: 300)])
        for (selector, phase) in [("wheelScrolled:", "wheel"), ("trackpadScrolled:", "trackpad")] {
            pan.send(to: view, .began, CGPoint(x: 0, y: 10), selector)
            for _ in 0..<6 { uptime.now += 1.0 / 120; pan.send(to: view, .changed, CGPoint(x: 0, y: 10), selector) }
            pan.send(to: view, .ended, .zero, selector)
            let lifted = record.events.count
            frames(view, uptime, 3)
            let momentum = record.events.dropFirst(lifted).filter { $0.hasPrefix("wheel momentum ") }
            #expect(momentum.isEmpty == (phase == "wheel"), "\(phase)")
        }
        // A new trackpad gesture stops it.
        let before = record.events.count
        pan.send(to: view, .began, .zero, "trackpadScrolled:")
        #expect(Array(record.events.dropFirst(before)) == ["wheel momentumEnded 0.0,0.0"])
    }

    @MainActor @Test func repeatedFlicksBuildUpSpeedAndAReversalStartsAfresh() {
        let (view, record, pan, uptime) = rig()
        func firstMomentumStep(_ d: CGPoint) -> CGPoint? {
            flick(view, pan, uptime, by: d)
            let lifted = record.scrolls.count
            frames(view, uptime, 1)
            return record.scrolls.dropFirst(lifted).first
        }
        let single = firstMomentumStep(CGPoint(x: 0, y: -10))
        let repeated = firstMomentumStep(CGPoint(x: 0, y: -10))                           // interrupted by its own landing
        let reversed = firstMomentumStep(CGPoint(x: 0, y: 10))
        #expect(single.map { $0.y < 0 } == true && repeated.map { $0.y < 0 } == true)
        #expect((repeated?.y ?? 0) < 1.5 * (single?.y ?? 0))
        #expect(reversed.map { $0.y > 0 && abs($0.y - abs(single?.y ?? 0)) < 1e-6 } == true)
    }

    /// When one finger of a flicking pair lifts first, the flick still carries
    /// on, and the last finger's lift neither releases nor stops it.
    @MainActor @Test func liftingTheFingersOneByOneKeepsTheFlick() {
        let (view, record, pan, uptime) = rig(trackpad: false)
        let touches = flick(view, pan, uptime, by: CGPoint(x: 0, y: -10), lift: false)
        pan.fingers.points.removeLast(); touches[1].touchPhase = .ended
        pan.send(to: view, .changed, CGPoint(x: 0, y: -10))
        pan.send(to: view, .ended, touches: 0)
        touches[0].touchPhase = .ended
        let lifted = record.events.count
        frames(view, uptime, 3)
        #expect(!record.events.contains("release") && !record.events.contains("pointerRelease") && record.pointerOrButtons.isEmpty)
        #expect(record.events.dropFirst(lifted).count == 3)
        #expect(record.events.dropFirst(lifted).allSatisfy { $0.hasPrefix("wheel momentum ") })
    }
}

@Suite("Two-finger ownership and transitions")
struct TwoFingerOwnershipTests {
    @MainActor private func rig(trackpad: Bool = true) -> (DesktopView, InputRecord, FingerSet, FingerPanSample, FingerPinchSample, TestUptime) {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        view.trackpad = trackpad
        let uptime = TestUptime()
        view.uptime = { uptime.now }
        let fingers = FingerSet([CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        let pan = FingerPanSample(); pan.fingers = fingers
        let pinch = FingerPinchSample(); pinch.fingers = fingers
        return (view, InputRecord(view), fingers, pan, pinch, uptime)
    }

    /// Both recognizers follow the pinch; the pan's jitter never scrolls the
    /// Mac, the takeover barrier is sent once, and the finger left after the
    /// pinch is not the pointer.
    @MainActor @Test func aGenuinePinchZoomsAndNeverScrollsTheMac() {
        let (view, record, fingers, pan, pinch, _) = rig(trackpad: false)
        var zooms: [CGFloat] = []
        view.onZoom = { scale, _, _ in zooms.append(scale) }
        land(view, fingers, 0); let second = land(view, fingers, 1); pinch.touchDown()
        for step in 0..<6 {
            fingers.points[0].x -= 3; fingers.points[1].x += 3
            pinch.send(to: view, step == 0 ? .began : .changed)
            pan.send(to: view, step == 0 ? .began : .changed, CGPoint(x: 0, y: 0.5))
        }
        fingers.points.removeLast(); second.touchPhase = .ended
        pinch.send(to: view, .ended)
        pan.send(to: view, .changed, CGPoint(x: 15, y: 15))
        pan.send(to: view, .ended, touches: 0)
        #expect(!zooms.isEmpty && abs(zooms.reduce(1, *) - 156.0 / 120) < 1e-9)     // from where the fingers landed
        #expect(record.events == ["pointerRelease"])
    }

    @MainActor @Test func aClassifiedScrollIgnoresALaterSpread() {
        let (view, record, fingers, pan, pinch, _) = rig()
        var zooms = 0
        view.onZoom = { _, _, _ in zooms += 1 }
        land(view, fingers, 0); land(view, fingers, 1); pinch.touchDown()
        pan.send(to: view, .began, CGPoint(x: 0, y: 4))
        pan.send(to: view, .changed, CGPoint(x: 0, y: 6))                                 // classified: a scroll
        pinch.send(to: view, .began)
        for _ in 0..<5 {
            fingers.points[1].x += 10
            pinch.send(to: view, .changed)
            pan.send(to: view, .changed, CGPoint(x: 0, y: 3))
        }
        #expect(zooms == 0)
        #expect(record.events.first == "wheel began 0.0,6.0")
        #expect(record.events.filter { $0.hasPrefix("wheel changed") }.count == 5)
    }

    @MainActor @Test func aClassifiedPinchIgnoresLaterTravel() {
        let (view, record, fingers, pan, pinch, _) = rig()
        var focal: [CGPoint] = []
        view.onZoom = { _, _, to in focal.append(to) }
        land(view, fingers, 0); land(view, fingers, 1); pinch.touchDown()
        fingers.points[0].x -= 5; fingers.points[1].x += 5
        pinch.send(to: view, .began)                                                      // classified: a pinch
        for _ in 0..<5 {
            pan.send(to: view, .changed, CGPoint(x: 0, y: 20))
            pinch.send(to: view, .changed)
        }
        #expect(record.events == ["pointerRelease"])
        #expect(focal.count == 6 && focal.last == CGPoint(x: 360, y: 400))                // the classifying spread, then each step
    }

    /// Local pan keeps the first recognizer as owner and zooms at once.
    @MainActor @Test func localPanModeKeepsItsOwnership() {
        let (view, record, fingers, pan, pinch, _) = rig()
        view.panEnabled = true
        var zooms = 0, pans = 0
        view.onZoom = { _, _, _ in zooms += 1 }
        view.onPan = { _ in pans += 1 }
        #expect(!view.gestureRecognizer(view.panRecognizer, shouldRecognizeSimultaneouslyWith: view.pinchRecognizer))
        pinch.touchDown()
        fingers.points[1].x += 1
        pinch.send(to: view, .began); pinch.send(to: view, .changed)
        pan.send(to: view, .changed, CGPoint(x: 0, y: 2))
        #expect(zooms == 1 && pans == 1)
        #expect(record.events == ["release", "pointerRelease"])                     // the mode switch, then the pinch's takeover
        view.panEnabled = false
        #expect(view.gestureRecognizer(view.panRecognizer, shouldRecognizeSimultaneouslyWith: view.pinchRecognizer))
    }

    /// Once the window for a second finger has passed, a Direct drag presses
    /// where it began and owns the sequence: a second finger neither releases
    /// nor moves it, and the drag follows its own finger until the fingers lift.
    @MainActor @Test func aSettledDragKeepsItsFingerWhenASecondOneLands() {
        let (view, record, _, pan, _, uptime) = rig(trackpad: false)
        let fingers = FingerSet([CGPoint(x: 300, y: 300)])
        pan.fingers = fingers
        let first = land(view, fingers, 0)
        pan.send(to: view, .began, CGPoint(x: 0, y: 12))
        #expect(record.events.isEmpty)
        uptime.now += DesktopView.secondFingerWindow + 0.001
        pan.send(to: view, .changed, CGPoint(x: 0, y: 3))
        #expect(record.events == ["button1@300.0,312.0", "absolute@300.0,315.0"])
        fingers.points.append(CGPoint(x: 420, y: 315))
        let second = land(view, fingers, 1)
        pan.send(to: view, .changed, CGPoint(x: 0, y: 2))
        #expect(record.events.last == "absolute@300.0,317.0")
        #expect(!record.events.contains("release") && !record.events.contains("pointerRelease"))
        pan.send(to: view, .ended, touches: 0)
        #expect(record.events.last == "pointerRelease")
        first.touchPhase = .ended; second.touchPhase = .ended
        // A new finger that starts travelling only after the window presses at once.
        let next = FingerSet([CGPoint(x: 100, y: 100)])
        let later = FingerPanSample(); later.fingers = next
        land(view, next, 0)
        uptime.now += DesktopView.secondFingerWindow + 0.001
        later.send(to: view, .began, CGPoint(x: 12, y: 0))
        #expect(record.events.last == "button1@112.0,100.0")
    }
}
