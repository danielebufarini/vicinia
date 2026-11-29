// Vicinia — the gesture side of continuous scrolling: release velocity,
// inertia after release, and telling a two-finger scroll from a pinch.
// SPDX-License-Identifier: MIT
import Foundation

/// Release velocity of a scroll gesture, from its displacement over the last
/// moments before release. Fingers held still before lifting have none.
struct ScrollVelocity {
    /// Motion older than this before release does not count.
    static let window: TimeInterval = 0.08
    /// No motion for this long before release means the fingers had stopped.
    static let stillness: TimeInterval = 0.05

    private var samples: [(time: TimeInterval, delta: CGPoint)] = []

    mutating func add(_ delta: CGPoint, at time: TimeInterval) {
        samples.removeAll { $0.time < time - Self.window }
        samples.append((time, delta))
    }

    /// View points per second: the motion after the window's first sample
    /// over the time it took.
    func velocity(at release: TimeInterval) -> CGPoint {
        let recent = samples.filter { $0.time >= release - Self.window }
        guard let first = recent.first, let last = recent.last,
              release - last.time <= Self.stillness, last.time > first.time else { return .zero }
        let moved = recent.dropFirst().reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.delta.x, y: $0.y + $1.delta.y) }
        let span = CGFloat(last.time - first.time)
        return CGPoint(x: moved.x / span, y: moved.y / span)
    }
}

/// Inertia after a flick: the content keeps the release velocity and slows
/// exponentially, so it travels at most velocity × `timeConstant` in total.
/// Units are view points; the displacement goes through the same viewport
/// conversion as the fingers' own.
struct ScrollMomentum {
    /// Slower releases stop where the fingers left the content.
    static let startSpeed: CGFloat = 150
    /// Below this the motion is over.
    static let stopSpeed: CGFloat = 10
    static let maximumSpeed: CGFloat = 6000
    /// UIKit's normal deceleration rate, 0.998 per millisecond.
    static let timeConstant: TimeInterval = -0.001 / log(0.998)
    /// A late frame moves the content by at most this much time, never by the backlog.
    static let maximumStep: TimeInterval = 0.05
    /// A flick this soon after interrupting momentum in the same direction adds
    /// that momentum's velocity, so repeated flicks build up speed.
    static let repeatWindow: TimeInterval = 0.4

    private(set) var velocity: CGPoint
    private var time: TimeInterval

    /// No momentum below `startSpeed`. `carried` is the velocity of momentum
    /// that the new touch interrupted, if any; only a same-direction flick keeps it.
    init?(release: CGPoint, carrying carried: CGPoint = .zero, at time: TimeInterval) {
        guard release.x.isFinite, release.y.isFinite, hypot(release.x, release.y) >= Self.startSpeed else { return nil }
        var v = release
        if carried.x.isFinite, carried.y.isFinite, release.x * carried.x + release.y * carried.y > 0 {
            v = CGPoint(x: v.x + carried.x, y: v.y + carried.y)
        }
        let scale = min(1, Self.maximumSpeed / hypot(v.x, v.y))
        velocity = CGPoint(x: v.x * scale, y: v.y * scale)
        self.time = time
    }

    var isFinished: Bool { hypot(velocity.x, velocity.y) < Self.stopSpeed }

    /// Displacement since the previous step.
    mutating func step(to now: TimeInterval) -> CGPoint {
        let elapsed = max(0, now - time)
        time = max(time, now)
        let travel = CGFloat(Self.timeConstant * (1 - exp(-min(elapsed, Self.maximumStep) / Self.timeConstant)))
        let step = CGPoint(x: velocity.x * travel, y: velocity.y * travel)
        let decay = CGFloat(exp(-elapsed / Self.timeConstant))
        velocity = CGPoint(x: velocity.x * decay, y: velocity.y * decay)
        return step
    }
}

/// Tells a two-finger scroll from a pinch by what each finger did since both
/// touched. Nothing is decided until the midpoint has travelled, or the
/// separation has changed, by `decisionDistance`.
///
/// A scroll moves both fingers the same way. The travel they share is how far
/// the slower finger went along the faster one's direction: none when one
/// finger is held still or the fingers move apart.
/// - It is a pinch when the separation changed by more than `zoomDominance`
///   times the shared travel, and by at least `minimumSpreadShare` of the
///   faster finger's travel.
/// - Otherwise it is a scroll, unless only the second condition fails, as for
///   one finger circling a still one; then nothing is decided yet.
///
/// Following each finger, rather than only the midpoint and separation, lets
/// a pinch with one finger held still read as a pinch even when the other
/// approaches at an angle or the still one rolls slightly. Two fingers that
/// travel together still scroll, even with one lagging by up to a third.
struct TwoFingerArbiter: Equatable {
    enum Decision { case scroll, zoom }
    /// View points.
    static let decisionDistance: CGFloat = 8
    static let zoomDominance: CGFloat = 2
    static let minimumSpreadShare: CGFloat = 1.0 / 3

    let a: CGPoint
    let b: CGPoint

    init(_ a: CGPoint, _ b: CGPoint) { self.a = a; self.b = b }

    func decide(_ a: CGPoint, _ b: CGPoint) -> Decision? {
        let da = CGPoint(x: a.x - self.a.x, y: a.y - self.a.y), db = CGPoint(x: b.x - self.b.x, y: b.y - self.b.y)
        let travel = hypot((da.x + db.x) / 2, (da.y + db.y) / 2)
        let spread = abs(hypot(a.x - b.x, a.y - b.y) - hypot(self.a.x - self.b.x, self.a.y - self.b.y))
        guard max(travel, spread) >= Self.decisionDistance else { return nil }
        let faster = max(hypot(da.x, da.y), hypot(db.x, db.y))
        let shared = max(0, da.x * db.x + da.y * db.y) / faster
        guard spread > shared * Self.zoomDominance else { return .scroll }
        return spread >= faster * Self.minimumSpreadShare ? .zoom : nil
    }
}
