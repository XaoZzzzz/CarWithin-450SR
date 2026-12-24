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
