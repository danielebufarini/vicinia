// Vicinia — host-declared client messages, the precision scroll wire form,
// scroll phases and units, and the wheel-pulse fallback.
// SPDX-License-Identifier: MIT
import Foundation
import Testing
import UIKit
@testable import Vicinia

/// Splits client input bytes into messages: 0x17 by its length field, RFB
/// pointer (6 bytes) and key (8 bytes) events by their fixed sizes.
enum ScrollWireReader {
    static func messages(_ bytes: [UInt8]) -> [[UInt8]] {
        var out: [[UInt8]] = [], offset = 0
        while offset < bytes.count {
            let size: Int
            switch bytes[offset] {
            case 0x17 where offset + 4 <= bytes.count: size = 4 + (Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3]))
            case 5: size = 6
            case 4: size = 8
            default: return out + [Array(bytes[offset...])]
            }
            out.append(Array(bytes[offset..<min(bytes.count, offset + size)]))
            offset += size
        }
        return out
    }
    static func u32(_ m: [UInt8], _ at: Int) -> UInt32 { m[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    static func i32(_ m: [UInt8], _ at: Int) -> Int32 { Int32(bitPattern: u32(m, at)) }
    static func i16(_ m: [UInt8], _ at: Int) -> Int16 { Int16(bitPattern: UInt16(m[at]) << 8 | UInt16(m[at + 1])) }
    static func f32(_ m: [UInt8], _ at: Int) -> Float { Float(bitPattern: u32(m, at)) }
    static func subtype(_ m: [UInt8]) -> UInt16 { UInt16(m[6]) << 8 | UInt16(m[7]) }
    /// Phase field: scroll-wheel events at 38, gesture-scroll events at 24.
    static func phase(_ m: [UInt8]) -> UInt32 { u32(m, subtype(m) == 11 ? 38 : 24) }
    /// Whole points of a scroll-wheel event; exact float32 deltas of a gesture-scroll event.
    static func points(_ m: [UInt8]) -> [Int32] { [i32(m, 26), i32(m, 30)] }
    static func gesture(_ m: [UInt8]) -> [Float] { [f32(m, 8), f32(m, 12)] }
}

/// ServerInit names written out byte by byte from the documented extension
/// layout: `00 00`, u32 flags, 16-byte bitmap (bit 0x80 >> (t % 8) of byte t / 8).
enum ServerNameFixtures {
    /// Flags 0x10; accepts 0x10 and 0x17 (byte 2 = 0x80 | 0x01) and 0x26 (byte 4 = 0x02); name "Mac".
    static let precision: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
                                     0x00, 0x00, 0x81, 0x00, 0x02, 0x00, 0x00, 0x00,
                                     0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x4D, 0x61, 0x63]
    /// Same, but 0x17 is not accepted (byte 2 = 0x80).
    static let withoutPrecision: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
                                            0x00, 0x00, 0x80, 0x00, 0x02, 0x00, 0x00, 0x00,
                                            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
}

@Suite("Host-declared client messages")
struct HostCommandsTests {
    @Test func extensionDeclaresFlagsAndAcceptedMessages() throws {
        let commands = try #require(HostCommands(serverName: ServerNameFixtures.precision))
        #expect(commands.flags == 0x10)
        #expect(commands.accepts(0x10) && commands.accepts(0x17) && commands.accepts(0x26))
        #expect(!commands.accepts(0x11) && !commands.accepts(0x16) && !commands.accepts(0x27) && !commands.accepts(0))
        #expect(commands.summary == "flags=0x10 accepted=00008100020000000000000000000000 precisionScroll=true")
    }

    @Test func precisionScrollAbsentFromTheBitmapIsNotAccepted() throws {
        let commands = try #require(HostCommands(serverName: ServerNameFixtures.withoutPrecision))
        #expect(!commands.accepts(HostCommands.precisionScroll) && commands.accepts(0x10))
    }

    @Test(arguments: [Array("fake".utf8), Array("Studio Mac of a long and ordinary name".utf8), [],
                      Array("A".utf8) + ServerNameFixtures.precision.dropFirst(),
                      [0x00, 0x41] + [UInt8](repeating: 0, count: 24)])
    func ordinaryNamesAreNotExtensions(_ name: [UInt8]) {
        #expect(HostCommands(serverName: name) == nil)
    }

    @Test func truncatedExtensionDeclaresNothing() {
        #expect(HostCommands(serverName: [0, 0]) == nil)
        #expect(HostCommands(serverName: Array(ServerNameFixtures.precision.prefix(21))) == nil)
        #expect(HostCommands(serverName: Array(ServerNameFixtures.precision.prefix(22))) != nil)
    }

