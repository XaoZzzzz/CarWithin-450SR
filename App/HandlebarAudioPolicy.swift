import Foundation

/// A Bluetooth connection alone is not evidence that music has moved to the bike.
enum HandlebarAudioPolicy {
    static func isBike(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("CFMOTO")
    }

    static func shouldRedirect(outputNames: [String], isStereo: Bool, inCall: Bool) -> Bool {
        guard !inCall, isStereo, outputNames.count == 1, let name = outputNames.first else { return false }
        return isBike(name)
    }
}

/// Observes a voluntary ▲ ▼ ▲ ▼ trial. A matching sequence only establishes
/// that the volume signal is visible. It never generates media commands.
struct SinglePressTrial {
    static let duration: TimeInterval = 15
    enum Result: Equatable { case silent, ambiguous, alternating }
    private(set) var count = 0
    private var expected = true
    private var valid = true
    private var last: TimeInterval?

    mutating func record(from: Float, to: Float, at time: TimeInterval) {
        let delta = to - from
        guard abs(delta) >= 0.005 else { return }
        if let last, time - last < 0.5 { valid = false }
        if (delta > 0) != expected || abs(delta) > 0.1 { valid = false }
        expected.toggle()
        last = time
        count += 1
    }

    var result: Result {
        if count == 0 { return .silent }
        return valid && count == 4 ? .alternating : .ambiguous
    }
}
