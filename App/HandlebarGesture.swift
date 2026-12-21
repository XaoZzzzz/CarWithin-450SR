import Foundation

/// Only used by the opt-in volume gesture. There is deliberately no transport,
/// call or audio routing command in its output vocabulary.
struct HandlebarGesture {
    enum Track: Equatable { case previous, next }
    private var generation: UInt64 = 0
    private var lastTime: TimeInterval?
    private var up = false
    private var count = 0
    private var pending: UInt64?
    private var blockedUntil: TimeInterval = 0

    mutating func cancel(at now: TimeInterval, cooldown: TimeInterval = 0.8) {
        generation &+= 1
        lastTime = nil
        count = 0
        pending = nil
        blockedUntil = max(blockedUntil, now + cooldown)
    }

    /// Three separate, regular 1/16 changes in one direction. A combined
    /// volume jump is ambiguous, so prefer to miss it over skipping a track.
    mutating func step(from old: Float, to new: Float, at now: TimeInterval) -> UInt64? {
        guard now >= blockedUntil else { return nil }
        let delta = new - old
        guard abs(delta) >= 0.005 else { return nil }
        guard (0.035...0.09).contains(abs(delta)) else {
            cancel(at: now)
            return nil
        }
        let gap = lastTime.map { now - $0 }
        if let gap, gap < 0.06 {
            cancel(at: now)
            return nil
        }
        if gap == nil || (gap ?? 0) > 0.32 || up != (delta > 0) {
            cancel(at: now, cooldown: 0)
        }
        lastTime = now
        up = delta > 0
        count += 1
        guard count == 3 else { return nil }
        pending = generation
        return generation
    }

    mutating func confirm(_ token: UInt64, at now: TimeInterval, upIsPrevious: Bool) -> Track? {
        guard pending == token, let lastTime else { return nil }
        pending = nil
        guard now >= lastTime, now - lastTime < 0.6 else { return nil }
        return up == upIsPrevious ? .previous : .next
    }
}
