// SPDX-License-Identifier: AGPL-3.0-or-later
// Playback decisions for one 450SR route recovery, serialized on the main queue.
// No AVFoundation dependency. See Tools/HandlebarRecoveryTests.swift.
struct HandlebarRecovery {
    private(set) var routeID: UInt64 = 0
    private(set) var intentID: UInt64 = 0
    private(set) var target: Bool?
    private var pending: (playing: Bool, at: Double)?
    private(set) var watch: BikePauseWatch?
    private var retried = false

    mutating func stop() {
        routeID &+= 1
        intentID &+= 1
        pending = nil
        target = nil
        watch = nil
        retried = false
    }

    // A real button press supersedes all old playback checks, even while
    // the route is still being restored. Do not abandon an active HFP switch.
    mutating func recordENT(playing: Bool, now: Double, duringRecovery: Bool) {
        intentID &+= 1
        if watch != nil {
            watch = playing ? nil : BikePauseWatch(now: now, mayPause: false)
        }
        target = duringRecovery ? playing : nil
        pending = duringRecovery ? nil : (playing, now)
    }

    // Only a fresh headset -> CFMOTO takeover can suggest a missed ENT.
    // An explicit command always wins, including a play from a paused player.
    mutating func begin(now: Double, stable: Bool?, current: Bool, bikeENT: Bool = false) {
        routeID &+= 1
        retried = false
        watch = nil
        if let pending, now - pending.at < 2 {
            target = pending.playing
            if !pending.playing {
                // The bridge has already sent this pause.
                watch = BikePauseWatch(now: now, mayPause: false)
            }
        } else if bikeENT && (stable == true || !current) {
            target = stable == true ? false : nil
            watch = BikePauseWatch(now: now, mayPause: stable == true)
        } else {
            target = stable.flatMap { $0 != current ? current : nil }
        }
        pending = nil
    }

    mutating func deferSilentRetry(now: Double) {
        watch = BikePauseWatch(now: now, mayPause: false)
    }

    mutating func observe(now: Double, playing: Bool) -> BikePauseWatch.Action {
        let action = watch?.sample(now: now, playing: playing) ?? .wait
        switch action {
        case .resume:
            target = true
            watch = nil
        case .restoreOnly:
            target = nil
            watch = nil
        case .paused:
            target = false
        case .wait, .pauseOnce:
            break
        }
        return action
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

// A pause can reach the music player without ever reaching MPRemoteCommandCenter
// in this app. Observe it before starting HFP, which can itself restart playback.
struct BikePauseWatch {
    enum Action: Equatable {
        case wait, pauseOnce, paused, resume, restoreOnly
    }

    private let startedAt: Double
    private var mayPause: Bool
    private var stoppedSince: Double?
    private var playingSince: Double?
    private(set) var paused = false

    init(now: Double, mayPause: Bool) {
        startedAt = now
        self.mayPause = mayPause
    }

    mutating func sample(now: Double, playing: Bool) -> Action {
        if paused {
            guard playing else { playingSince = nil; return .wait }
            guard let since = playingSince else { playingSince = now; return .wait }
            return now - since >= 0.25 ? .resume : .wait
        }
        if !playing {
            guard let since = stoppedSince else { stoppedSince = now; return .wait }
            guard now - since >= 0.25 else { return .wait }
            paused = true
            return .paused
        }
        stoppedSince = nil
        // Never issue a late pause if the app was suspended during the decision.
        if now - startedAt >= 2.0 { return .restoreOnly }
        if mayPause && now - startedAt >= 0.5 {
            mayPause = false
            return .pauseOnce
        }
        return .wait
    }
}
