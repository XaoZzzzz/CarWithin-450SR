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
        var trial = SinglePressTrial()
        precondition(trial.result == .silent)
        for i in 0..<4 {
            trial.record(from: 0.5, to: i % 2 == 0 ? 0.5625 : 0.4375, at: Double(i * 2))
        }
        precondition(trial.result == .alternating)
        trial.record(from: 0.5, to: 0.5625, at: 9)
        precondition(trial.result == .ambiguous)
        var holdTrial = SinglePressTrial()
        var jumpTrial = SinglePressTrial()
        for i in 0..<4 {
            holdTrial.record(from: 0.5, to: i % 2 == 0 ? 0.5625 : 0.4375, at: Double(i) * 0.17)
            jumpTrial.record(from: 0.5, to: i % 2 == 0 ? 0.95 : 0.2, at: Double(i))
        }
        precondition(holdTrial.result == .ambiguous && jumpTrial.result == .ambiguous)
        print("Audio route and single press tests passed")
        print("Handlebar gesture tests passed")
    }
}
