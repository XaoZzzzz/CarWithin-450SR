import AVFoundation

/// Passive observations only. A route change is not evidence of a key press.
/// Show device names in the UI, omit names and UIDs from dedicated diagnostics.
enum AudioRouteSnapshot {
    static func describe(_ route: AVAudioSessionRouteDescription?) -> String {
        guard let route, !route.outputs.isEmpty else { return "—" }
        return route.outputs.map { port in
            switch port.portType {
            case .bluetoothA2DP: return "A2DP"
            case .bluetoothHFP: return "HFP"
            case .bluetoothLE: return "Bluetooth LE"
            default: return port.portType.rawValue
            }
        }.joined(separator: " + ")
    }

    static func change(_ note: Notification, session: AVAudioSession) -> String {
        let old = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let code = reason.map { String($0) } ?? "?"
        let new = session.currentRoute
        let same = old?.outputs.map(\.uid) == new.outputs.map(\.uid)
        let device = old == nil ? "原设备未知" : (same ? "同一输出" : "输出变化")
        return "[iOS] \(describe(old)) → \(describe(new)) · \(device) · reason=\(code) · \(session.category.rawValue)"
    }
}
