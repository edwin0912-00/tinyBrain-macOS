import Foundation

/// Detects isolated acceleration impulses; the value is acceleration in g, not physical force.
public struct ChassisTapDetector {
    public let requiredTaps: Int
    public let thresholdG: Double
    public private(set) var lastImpulseG = 0.0

    private var baseline: SIMD3<Double>?
    private var firstTapAt: TimeInterval?
    private var lastTapAt: TimeInterval?
    private var cooldownUntil: TimeInterval = 0
    private let doubleWindow: TimeInterval = 0.42
    private let refractory: TimeInterval = 0.13

    public init(requiredTaps: Int, thresholdG: Double) {
        self.requiredTaps = requiredTaps == 1 ? 1 : 2
        self.thresholdG = min(0.45, max(0.06, thresholdG))
    }

    /// Feed decoded AppleSPU acceleration values, using a monotonic timestamp in seconds.
    @discardableResult public mutating func sample(x: Double, y: Double, z: Double, at time: TimeInterval) -> Bool {
        let point = SIMD3(x, y, z)
        guard let baseline else {
            self.baseline = point
            return false
        }
        let difference = point - baseline
        lastImpulseG = sqrt(difference.x * difference.x + difference.y * difference.y + difference.z * difference.z)
        self.baseline = baseline + difference * 0.02
        guard lastImpulseG >= thresholdG, time >= cooldownUntil else { return false }
        guard lastTapAt.map({ time - $0 >= refractory }) ?? true else { return false }
        lastTapAt = time

        if requiredTaps == 1 {
            if firstTapAt == nil { firstTapAt = time }
            return false
        }
        if let first = firstTapAt, time - first <= doubleWindow {
            firstTapAt = nil
            cooldownUntil = time + 0.65
            return true
        }
        firstTapAt = time
        return false
    }

    /// Call from a timer so a single tap can complete when the sensor becomes quiet.
    @discardableResult public mutating func advance(to time: TimeInterval) -> Bool {
        guard let first = firstTapAt, time - first >= doubleWindow else { return false }
        firstTapAt = nil
        guard requiredTaps == 1 else { return false }
        cooldownUntil = time + 0.55
        return true
    }
}