    @Test func typesBeyondTheBitmapAreNotAccepted() throws {
        let all = try #require(HostCommands(serverName: [0, 0, 0, 0, 0, 0] + [UInt8](repeating: 0xff, count: 16)))
        #expect(all.accepts(0x7f) && !all.accepts(0x80) && !all.accepts(0xff))
    }
}

@Suite("Precision scroll wire form")
struct PrecisionScrollWireTests {
    @Test func scrollWheelEventFixture() {
        let bytes = PrecisionScrollWire.scrollWheel(points: CGPoint(x: 3, y: -25), phase: .began, at: (70, 60))
        #expect(bytes == [0x17, 0x00, 0x00, 0x36, 0x00, 0x01, 0x00, 0x0B,
                          0x00, 0x00, 0xFF, 0xFD, 0x00, 0x00,                          // lines 0, -3 (round -2.5 away from zero), 0
                          0x00, 0x00, 0x4C, 0xCD, 0xFF, 0xFD, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, // 16.16: 0.3, -2.5, 0
                          0x00, 0x00, 0x00, 0x03, 0xFF, 0xFF, 0xFF, 0xE7, 0x00, 0x00, 0x00, 0x00, // points 3, -25, 0
                          0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00,              // phase began, no momentum
                          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,              // count 0, continuous
                          0x00, 0x46, 0x00, 0x3C])
    }

    @Test func gestureScrollEventFixture() {
        let bytes = PrecisionScrollWire.gestureScroll(CGPoint(x: 0.25, y: -1.5), phase: .changed, at: (70, 60))
        #expect(bytes == [0x17, 0x00, 0x00, 0x20, 0x00, 0x01, 0x00, 0x08,
                          0x3E, 0x80, 0x00, 0x00, 0xBF, 0xC0, 0x00, 0x00,              // float32 0.25, -1.5
                          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                          0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00,              // phase changed
                          0x00, 0x46, 0x00, 0x3C])
    }

    @Test func phasesUseScrollPhaseValues() {
        #expect([ScrollPhase.began, .changed, .ended, .cancelled].map(PrecisionScrollWire.phaseValue) == [1, 2, 4, 8])
    }

    @Test func sanitizingBoundsAndNeutralizesInvalidValues() {
        #expect(PrecisionScrollWire.sanitized(CGPoint(x: 1e12, y: -1e12)) == CGPoint(x: 100_000, y: -100_000))
        #expect(PrecisionScrollWire.sanitized(CGPoint(x: CGFloat.nan, y: CGFloat.infinity)) == .zero)
        #expect(PrecisionScrollWire.sanitized(CGPoint(x: -CGFloat.infinity, y: -0.5)) == CGPoint(x: 0, y: -0.5))
    }
}

@Suite("Precision scroll input")
struct PrecisionScrollInputTests {
    private let geometry = DesktopGeometry(logical: CGRect(x: 10, y: 20, width: 100, height: 50),
                                           backing: CGRect(x: 20, y: 40, width: 200, height: 100))
    private let p = CGPoint(x: 35, y: 30)                                     // wire (70, 60)
    private typealias R = ScrollWireReader

    private func ready(precision: Bool = true) -> InputState {
        var input = InputState(); input.precisionScroll = precision; input.activate(geometry)
        return input
    }
    private func step(_ points: CGPoint, _ phase: ScrollPhase, pulses: CGPoint? = nil, continuous: Bool = true) -> RemoteInput {
        .scroll(p, ScrollMotion(points: points, pulses: pulses ?? points, phase: phase, continuous: continuous))
    }
    private func send(_ input: inout InputState, _ event: RemoteInput) -> [[UInt8]] {
        R.messages(input.encode(event, epoch: input.epoch))
    }

    @Test func formFollowsTheConnectionCapabilityAndTheSource() {
        var legacy = ready(precision: false)
        #expect(send(&legacy, step(CGPoint(x: 0, y: 2), .began)).map(\.first) == [5, 5, 5, 5])
        var precise = ready()
        let m = send(&precise, step(CGPoint(x: 0, y: 2), .began))
        #expect(m.map(\.first) == [0x17, 0x17] && m.map(R.subtype) == [11, 8])
        #expect(m.allSatisfy { R.u32($0, $0.count - 4) == 0x0046_003C })   // pointer wire position
        // A discrete mouse wheel keeps pulses even when the host accepts 0x17.
        #expect(send(&precise, step(CGPoint(x: 0, y: 2), .began, continuous: false)).map(\.first) == [5, 5, 5, 5])
    }

