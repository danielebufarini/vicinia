// Vicinia — one session-owned pressed-state ledger, logical coordinates only.
// RFB key/pointer grammar for the HPSS control channel.
// SPDX-License-Identifier: MIT
import Foundation

enum RemoteInput: Sendable {
    /// `buttons`: the held button mask at a point. `clicks` is how many clicks
    /// a new press makes, declared with the press and repeated on its release;
    /// 0 leaves the count to the host.
    case move(CGPoint), buttons(CGPoint, UInt8, clicks: UInt8 = 0), scroll(CGPoint, ScrollMotion), key(UInt32, Bool), release, pointerRelease
    var isMove: Bool { if case .move = self { true } else { false } }
    var isMomentumStep: Bool { if case .scroll(_, let motion) = self { motion.phase == .momentum } else { false } }
    var kindName: String {
        switch self {
        case .move: "move"
        case .buttons: "buttons"
        case .scroll: "scroll"
        case .key: "key"
        case .release: "release"
        case .pointerRelease: "pointerRelease"
        }
    }
}

struct InputState {
    private(set) var epoch: UInt64 = 0
    private(set) var enabled = false
    private(set) var buttons: UInt8 = 0
    /// The click count the held press declared, repeated on its release; 0
    /// when no button is held or the press declared none.
    private var pressClicks: UInt8 = 0
    private(set) var keys: [UInt32] = []
    private var point = CGPoint.zero
    private var geometry: DesktopGeometry?
    /// The host accepts precision scroll messages. Set from this connection's
    /// ServerInit and never carried to another connection.
    var precisionScroll = false
    /// A precision gesture began on the wire and has not ended: like a held
    /// button, the release barriers close it.
    private var scrollOpen = false
    /// Momentum began on the wire and has not ended; the release barriers close it too.
    private var momentumOpen = false
    /// The last gesture ended normally with nothing but pointer motion since,
    /// in this epoch: only then may momentum follow it.
    private var momentumAllowed = false
    /// Sub-point remainder of the precision form's whole-point fields, carried
    /// from a gesture into its momentum.
    private var scrollResidue = CGPoint.zero
    /// Sub-pulse remainder of the wheel-pulse form, kept for one gesture.
    private var pulseResidue = CGPoint.zero
    /// Wheel pulses per axis and event: every valid displacement is sent in
    /// full; only a physically implausible excess is dropped, and counted.
    static let maximumPulses = 1024
    private(set) var droppedPulses = 0
    private(set) var precisionSteps = 0
    private(set) var momentumSteps = 0
    private(set) var wheelPulses = 0

