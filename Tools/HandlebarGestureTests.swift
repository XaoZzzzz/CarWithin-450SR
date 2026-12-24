import Foundation

@main
enum HandlebarGestureTests {
    typealias Gesture = HandlebarGesture

    static func sequence(_ deltas: [Int], gap: Double = 0.17, reversed: Bool = false) -> [Gesture.Track] {
        var gesture = Gesture()
        var value: Float = 0.5
        var tracks: [Gesture.Track] = []
        for (index, delta) in deltas.enumerated() {
            let time = Double(index) * gap
            let next = value + Float(delta) / 16
            if let token = gesture.step(from: value, to: next, at: time) {
                if let track = gesture.confirm(token, at: time + 0.25, upIsPrevious: reversed) {
                    tracks.append(track)
                }
                precondition(gesture.confirm(token, at: time + 0.26, upIsPrevious: reversed) == nil)
            }
            value = next
        }
        return tracks
    }

    static func hold(_ g: inout Gesture, at start: Double) -> UInt64 {
        precondition(g.step(from: 0.5, to: 0.5625, at: start) == nil)
        precondition(g.step(from: 0.5625, to: 0.625, at: start + 0.17) == nil)
        return g.step(from: 0.625, to: 0.6875, at: start + 0.34)!
    }

    static func main() {
        precondition(sequence([1]) == [])
        precondition(sequence([1, 1]) == [])
        precondition(sequence([1, -1, 1, -1]) == [])
        precondition(sequence([1, 1, 1], gap: 0.5) == [])
        precondition(sequence([1, 1, 1], gap: 0.01) == [])
        precondition(sequence([5]) == [])
        precondition(sequence([1, 1, 4]) == [])
        precondition(sequence([1, 1, 1, 1, 1, 1, 1]) == [.next])
        precondition(sequence([-1, -1, -1]) == [.previous])
        precondition(sequence([1, 1, 1], reversed: true) == [.previous])
        precondition(sequence([-1, -1, -1], reversed: true) == [.next])

        var g = Gesture()
        let cancelled = hold(&g, at: 1)
        g.cancel(at: 1.4) // call, output change, interruption, disable, stop
        precondition(g.confirm(cancelled, at: 1.59, upIsPrevious: false) == nil)
        precondition(g.step(from: 0.5, to: 0.5625, at: 1.7) == nil)
        let active = hold(&g, at: 3)
        precondition(g.step(from: 0.6875, to: 0.75, at: 3.51) == nil)
        precondition(g.confirm(cancelled, at: 3.58, upIsPrevious: false) == nil)
        precondition(g.confirm(active, at: 3.59, upIsPrevious: false) == .next)
        let expired = hold(&g, at: 5)
        precondition(g.confirm(expired, at: 7, upIsPrevious: false) == nil)
        let opposite = hold(&g, at: 8)
        precondition(g.step(from: 0.6875, to: 0.625, at: 8.51) == nil)
        precondition(g.confirm(opposite, at: 8.59, upIsPrevious: false) == nil)
        typealias Route = HandlebarAudioPolicy
        precondition(Route.shouldRedirect(outputNames: ["CFMOTO-450"], isStereo: true, inCall: false))
        precondition(Route.shouldRedirect(outputNames: [" cfmoto "], isStereo: true, inCall: false))
        precondition(!Route.shouldRedirect(outputNames: ["VIMOTO V9S"], isStereo: true, inCall: false))
        precondition(!Route.shouldRedirect(outputNames: ["CFMOTO"], isStereo: false, inCall: false))
        precondition(!Route.shouldRedirect(outputNames: ["CFMOTO"], isStereo: true, inCall: true))
        precondition(!Route.shouldRedirect(outputNames: ["CFMOTO", "V9S"], isStereo: true, inCall: false))
        precondition(!Route.shouldRedirect(outputNames: [], isStereo: true, inCall: false))
        var link = DashboardConnectionPolicy()
        func ready(_ foreground: Bool = true, busy: Bool = false, wifi: Bool = true, enabled: Bool = true) -> Bool {
            link.canStart(foreground: foreground, busy: busy, wifiReady: wifi, enabled: enabled)
        }
        func sample(_ connected: Bool, _ time: Double, running: Bool = true, auto: Bool = true) -> Bool {
            link.shouldStop(connected: connected, running: running, autoStop: auto, at: time)
        }
        precondition(ready() && !ready(false) && !ready(busy: true) && !ready(wifi: false) && !ready(enabled: false))
        link.started()
        precondition(!sample(true, 0))
        // A return from sleep or a stale sample alone cannot terminate the session.
        precondition(!sample(false, 3600) && !sample(false, 3605.9))
        precondition(!sample(true, 3606) && !sample(false, 3607))
        precondition(sample(false, 3613))
        precondition(!sample(false, 3615, running: false) && ready())
        link.started()
        precondition(!sample(false, 3620) && !sample(false, 3627, auto: false))
        precondition(!sample(false, 3630) && !sample(true, 3631))
        link.manualStop()
        precondition(!ready() && !sample(true, 3700, running: false) && !ready())
        precondition(!sample(false, 3701, running: false))
        precondition(!sample(true, 3703, running: false) && !ready())
        precondition(!sample(false, 3705, running: false, auto: false))
        precondition(!sample(false, 3711, running: false, auto: false) && ready())
        link.manualStop()
        link.started()
        precondition(!link.manuallyStopped)

        var recovery = BackgroundAudioRecovery()
        precondition(!recovery.mayRecover(running: false, playing: false))
        precondition(!recovery.mayRecover(running: true, playing: true))
        recovery.beginInterruption()
        precondition(!recovery.mayRecover(running: true, playing: false))
        recovery.endInterruption()
        precondition(recovery.mayRecover(running: true, playing: false))
        print("Dashboard reconnect and audio interruption tests passed")
        print("Audio route tests passed")
        print("Handlebar gesture tests passed")
    }
}
