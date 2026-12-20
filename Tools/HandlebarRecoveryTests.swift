// SPDX-License-Identifier: AGPL-3.0-or-later
// swiftc App/HandlebarRecovery.swift Tools/HandlebarRecoveryTests.swift -o /tmp/ent && /tmp/ent
@main
struct HandlebarRecoveryTests {
    static func main() {
        var state = HandlebarRecovery()
        // One correction across every observation, even if the player never responds.
        for playing in [true, false] {
            state.recordENT(playing: playing, now: 1, duringRecovery: false)
            state.begin(now: 1.1, stable: playing, current: !playing)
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
        print("HandlebarRecovery tests passed")
    }
}