    mutating func activate(_ geometry: DesktopGeometry) { self.geometry = geometry; epoch &+= 1; enabled = true; momentumAllowed = false }
    // Close the gate immediately; retain dispatched presses and their geometry
    // until the mandatory release reaches the existing serial send boundary.
    mutating func invalidate() { enabled = false; epoch &+= 1; momentumAllowed = false }
    mutating func discard() {
        invalidate()
        buttons = 0; pressClicks = 0; keys.removeAll()
        scrollOpen = false; momentumOpen = false; scrollResidue = .zero; pulseResidue = .zero
    }
    mutating func release() -> [UInt8] {
        var bytes = endScroll()
        if buttons != 0, let geometry {
            bytes += Self.pointerEvent(at: geometry.wirePoint(fromDesktop: point), buttons: 0, clicks: pressClicks)
        }
        for key in keys.reversed() { bytes += RFB.key(key, down: false) }
        buttons = 0; pressClicks = 0; keys.removeAll()
        return bytes
    }
    /// Pointer-lock handover: release remotely held buttons, keep held keys.
    /// Empty (sent as nothing) when no button is held, like `release()`.
    mutating func releasePointer() -> [UInt8] {
        var bytes = endScroll()
        if buttons != 0, let geometry {
            bytes += Self.pointerEvent(at: geometry.wirePoint(fromDesktop: point), buttons: 0, clicks: pressClicks)
        }
        buttons = 0; pressClicks = 0
        return bytes
    }
    /// A pointer event that declares `clicks` when there are any, otherwise
    /// the standard form.
    private static func pointerEvent(at p: (x: UInt16, y: UInt16), buttons: UInt8, clicks: UInt8) -> [UInt8] {
        clicks > 0 ? AppleInputWire.pointer(x: p.x, y: p.y, buttons: buttons, clicks: clicks)
            : RFB.pointer(x: p.x, y: p.y, buttons: buttons)
    }
    func accepts(epoch: UInt64) -> Bool { enabled && epoch == self.epoch }
    mutating func encode(_ event: RemoteInput, epoch: UInt64) -> [UInt8] {
        guard accepts(epoch: epoch), let geometry else { return [] }
        switch event {
        case .release: return release()
        case .pointerRelease: return releasePointer()
        case .move(let p): point = p
        case .buttons(let p, let mask, let clicks):
            // A press declares its own count and its release repeats it, so the
            // count never outlives the press; any other change declares nothing.
            var declared: UInt8 = 0
            if buttons == 0, mask != 0 { pressClicks = clicks; declared = clicks }
            else if buttons != 0, mask == 0 { declared = pressClicks; pressClicks = 0 }
            point = p; buttons = mask; momentumAllowed = false
            return Self.pointerEvent(at: geometry.wirePoint(fromDesktop: point), buttons: buttons, clicks: declared)
        case .scroll(let p, let motion):
            point = p
            let position = geometry.wirePoint(fromDesktop: p)
            // The capability is fixed for the connection, so a gesture never
            // changes form midway.
            return precisionScroll && motion.continuous ? precise(motion, at: position) : wheel(motion, at: position)
        case .key(let key, let down):
            momentumAllowed = false
            if down { if !keys.contains(key) { keys.append(key) } }
            else { keys.removeAll { $0 == key } }
            return RFB.key(key, down: down)
        }
        let p = geometry.wirePoint(fromDesktop: point)
        return RFB.pointer(x: p.x, y: p.y, buttons: buttons)
    }

    /// Phases on the wire are balanced whatever arrives: a step without an
    /// open gesture begins one, a begin while one is open first cancels it, and
    /// an end without one sends nothing. Momentum begins only right after a
    /// normal end and yields to any new gesture. Whole points carry their
    /// remainder forward; the gesture-scroll event carries the exact displacement.
    private mutating func precise(_ motion: ScrollMotion, at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        switch motion.phase {
        case .began, .changed:
            let delta = PrecisionScrollWire.sanitized(motion.points)
            guard delta != .zero else { return [] }
            momentumAllowed = false
            var bytes = momentumOpen ? closeMomentum(at: position) : []
            if motion.phase == .began, scrollOpen { bytes += closeScroll(.cancelled, at: position) }
            let phase: ScrollPhase = scrollOpen ? .changed : .began
            if !scrollOpen { scrollOpen = true; scrollResidue = .zero }
            let exact = CGPoint(x: delta.x + scrollResidue.x, y: delta.y + scrollResidue.y)
            let whole = CGPoint(x: exact.x.rounded(), y: exact.y.rounded())
            scrollResidue = CGPoint(x: exact.x - whole.x, y: exact.y - whole.y)
            precisionSteps += 1
            return bytes + PrecisionScrollWire.scrollWheel(points: whole, phase: phase, at: position)
                + PrecisionScrollWire.gestureScroll(delta, phase: phase, at: position)
        case .ended, .cancelled:
            momentumAllowed = false
            guard scrollOpen else { return [] }
            let bytes = closeScroll(motion.phase, at: position)
            momentumAllowed = motion.phase == .ended
            return bytes
        case .momentum:
            let delta = PrecisionScrollWire.sanitized(motion.points)
            guard delta != .zero, momentumOpen || momentumAllowed else { return [] }
            let phase: PrecisionScrollWire.MomentumPhase = momentumOpen ? .changed : .began
            momentumOpen = true; momentumAllowed = false
            let exact = CGPoint(x: delta.x + scrollResidue.x, y: delta.y + scrollResidue.y)
            let whole = CGPoint(x: exact.x.rounded(), y: exact.y.rounded())
            scrollResidue = CGPoint(x: exact.x - whole.x, y: exact.y - whole.y)
            momentumSteps += 1
            return PrecisionScrollWire.scrollWheel(points: whole, momentum: phase, at: position)
        case .momentumEnded:
            momentumAllowed = false
            return momentumOpen ? closeMomentum(at: position) : []
        }
    }

