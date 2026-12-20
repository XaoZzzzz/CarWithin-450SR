// SPDX-License-Identifier: AGPL-3.0-or-later
// Playback decisions for one 450SR route recovery, serialized on the main queue.
// No AVFoundation dependency. See Tools/HandlebarRecoveryTests.swift.
struct HandlebarRecovery {
    private(set) var routeID: UInt64 = 0
    private(set) var intentID: UInt64 = 0
    private(set) var target: Bool?
    private var pending: (playing: Bool, at: Double)?
    private var retried = false

    mutating func stop() {
        routeID &+= 1
        intentID &+= 1
        pending = nil
        target = nil
        retried = false
    }

    // A real button press supersedes all old playback checks, even while
    // the route is still being restored. Do not abandon an active HFP switch.
    mutating func recordENT(playing: Bool, now: Double, duringRecovery: Bool) {
        intentID &+= 1
        target = duringRecovery ? playing : nil
        pending = duringRecovery ? nil : (playing, now)
    }

    mutating func begin(now: Double, stable: Bool?, current: Bool) {
        routeID &+= 1
        retried = false
        if let pending, now - pending.at < 2 {
            target = pending.playing
        } else {
            // iOS may deliver ENT directly to the player. Only preserve an
            // observed change. A route notification alone is not a toggle.
            target = stable.flatMap { $0 != current ? current : nil }
        }
        pending = nil
    }

    // Both the route observer and the post-A2DP check can see the same
    // bounce. They share a single retry, with no new playback inference.
    mutating func retry(route: UInt64) -> Bool {
        guard route == routeID, !retried else { return false }
        retried = true
        routeID &+= 1
        return true
    }

    mutating func correction(route: UInt64, intent: UInt64, playing: Bool) -> Bool? {
        guard route == routeID, intent == intentID,
              let target, target != playing else { return nil }
        // Consume before calling out. Even a synchronous echo cannot resend it.
        self.target = nil
        return target
    }
}
