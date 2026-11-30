// Vicinia — speed-dependent gain for the pointer motion of a touch Trackpad stroke.
// SPDX-License-Identifier: MIT
import CoreGraphics
import Foundation

/// How far a touch Trackpad stroke moves the pointer for the finger's own
/// speed, in view points per second. Slow, precise movement keeps the exact
/// finger-to-pointer mapping (unity gain); faster movement is scaled up
/// smoothly to a bounded ceiling, so a quick stroke crosses the desktop with
/// less finger travel. The gain depends only on speed in view space, so it is
/// the same for every display profile and local zoom. It is stateless: each
/// displacement is scaled by its own speed, so motion is never delayed,
/// predicted or continued after the finger slows, turns or stops.
enum PointerAcceleration {
    /// At or below this speed (view points per second) the gain is exactly 1.
    static let unitySpeed: CGFloat = 150
    /// At or above this speed (view points per second) the gain is `maximumGain`.
    static let fullSpeed: CGFloat = 1500
    /// The ceiling of the gain.
    static let maximumGain: CGFloat = 3

    /// 1 up to `unitySpeed`, then a smoothstep to `maximumGain` at `fullSpeed`:
    /// continuous, with a continuous slope, never decreasing, and bounded by
    /// 1 and `maximumGain`. A speed that is not finite gives 1.
    static func gain(forSpeed speed: CGFloat) -> CGFloat {
        guard speed.isFinite, speed > unitySpeed else { return 1 }
        let u = min(1, (speed - unitySpeed) / (fullSpeed - unitySpeed))
        return 1 + (maximumGain - 1) * u * u * (3 - 2 * u)
    }

    /// `delta`, the finger's displacement over `interval` seconds, scaled by
    /// the gain of that speed. Without a positive, finite interval the
    /// displacement is returned unchanged.
    static func scaled(_ delta: CGPoint, over interval: TimeInterval) -> CGPoint {
        guard interval > 0, interval.isFinite else { return delta }
        let gain = gain(forSpeed: hypot(delta.x, delta.y) / CGFloat(interval))
        return CGPoint(x: delta.x * gain, y: delta.y * gain)
    }
}
