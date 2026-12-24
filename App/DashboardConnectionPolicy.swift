import Foundation

/// Wi-Fi determines whether the same dashboard session is still present.
/// Switching the audio output back to a headset must not rearm a manual stop.
struct DashboardConnectionPolicy {
    private var missingSince: TimeInterval?
    private(set) var manuallyStopped = false

    mutating func manualStop() {
        manuallyStopped = true
        missingSince = nil
    }

    mutating func started() {
        manuallyStopped = false
        missingSince = nil
    }

    /// Use monotonic time. The first missing sample starts the grace period.
    /// A long pause between a healthy sample and a missing one is not an outage.
    mutating func shouldStop(connected: Bool, running: Bool, autoStop: Bool, at now: TimeInterval) -> Bool {
        guard !connected, manuallyStopped || (running && autoStop) else {
            missingSince = nil
            return false
        }
        guard let start = missingSince else {
            missingSince = now
            return false
        }
        guard now - start >= 6 else { return false }
        missingSince = nil
        manuallyStopped = false
        return running && autoStop
    }

    func canStart(foreground: Bool, busy: Bool, wifiReady: Bool, enabled: Bool) -> Bool {
        foreground && !busy && !manuallyStopped && wifiReady && enabled
    }
}

/// A watchdog tick or route change during a call must not reactivate audio.
/// The next interruption end, media reset or fresh start reopens recovery.
struct BackgroundAudioRecovery {
    private(set) var interrupted = false
    mutating func beginInterruption() { interrupted = true }
    mutating func endInterruption() { interrupted = false }
    func mayRecover(running: Bool, playing: Bool) -> Bool {
        running && !interrupted && !playing
    }
}