    @Test func phasesStayBalancedOnTheWire() {
        var input = ready()
        func phases(_ e: RemoteInput) -> [UInt32] { send(&input, e).map(R.phase) }
        #expect(phases(step(CGPoint(x: 0, y: 1), .began)) == [1, 1])
        #expect(phases(step(CGPoint(x: 0, y: 1), .changed)) == [2, 2])
        #expect(phases(step(.zero, .changed)).isEmpty)                         // nothing moved
        #expect(phases(step(.zero, .ended)) == [4, 4])
        #expect(phases(step(.zero, .ended)).isEmpty)                           // never ended twice
        #expect(phases(step(.zero, .cancelled)).isEmpty)
        #expect(phases(step(CGPoint(x: 1, y: 0), .changed)) == [1, 1])         // a step without a gesture begins one
        #expect(phases(step(CGPoint(x: 1, y: 0), .began)) == [8, 8, 1, 1])     // an unfinished gesture is cancelled first
        #expect(phases(step(.zero, .cancelled)) == [8, 8])
        let end = send(&input, step(CGPoint(x: 0, y: 1), .began)) + send(&input, step(CGPoint(x: 5, y: 5), .ended))
        #expect(R.points(end[2]) == [0, 0] && R.gesture(end[3]) == [0, 0])   // an end carries no displacement
    }

    @Test func fractionalDisplacementIsPreservedOnBothAxes() {
        var input = ready()
        var whole: [Int32] = [0, 0], lines = Set<Int16>()
        for i in 0..<10 {
            let m = send(&input, step(CGPoint(x: -0.25, y: 0.25), i == 0 ? .began : .changed))
            whole = zip(whole, R.points(m[0])).map { $0 + $1 }
            lines.formUnion([R.i16(m[0], 8), R.i16(m[0], 10)])
            #expect(R.gesture(m[1]) == [-0.25, 0.25])                          // exact, every event
        }
        #expect(whole == [-3, 3])                                              // 2.5 exact: within half a point
        #expect(lines == [0])
    }

    @Test func directionReversalCancelsWithoutDrift() {
        var input = ready()
        let first = send(&input, step(CGPoint(x: 0, y: 0.75), .began))
        let back = send(&input, step(CGPoint(x: 0, y: -0.75), .changed))
        #expect(R.points(first[0]) == [0, 1] && R.points(back[0]) == [0, -1])
        #expect(R.gesture(first[1]) == [0, 0.75] && R.gesture(back[1]) == [0, -0.75])
        var wheel = ready(precision: false)
        #expect(send(&wheel, step(.zero, .began, pulses: CGPoint(x: 0, y: 0.75))).isEmpty)
        #expect(send(&wheel, step(.zero, .changed, pulses: CGPoint(x: 0, y: -1))).isEmpty)    // -0.25 left
        #expect(send(&wheel, step(.zero, .changed, pulses: CGPoint(x: 0, y: -1))).map { $0[1] } == [16, 0])
    }

    @Test func releaseBarriersCancelAnOpenGestureOnce() throws {
        var input = ready()
        _ = input.encode(.buttons(p, 1), epoch: input.epoch)
        _ = send(&input, step(CGPoint(x: 0, y: 3), .began))
        input.invalidate()
        let released = R.messages(input.release())
        try #require(released.count == 3)
        #expect(released.prefix(2).map(R.phase) == [8, 8])
        #expect(released[2] == RFB.pointer(x: 70, y: 60, buttons: 0))         // cancelled before the button is released
        #expect(input.release().isEmpty)
        // Pointer-lock handover closes it too; an untrusted channel only forgets it.
        var handover = ready()
        _ = send(&handover, step(CGPoint(x: 0, y: 3), .began))
        #expect(R.messages(handover.encode(.pointerRelease, epoch: handover.epoch)).map(R.phase) == [8, 8])
        var untrusted = ready()
        _ = send(&untrusted, step(CGPoint(x: 0, y: 3), .began))
        untrusted.discard()
        #expect(untrusted.release().isEmpty)
    }

    @Test func precisionScrollNeverTouchesHeldButtons() {
        var input = ready()
        _ = input.encode(.buttons(p, 1), epoch: input.epoch)
        let m = send(&input, step(CGPoint(x: 2, y: 3), .began)) + send(&input, step(.zero, .ended))
        #expect(m.allSatisfy { $0.first == 0x17 })
        #expect(input.buttons == 1)
    }