    /// The end of a gesture carries no displacement. A normal end keeps the
    /// remainder for its momentum; otherwise a remainder below half a point is
    /// dropped with it.
    private mutating func closeScroll(_ phase: ScrollPhase, at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        scrollOpen = false
        if phase != .ended { scrollResidue = .zero }
        precisionSteps += 1
        return PrecisionScrollWire.scrollWheel(points: .zero, phase: phase, at: position)
            + PrecisionScrollWire.gestureScroll(.zero, phase: phase, at: position)
    }

    private mutating func closeMomentum(at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        momentumOpen = false; scrollResidue = .zero
        momentumSteps += 1
        return PrecisionScrollWire.scrollWheel(points: .zero, momentum: .ended, at: position)
    }

    /// Release barriers cancel an open precision gesture, or end its momentum,
    /// at the last position and forget the pulse remainder: the gesture owner changed.
    private mutating func endScroll() -> [UInt8] {
        pulseResidue = .zero; momentumAllowed = false
        guard let geometry else { scrollOpen = false; momentumOpen = false; return [] }
        let position = geometry.wirePoint(fromDesktop: point)
        if momentumOpen { return closeMomentum(at: position) }
        return scrollOpen ? closeScroll(.cancelled, at: position) : []
    }

    /// RFB wheel pulses: a press with the wheel bit (vertical 8/16, horizontal
    /// 32/64) and the release, keeping held buttons in both so the ledger never
    /// sees a transition. The fractional remainder survives the whole gesture
    /// and starts again at each begin; the sub-pulse part left at its end is
    /// dropped.
    /// Momentum is a precision form only: here it sends nothing.
    private mutating func wheel(_ motion: ScrollMotion, at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        if motion.phase == .momentum || motion.phase == .momentumEnded { return [] }
        if motion.phase == .began { pulseResidue = .zero }
        let delta = PrecisionScrollWire.sanitized(motion.pulses)
        pulseResidue.x += delta.x; pulseResidue.y += delta.y
        var bytes: [UInt8] = []
        for (value, positive, negative) in [(pulseResidue.x, UInt8(32), UInt8(64)), (pulseResidue.y, 8, 16)] {
            let whole = Int(value)
            let count = min(abs(whole), Self.maximumPulses)
            droppedPulses += abs(whole) - count
            wheelPulses += count
            let mask = whole > 0 ? positive : negative
            let pulse = RFB.pointer(x: position.x, y: position.y, buttons: buttons | mask)
                + RFB.pointer(x: position.x, y: position.y, buttons: buttons)
            for _ in 0..<count { bytes += pulse }
        }
        pulseResidue = CGPoint(x: pulseResidue.x - pulseResidue.x.rounded(.towardZero),
                               y: pulseResidue.y - pulseResidue.y.rounded(.towardZero))
        if motion.phase == .ended || motion.phase == .cancelled { pulseResidue = .zero }
        return bytes
    }
}

extension RFB {
    static func key(_ keysym: UInt32, down: Bool) -> [UInt8] {
        var w = ByteWriter(); w.u8(4); w.u8(down ? 1 : 0); w.u16(0); w.u32(keysym)
        return w.bytes
    }
}

// Apple cursor-tracker side effects require the encrypted event wrapper
// (message 0x10), even inside sealed control records.
// Convert the ledger's standard RFB L/M/R mask to Apple's L/R/M once here.
enum AppleInputWire {
    /// The largest click count an event's flags can declare (bits 1–3).
    static let maximumClicks: UInt8 = 7

