import AVFoundation
import AppIntents
import CallKit

/// Passive observations only. A route change is not evidence of a key press.
/// Show device names in the UI, omit names and UIDs from dedicated diagnostics.
enum AudioRouteSnapshot {
    static func describe(_ route: AVAudioSessionRouteDescription?) -> String {
        guard let route, !route.outputs.isEmpty else { return "—" }
        return route.outputs.map { port in
            switch port.portType {
            case .bluetoothA2DP: return HandlebarAudioPolicy.isBike(port.portName) ? "CFMOTO A2DP" : "A2DP"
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

#if os(iOS) && !targetEnvironment(macCatalyst)
/// A read-only predicate for a personal Bluetooth automation. The user picks
/// the destination in Shortcuts. Do not activate the app's audio session here.
struct CheckCFMotoAudioIntent: AppIntent {
    static var title: LocalizedStringResource = "当前音频是否输出到春风车机"
    static var description = IntentDescription("检查当前是否仅由 CFMOTO 蓝牙立体声输出。通话中或输出不匹配时返回否。此操作不检查播放进度，也不修改输出。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let calls = CXCallObserver()
        let bike = HandlebarAudioPolicy.shouldRedirect(
            outputNames: outputs.map(\.portName),
            isStereo: outputs.first?.portType == .bluetoothA2DP,
            inCall: calls.calls.contains { !$0.hasEnded })
        return .result(value: bike)
    }
}
#endif