    @Test func obsoleteEpochScrollIsDroppedAndOpensNothing() {
        var input = ready()
        let old = input.epoch
        input.invalidate(); input.activate(geometry)
        #expect(input.encode(step(CGPoint(x: 0, y: 3), .began), epoch: old).isEmpty)
        #expect(input.release().isEmpty)
    }

    @Test func boundaryAndInvalidDisplacement() {
        var input = ready()
        let m = send(&input, step(CGPoint(x: 1e9, y: -1e9), .began))
        #expect(R.i16(m[0], 8) == 10_000 && R.i16(m[0], 10) == -10_000)
        #expect(R.i32(m[0], 14) == 655_360_000 && R.i32(m[0], 18) == -655_360_000)
        #expect(R.points(m[0]) == [100_000, -100_000])
        #expect(R.gesture(m[1]) == [100_000, -100_000])
        var fresh = ready()
        #expect(send(&fresh, step(CGPoint(x: CGFloat.nan, y: CGFloat.infinity), .began)).isEmpty)
        #expect(send(&fresh, step(CGPoint(x: 0, y: 1), .changed)).map(R.phase) == [1, 1])
    }

    @Test func wheelPulsesAreSplitNeverClippedAndBounded() {
        var input = ready(precision: false)
        let x = send(&input, step(.zero, .began, pulses: CGPoint(x: 3, y: -2)))
        #expect(x.map { $0[1] } == [32, 0, 32, 0, 32, 0, 16, 0, 16, 0])       // horizontal, then vertical
        #expect(send(&input, step(.zero, .changed, pulses: CGPoint(x: 0, y: 200))).count == 400)
        let huge = send(&input, step(.zero, .changed, pulses: CGPoint(x: 0, y: 10_000)))
        #expect(huge.count == 2 * InputState.maximumPulses && input.droppedPulses == 10_000 - InputState.maximumPulses)
        #expect(input.wheelPulses == 3 + 2 + 200 + InputState.maximumPulses)
        let bound = ScrollMotion(points: .zero, pulses: CGPoint(x: CGFloat.nan, y: 1e12), phase: .changed, continuous: false).queuedByteBound
        #expect(bound == 12 * (1 + InputState.maximumPulses))
    }

    @Test func wheelRemainderLivesForOneGesture() {
        var input = ready(precision: false)
        var pulses: [Int] = []
        for phase in [ScrollPhase.began, .changed, .changed, .changed] {
            pulses.append(send(&input, step(.zero, phase, pulses: CGPoint(x: 0, y: 0.25))).count / 2)
        }
        #expect(pulses == [0, 0, 0, 1])                                        // remainder kept within the gesture
        #expect(send(&input, step(.zero, .changed, pulses: CGPoint(x: 0, y: 0.75))).isEmpty)
        #expect(send(&input, step(.zero, .ended, pulses: .zero)).isEmpty)       // 0.75 dropped at the end
        #expect(send(&input, step(.zero, .began, pulses: CGPoint(x: 0, y: 0.5))).isEmpty)   // not 1.25
    }

    @Test func precisionMessagesPassTheAppleWrapperUnchanged() throws {
        let key = [UInt8](repeating: 7, count: 16)
        let scroll = PrecisionScrollWire.scrollWheel(points: CGPoint(x: 1, y: 2), phase: .began, at: (1, 2))
            + PrecisionScrollWire.gestureScroll(CGPoint(x: 1, y: 2), phase: .began, at: (1, 2))
        let wrapped = try AppleInputWire.wrap(RFB.pointer(x: 1, y: 2, buttons: 0) + scroll + RFB.key(65, down: true), key: key)
        #expect(Array(wrapped[18..<(18 + scroll.count)]) == scroll)
        #expect(wrapped.count == 18 + scroll.count + 8)
        #expect(throws: (any Error).self) { try AppleInputWire.wrap(Array(scroll.prefix(40)), key: key) }
    }
}

@Suite("Scroll units")
struct ScrollUnitTests {
    private func transform(viewport: CGRect, logical: CGSize, backing: CGSize, zoom: CGFloat = 1, pan: CGPoint = .zero) -> ViewportTransform {
        ViewportTransform(geometry: DesktopGeometry(logical: CGRect(origin: .zero, size: logical), backing: CGRect(origin: .zero, size: backing)),
                          viewport: viewport, zoom: zoom, pan: pan)
    }
    private func expectClose(_ a: CGPoint, _ b: CGPoint) {
        #expect(abs(a.x - b.x) < 1e-9 && abs(a.y - b.y) < 1e-9)
    }