    /// A pointer event that declares how many clicks its press makes, as the
    /// ledger hands it to `wrap`: 0x10, click count, RFB button mask, x, y.
    /// Standard RFB has no click count, so this form exists only before wrapping.
    static func pointer(x: UInt16, y: UInt16, buttons: UInt8, clicks: UInt8) -> [UInt8] {
        var w = ByteWriter(); w.u8(0x10); w.u8(clicks); w.u8(buttons); w.u16(x); w.u16(y)
        return w.bytes
    }

    static func wrap(_ bytes: [UInt8], key: [UInt8]) throws -> [UInt8] {
        var r = ByteReader(bytes), out: [UInt8] = []
        while r.remaining > 0 {
            let type = try r.u8()
            switch type {
            case 5, 0x10:
                // Flags bit 0 declares a click count, carried in bits 1–3 and
                // capped at their range. An undeclared event leaves the count to
                // the host, which may join a press at an unmoved position to the
                // click before it, whatever the time between them.
                var clicks: UInt8 = 0
                if type == 0x10 { clicks = try min(r.u8(), Self.maximumClicks) }
                let mask = try r.u8(), x = try r.u16(), y = try r.u16()
                let appleMask = (mask & 0xf9) | ((mask & 2) << 1) | ((mask & 4) >> 1)
                var w = ByteWriter(); w.zeros(10); w.u8(0xff); w.u8(appleMask); w.u16(x); w.u16(y)
                out += [0x10, clicks > 0 ? 1 | clicks << 1 : 0] + (try Crypto.aesECBEncryptBlock(key: key, block: w.bytes))
            case 4: out += [4] + (try r.take(7))
            case 0x17:
                // Precision events travel unchanged inside the sealed record.
                let pad = try r.u8(), length = try r.u16()
                out += [0x17, pad, UInt8(length >> 8), UInt8(length & 0xff)] + (try r.take(Int(length)))
            default: throw WireError.invalid("input event type")
            }
        }
        return out
    }
}

extension ScrollMotion {
    /// Upper bound of this event's bytes before the Apple wrapper: a cancelled
    /// and a new precision step, or every wheel pulse it can carry.
    var queuedByteBound: Int {
        let pulses = PrecisionScrollWire.sanitized(self.pulses)
        let count = [pulses.x, pulses.y].map { min(InputState.maximumPulses, Int(abs($0)) + 1) }.reduce(0, +)
        return max(2 * PrecisionScrollWire.stepByteCount, 12 * count)
    }
}

// Queued input remains an event: only the serialized drain may encode it and
// mutate dispatched state. An untagged release is also an empty-send barrier.
enum ControlWrite {
    case message([UInt8])
    case input(RemoteInput, epoch: UInt64)
    case release
    /// An accessory payload: sealed only while `token` is
    /// still current, validated by the drain immediately before sealing.
    case accessory([UInt8], AccessoryToken)

    var queuedByteCount: Int {
        switch self {
        case .message(let bytes), .accessory(let bytes, _): bytes.count
        case .input(.scroll(_, let motion), _): motion.queuedByteBound
        case .input: 8
        case .release: 0 // no payload allocated until the drain sees current state
        }
    }

    func seal(records: RecordLayer, input: inout InputState) throws -> [UInt8]? {
        let bytes: [UInt8]
        let wrapsInput: Bool
        switch self {
        case .message(let message), .accessory(let message, _): bytes = message; wrapsInput = false
        case .input(let event, let epoch): bytes = input.encode(event, epoch: epoch); wrapsInput = true
        case .release: bytes = input.release(); wrapsInput = true
        }
        guard !bytes.isEmpty else { return nil }
        let payload = wrapsInput ? try AppleInputWire.wrap(bytes, key: records.wrapKey) : bytes
        return try records.seal(payload)
    }
}
