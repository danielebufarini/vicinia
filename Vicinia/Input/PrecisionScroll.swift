// Vicinia — continuous scrolling: the host's declared client messages, scroll
// gesture phases and the HPSS precision scroll wire form.
// SPDX-License-Identifier: MIT
import Foundation

/// Client messages the host declares it accepts for this connection.
///
/// macOS Screen Sharing may prefix the ServerInit name with an extension: two
/// zero bytes, a big-endian u32 of server flags, then a 16-byte bitmap with one
/// bit per client message type, most significant bit first (type `t` is bit
/// `0x80 >> (t % 8)` of byte `t / 8`). A desktop name is text and never starts
/// with two zero bytes; a prefix too short to hold the bitmap is not an
/// extension. Either way nothing is assumed accepted.
struct HostCommands: Equatable, Sendable {
    static let precisionScroll: UInt8 = 0x17
    let flags: UInt32
    let accepted: [UInt8]

    init?(serverName name: [UInt8]) {
        guard name.count >= 22, name[0] == 0, name[1] == 0 else { return nil }
        flags = name[2..<6].reduce(0) { $0 << 8 | UInt32($1) }
        accepted = Array(name[6..<22])
    }

    func accepts(_ type: UInt8) -> Bool {
        let index = Int(type) / 8
        return index < accepted.count && accepted[index] & (0x80 >> (type % 8)) != 0
    }

    var summary: String {
        "flags=0x\(String(flags, radix: 16)) accepted=\(accepted.hex) precisionScroll=\(accepts(Self.precisionScroll))"
    }
}

/// Where one scroll callback sits in its gesture. A discrete wheel has no
/// gesture on the Mac; its phases only delimit its pulse accumulator. After a
/// continuous gesture ends normally, `momentum` steps carry its inertia until
/// `momentumEnded`.
enum ScrollPhase: Sendable, Equatable {
    case began, changed, ended, cancelled, momentum, momentumEnded
}

/// One scroll callback, in the two units the wire can need: remote logical
/// points (the precision form; derived through the shared viewport transform,
/// so zoom and the remote display scale apply as they do to positions) and
/// view points (the wheel-pulse form, one pulse per point as before).
/// Ends carry no displacement.
struct ScrollMotion: Sendable, Equatable {
    var points: CGPoint
    var pulses: CGPoint
    var phase: ScrollPhase
    /// Touch or trackpad. A discrete mouse wheel always uses wheel pulses.
    var continuous: Bool
}

/// HPSS client message 0x17: `u8 0x17, u8 0, u16 length` of what follows,
/// then `u16 version, u16 subtype` and the body; big-endian throughout. One
/// precision step is a scroll-wheel event (subtype 11) followed by a
/// gesture-scroll event (subtype 8) with the same phase, both positioned at the
/// pointer's wire coordinates. A momentum step is a scroll-wheel event alone,
/// with no scroll phase and a momentum phase.
enum PrecisionScrollWire {
    /// Displacement per axis and per event is bounded here, far beyond any
    /// gesture, so every derived field below stays inside its integer range.
    static let maximumPoints: CGFloat = 100_000
    /// Conventional macOS points per scroll line.
    static let pointsPerLine: CGFloat = 10
    static let stepByteCount = 58 + 36

    /// Non-finite displacement is no displacement; finite values are bounded.
    static func sanitized(_ p: CGPoint) -> CGPoint {
        func axis(_ v: CGFloat) -> CGFloat { v.isFinite ? min(maximumPoints, max(-maximumPoints, v)) : 0 }
        return CGPoint(x: axis(p.x), y: axis(p.y))
    }

    /// CGScrollPhase values; momentum has none.
    static func phaseValue(_ phase: ScrollPhase) -> UInt32 {
        switch phase {
        case .began: 1
        case .changed: 2
        case .ended: 4
        case .cancelled: 8
        case .momentum, .momentumEnded: 0
        }
    }

    /// CGMomentumScrollPhase values.
    enum MomentumPhase: UInt32 { case began = 1, changed = 2, ended = 3 }

    /// Continuous scroll-wheel event. For x, y and z: whole lines (i16), the
    /// same lines in 16.16 fixed point (i32), whole points (i32); then the
    /// scroll phase, the momentum phase, a zero click count and the
    /// continuous flag (2); then the position. `points` must be sanitized whole
    /// values, so lines and points describe the same displacement.
    static func scrollWheel(points: CGPoint, phase: ScrollPhase, at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        scrollWheel(points: points, phase: phaseValue(phase), momentum: 0, at: position)
    }

    static func scrollWheel(points: CGPoint, momentum: MomentumPhase, at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        scrollWheel(points: points, phase: 0, momentum: momentum.rawValue, at: position)
    }

    private static func scrollWheel(points: CGPoint, phase: UInt32, momentum: UInt32,
                                    at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        var w = ByteWriter(capacity: 58)
        let lines = [points.x, points.y].map { $0 / pointsPerLine }
        for l in lines { w.u16(UInt16(bitPattern: Int16(l.rounded()))) }
        w.u16(0)
        for l in lines { w.i32(Int32((l * 65_536).rounded())) }
        w.i32(0)
        for p in [points.x, points.y] { w.i32(Int32(p)) }
        w.i32(0)
        w.u32(phase); w.u32(momentum); w.u32(0); w.u32(2)
        w.u16(position.x); w.u16(position.y)
        return message(subtype: 11, w.bytes)
    }

    /// Gesture-scroll event: the exact displacement as float32 (x, y), two
    /// zero words, the phase, one zero word; then the position.
    static func gestureScroll(_ delta: CGPoint, phase: ScrollPhase, at position: (x: UInt16, y: UInt16)) -> [UInt8] {
        var w = ByteWriter(capacity: 36)
        w.f32(Float(delta.x)); w.f32(Float(delta.y)); w.u32(0); w.u32(0)
        w.u32(phaseValue(phase)); w.u32(0)
        w.u16(position.x); w.u16(position.y)
        return message(subtype: 8, w.bytes)
    }

    private static func message(subtype: UInt16, _ body: [UInt8]) -> [UInt8] {
        var w = ByteWriter(capacity: 8 + body.count)
        w.u8(0x17); w.u8(0); w.u16(UInt16(4 + body.count)); w.u16(1); w.u16(subtype); w.append(body)
        return w.bytes
    }
}