    /// Fit, zoom, display profile and device scale change how far remote content
    /// moves per view point exactly as they change positions.
    @Test func representativeDevicesProfilesAndZoom() {
        let iPad = CGRect(x: 0, y: 0, width: 1376, height: 1032), iPadBacking = CGSize(width: 2752, height: 2064)
        let d = CGPoint(x: 10, y: -20)
        expectClose(transform(viewport: iPad, logical: CGSize(width: 1376, height: 1032), backing: iPadBacking).desktopDelta(fromView: d), d)
        expectClose(transform(viewport: iPad, logical: iPadBacking, backing: iPadBacking).desktopDelta(fromView: d), CGPoint(x: 20, y: -40))
        expectClose(transform(viewport: iPad, logical: CGSize(width: 1376, height: 1032), backing: iPadBacking, zoom: 2)
            .desktopDelta(fromView: d), CGPoint(x: 5, y: -10))
        // iPhone at 3x, portrait: Retina logical = 1.5 view points, More Space = 3.
        let iPhone = CGRect(x: 0, y: 0, width: 420, height: 912), iPhoneBacking = CGSize(width: 1260, height: 2736)
        expectClose(transform(viewport: iPhone, logical: CGSize(width: 630, height: 1368), backing: iPhoneBacking).desktopDelta(fromView: d),
                    CGPoint(x: 15, y: -30))
        expectClose(transform(viewport: iPhone, logical: iPhoneBacking, backing: iPhoneBacking).desktopDelta(fromView: d), CGPoint(x: 30, y: -60))
    }

    struct Case: Sendable {
        let viewport: CGRect, logical: CGSize, backing: CGSize, zoom: CGFloat, pan: CGPoint
    }
    /// Retina iPad landscape; More Space iPad portrait, zoomed and panned;
    /// letterboxed iPhone landscape inside safe areas; iPhone portrait at maximum zoom.
    @Test(arguments: [Case(viewport: CGRect(x: 0, y: 0, width: 1376, height: 1032), logical: CGSize(width: 1376, height: 1032),
                           backing: CGSize(width: 2752, height: 2064), zoom: 1, pan: .zero),
                      Case(viewport: CGRect(x: 0, y: 0, width: 1032, height: 1376), logical: CGSize(width: 2064, height: 2752),
                           backing: CGSize(width: 2064, height: 2752), zoom: 2.5, pan: CGPoint(x: 40, y: -30)),
                      Case(viewport: CGRect(x: 68, y: 11, width: 776, height: 400), logical: CGSize(width: 1164, height: 600),
                           backing: CGSize(width: 2328, height: 1200), zoom: 1, pan: .zero),
                      Case(viewport: CGRect(x: 0, y: 0, width: 420, height: 912), logical: CGSize(width: 630, height: 1368),
                           backing: CGSize(width: 1260, height: 2736), zoom: 4, pan: CGPoint(x: -500, y: 900))])
    func deltaAgreesWithThePositionMapping(_ c: Case) throws {
        let viewport = c.viewport
        let t = transform(viewport: viewport, logical: c.logical, backing: c.backing, zoom: c.zoom, pan: c.pan)
        let p = CGPoint(x: viewport.midX, y: viewport.midY), d = CGPoint(x: 7.5, y: -3.25)
        let a = try #require(t.desktopPoint(fromView: p)), b = try #require(t.desktopPoint(fromView: CGPoint(x: p.x + d.x, y: p.y + d.y)))
        expectClose(t.desktopDelta(fromView: d), CGPoint(x: b.x - a.x, y: b.y - a.y))
    }
}

/// Feeds deterministic pan samples through the production target/action.
@MainActor final class ScrollPanSample: UIPanGestureRecognizer {
    var sampleState: UIGestureRecognizer.State = .changed
    var delta = CGPoint.zero
    var fingers = 2
    var point = CGPoint(x: 100, y: 100)
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override var numberOfTouches: Int { fingers }
    override func translation(in view: UIView?) -> CGPoint { delta }
    override func setTranslation(_ translation: CGPoint, in view: UIView?) { delta = translation }
    override func location(in view: UIView?) -> CGPoint { point }
    /// Two fingers 120 points apart around `point`.
    override func location(ofTouch index: Int, in view: UIView?) -> CGPoint { CGPoint(x: point.x + (index == 0 ? -60 : 60), y: point.y) }
}

