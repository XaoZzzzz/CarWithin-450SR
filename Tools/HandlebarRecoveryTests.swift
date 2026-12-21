// SPDX-License-Identifier: AGPL-3.0-or-later
// swiftc App/HandlebarRecovery.swift Tools/HandlebarRecoveryTests.swift -o /tmp/ent && /tmp/ent
@main
struct HandlebarRecoveryTests {
    static func main() {
        var state = HandlebarRecovery()
        // One correction across every observation, even if the player never responds.
        for playing in [true, false] {
            state.begin(now: 1.1, stable: !playing, current: playing)
            let route = state.routeID
            let intent = state.intentID
            precondition(state.correction(route: route, intent: intent, playing: playing) == nil)
            let sent = (0..<4).compactMap { _ in
                state.correction(route: route, intent: intent, playing: !playing)
            }
            precondition(sent == [playing])
        }
        // No fresh command and no observed transition: restore only the route.
        state.begin(now: 4, stable: false, current: false)
        precondition(state.target == nil)
        state.begin(now: 5, stable: nil, current: true)
        precondition(state.target == nil)
        state.begin(now: 6, stable: true, current: false)
        precondition(state.target == false)
        let first = state.routeID
        let previous = state.intentID
        state.recordENT(playing: true, now: 6.2, duringRecovery: true)
        precondition(state.correction(route: first, intent: previous, playing: false) == nil)
        precondition(state.retry(route: first))
        precondition(!state.retry(route: first))
        let second = state.routeID
        precondition(!state.retry(route: second))
        let latest = state.intentID
        precondition(state.correction(route: first, intent: latest, playing: false) == nil)
        precondition(state.correction(route: second, intent: latest, playing: false) == true)
        // Expired presses, stop/restart and a fresh key after recovery.
        state.recordENT(playing: true, now: 10, duringRecovery: false)
        state.begin(now: 12, stable: nil, current: false)
        precondition(state.target == nil)
        state.recordENT(playing: false, now: 13, duringRecovery: true)
        let oldRoute = state.routeID
        let oldIntent = state.intentID
        state.stop()
        precondition(!state.retry(route: oldRoute))
        state.begin(now: 13.1, stable: true, current: false)
        precondition(state.correction(route: oldRoute, intent: oldIntent, playing: true) == nil)
        let currentRoute = state.routeID
        let currentIntent = state.intentID
        state.recordENT(playing: true, now: 14, duringRecovery: false)
        precondition(state.correction(route: currentRoute, intent: currentIntent, playing: true) == nil)
        // run-49: two independent attempts starting with music on the headset.
        // The first has stale "playing" samples, the second a delayed system pause.
        for delayedPause in [false, true] {
            state.stop()
            state.begin(now: 20, stable: true, current: true, bikeENT: true)
            precondition(state.watch != nil)
            precondition(state.observe(now: 20.25, playing: true) == .wait)
            let firstAction = state.observe(now: 20.5, playing: !delayedPause)
            precondition(firstAction == (delayedPause ? .wait : .pauseOnce))
            let next = state.observe(now: 20.75, playing: false)
            precondition(next == (delayedPause ? .paused : .wait))
            if !delayedPause {
                precondition(state.observe(now: 21, playing: false) == .paused)
            }
            precondition(state.observe(now: 30, playing: false) == .wait)
            precondition(state.observe(now: 31, playing: true) == .wait)
            precondition(state.observe(now: 31.25, playing: false) == .wait)
            precondition(state.observe(now: 32, playing: true) == .wait)
            precondition(state.observe(now: 32.25, playing: true) == .resume)
            precondition(state.watch == nil && state.target == true)
        }

        // No duplicate pause for an explicit command. A new press wins.
        state.recordENT(playing: false, now: 39.8, duringRecovery: false)
        state.begin(now: 40, stable: true, current: true, bikeENT: true)
        precondition(state.observe(now: 40.75, playing: true) == .wait)
        state.recordENT(playing: true, now: 41, duringRecovery: true)
        precondition(state.watch == nil && state.target == true)

        // No inferred pause on unrelated routes or when the old reading was absent.
        state.begin(now: 42, stable: true, current: true)
        precondition(state.watch == nil && state.target == nil)
        state.begin(now: 43, stable: nil, current: true, bikeENT: true)
        precondition(state.watch == nil)
        state.begin(now: 44, stable: false, current: true, bikeENT: true)
        precondition(state.watch == nil && state.target == true)

        // No response to pause: fail open to route recovery, never send it twice.
        state.begin(now: 45, stable: true, current: true, bikeENT: true)
        precondition(state.observe(now: 45.5, playing: true) == .pauseOnce)
        precondition(state.observe(now: 46.5, playing: true) == .wait)
        precondition(state.observe(now: 47, playing: true) == .restoreOnly)
        precondition(state.watch == nil && state.target == nil)

        // A silent bounce must not immediately trigger HFP. Stop invalidates the watch.
        state.deferSilentRetry(now: 50)
        precondition(state.observe(now: 50.25, playing: false) == .wait)
        precondition(state.observe(now: 50.5, playing: false) == .paused)
        state.stop()
        precondition(state.observe(now: 52, playing: true) == .wait && state.watch == nil)
        print("HandlebarRecovery tests passed")
    }
}