@Suite("Scroll gestures")
struct ScrollGestureTests {
    /// A view whose clock stands still, so that no release has momentum.
    @MainActor private func recording() -> (DesktopView, () -> [String]) {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        view.uptime = { 1_000 }
        var events: [String] = []
        view.onInput = { event in
            switch event {
            case .wheel(let d, let phase, let continuous): events.append("\(phase)\(continuous ? "" : "-wheel") \(d.x),\(d.y)")
            case .relative: events.append("move")
            case .absolute: events.append("absolute")
            case .button(_, let mask, _, _): events.append("button\(mask)")
            case .release: events.append("release")
            default: events.append("other")
            }
        }
        return (view, { events })
    }
    @MainActor private func pan(_ view: DesktopView, _ g: ScrollPanSample, _ selector: String,
                                _ state: UIGestureRecognizer.State, _ delta: CGPoint = .zero, fingers: Int = 2) {
        g.sampleState = state; g.delta = delta; g.fingers = fingers
        g.point.x += delta.x; g.point.y += delta.y
        _ = view.perform(NSSelectorFromString(selector), with: g)
    }

    /// The pair scrolls once classified, from the travel since then; it ends
    /// without a barrier, which nothing held needs.
    @MainActor @Test func twoFingerScrollBeginsChangesAndEndsOnce() {
        let (view, events) = recording()
        let g = ScrollPanSample()
        pan(view, g, "moved:", .began, CGPoint(x: 0, y: 4))                     // recognition travel is not scrolled
        pan(view, g, "moved:", .changed, CGPoint(x: 0, y: 10))
        pan(view, g, "moved:", .changed, CGPoint(x: -1.5, y: 0.25))
        pan(view, g, "moved:", .changed, .zero)
        pan(view, g, "moved:", .ended, fingers: 0)
        #expect(events() == ["began 0.0,10.0", "changed -1.5,0.25", "ended 0.0,0.0"])
    }

    /// Lifting one finger ends the scroll once; the rest of the sequence, even
    /// with a second finger back down, neither moves the pointer nor scrolls.
    @MainActor @Test func liftingOneFingerEndsTheScrollAndSpendsTheSequence() {
        let (view, events) = recording()
        let g = ScrollPanSample()
        pan(view, g, "moved:", .began, CGPoint(x: 0, y: 5))
        pan(view, g, "moved:", .changed, CGPoint(x: 0, y: 10))
        pan(view, g, "moved:", .changed, CGPoint(x: 0, y: 3), fingers: 1)
        pan(view, g, "moved:", .changed, CGPoint(x: 0, y: 5))
        pan(view, g, "moved:", .cancelled)
        #expect(events() == ["began 0.0,10.0", "ended 0.0,0.0"])
    }

    @MainActor @Test func trackpadAndMouseWheelAreSeparateSources() {
        let (view, events) = recording()
        let g = ScrollPanSample()
        pan(view, g, "trackpadScrolled:", .began, CGPoint(x: 0, y: 2))
        pan(view, g, "trackpadScrolled:", .changed, CGPoint(x: 1, y: 0))
        pan(view, g, "trackpadScrolled:", .ended, CGPoint(x: 0, y: 0.5))
        pan(view, g, "wheelScrolled:", .began, CGPoint(x: 0, y: -12))
        pan(view, g, "wheelScrolled:", .cancelled)
        #expect(events() == ["began 0.0,2.0", "changed 1.0,0.0", "changed 0.0,0.5", "ended 0.0,0.0",
                             "began-wheel 0.0,-12.0", "cancelled-wheel 0.0,0.0"])
    }

    @MainActor @Test func localPanAndCancellationStopRemoteScrolling() {
        let (view, events) = recording()
        let g = ScrollPanSample()
        pan(view, g, "trackpadScrolled:", .began, CGPoint(x: 0, y: 2))
        view.cancelInput()                                                      // focus loss, pinch, geometry change
        pan(view, g, "trackpadScrolled:", .changed, CGPoint(x: 0, y: 2))        // a later step begins a new gesture
        view.panEnabled = true
        pan(view, g, "trackpadScrolled:", .changed, CGPoint(x: 0, y: 2))
        pan(view, g, "moved:", .changed, CGPoint(x: 0, y: 2))
        #expect(events() == ["began 0.0,2.0", "release", "began 0.0,2.0", "release"])
    }
}
