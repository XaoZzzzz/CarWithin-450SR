import AVFoundation
import CallKit
import Foundation

/// Runs on the main queue. Native mode only reads audio state. In particular
/// no remote command targets, volume writes, audio session changes or periodic sampling.
final class HandlebarMediaBridge: NSObject, CXCallObserverDelegate {
    static let shared = HandlebarMediaBridge()
    private override init() {}

    // New key on purpose. Never opt a 0.4.x installation into synthetic keys.
    var assisted: Bool {
        get { UserDefaults.standard.bool(forKey: "handlebarAssistV5") }
        set { UserDefaults.standard.set(newValue, forKey: "handlebarAssistV5") }
    }
    var upIsPrevious: Bool {
        get { UserDefaults.standard.bool(forKey: "handlebarSwapped") }
        set { UserDefaults.standard.set(newValue, forKey: "handlebarSwapped") }
    }
    var onEvent: ((String) -> Void)?
    var onTrack: ((HandlebarGesture.Track) -> Void)?

    private var running = false
    private var epoch: UInt64 = 0
    private var tokens: [NSObjectProtocol] = []
    private var volume: NSKeyValueObservation?
    private var calls: CXCallObserver?
    private var interrupted = false
    private var gesture = HandlebarGesture()
    private var outputID = [String]()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var session: AVAudioSession { AVAudioSession.sharedInstance() }
    private var routeID: [String] {
        session.currentRoute.outputs.map { $0.uid + "/" + $0.portType.rawValue }
    }

    private var trial: SinglePressTrial?
    private var trialToken: UUID?
    private var trialVolume: NSKeyValueObservation?
    private var trialOutput = [String]()
    var onTrialStatus: ((String) -> Void)?

    private var hasNonBikeStereo: Bool {
        let ports = session.currentRoute.outputs
        guard ports.count == 1, let port = ports.first else { return false }
        return port.portType == .bluetoothA2DP && !HandlebarAudioPolicy.isBike(port.portName)
    }

    func startTrial() {
        guard trial == nil else { return }
        guard running, !assisted, !interrupted, hasNonBikeStereo else {
            onTrialStatus?(CWL("请先开始投屏、关闭辅助切歌并选回蓝牙耳机。"))
            return
        }
        let token = UUID()
        trialToken = token
        trialOutput = routeID
        trial = SinglePressTrial()
        trialVolume = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let old = change.oldValue, let new = change.newValue else { return }
            let time = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self, self.trialToken == token else { return }
                guard self.routeID == self.trialOutput else { self.cancelTrial(); return }
                self.trial?.record(from: old, to: new, at: time)
            }
        }
        let prompt = CWL("15 秒内依次短按 ▲ ▼ ▲ ▼，每次间隔 2 秒。不要操作其他音量键。")
        onTrialStatus?(prompt)
        onEvent?("[检测] " + prompt)
        DispatchQueue.main.asyncAfter(deadline: .now() + SinglePressTrial.duration) { [weak self] in
            guard let self, self.trialToken == token, let trial = self.trial else { return }
            guard self.routeID == self.trialOutput, self.hasNonBikeStereo else { self.cancelTrial(); return }
            let message: String
            switch trial.result {
            case .silent: message = CWL("未观察到手机音量变化，保留原生长按切歌。")
            case .alternating: message = CWL("检测到四次匹配的音量变化，尚不能确定按键来源。")
            case .ambiguous: message = CWL("音量变化与测试顺序不符，无法确认单击信号。")
            }
            self.endTrial(message)
        }
    }

    private func cancelTrial() {
        if trial != nil { endTrial(CWL("输出或会话发生变化，本次检测已取消。")) }
    }

    private func endTrial(_ message: String) {
        trialToken = nil
        trialVolume?.invalidate()
        trialVolume = nil
        trial = nil
        trialOutput.removeAll()
        onTrialStatus?(message)
        onEvent?("[检测] " + message)
    }

    func refreshIfRunning() {
        guard running else { return }
        stop()
        start()
    }

    func start() {
        guard !running else { return }
        running = true
        let current = epoch
        outputID = routeID
        gesture.cancel(at: now)
        onEvent?(assisted ? "[App] 辅助长按切歌已开启" : "[App] 系统原生模式，无按键转发")
        onEvent?("[iOS] " + AudioRouteSnapshot.describe(session.currentRoute))
        observe(AVAudioSession.routeChangeNotification) { bridge, note in
            bridge.cancelTrial()
            bridge.outputID = bridge.routeID
            bridge.gesture.cancel(at: bridge.now)
            bridge.onEvent?(AudioRouteSnapshot.change(note, session: bridge.session))
        }
        observe(AVAudioSession.interruptionNotification) { bridge, note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            bridge.cancelTrial()
            bridge.interrupted = raw == AVAudioSession.InterruptionType.began.rawValue
            bridge.gesture.cancel(at: bridge.now)
            bridge.onEvent?(bridge.interrupted ? "[iOS] 音频中断开始" : "[iOS] 音频中断结束")
        }
        guard assisted else { return }

        let observer = CXCallObserver()
        observer.setDelegate(self, queue: .main)
        calls = observer
        // Best-effort veto only. Availability of this legacy notification
        // varies by iOS version. Its absence never proves a handlebar press.
        observe(Notification.Name("AVSystemController_AudioVolumeChangedNotification")) { bridge, note in
            let key = "AVSystemController_AudioVolumeChangeReasonNotificationParameter"
            if let reason = note.userInfo?[key] as? String,
               reason.localizedCaseInsensitiveContains("ExplicitVolumeButton") {
                bridge.gesture.cancel(at: bridge.now)
            }
        }
        volume = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let old = change.oldValue, let new = change.newValue else { return }
            let at = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self, self.epoch == current, self.canAssist else { return }
                self.volumeStep(old, new, at: at, epoch: current)
            }
        }
    }

    private func observe(_ name: Notification.Name, action: @escaping (HandlebarMediaBridge, Notification) -> Void) {
        let current = epoch
        tokens.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            guard let self, self.epoch == current, self.running else { return }
            action(self, note)
        })
    }

    func stop() {
        guard running else { return }
        cancelTrial()
        running = false
        epoch &+= 1
        volume?.invalidate()
        volume = nil
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens.removeAll()
        calls?.setDelegate(nil, queue: nil)
        calls = nil
        gesture.cancel(at: now)
        interrupted = false
        onEvent?("[App] 已停止车把监测")
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard callObserver === calls else { return }
        gesture.cancel(at: now)
    }

    private var canAssist: Bool {
        guard running, assisted, !interrupted, let calls,
              !calls.calls.contains(where: { !$0.hasEnded }),
              !outputID.isEmpty, outputID == routeID,
              !session.currentRoute.outputs.contains(where: { $0.portType == .bluetoothHFP }) else {
            gesture.cancel(at: now)
            return false
        }
        return true
    }

    private func volumeStep(_ old: Float, _ new: Float, at time: TimeInterval, epoch current: UInt64) {
        guard let token = gesture.step(from: old, to: new, at: time) else { return }
        onEvent?("[推测] 连续音量变化，等待确认辅助切歌")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.epoch == current, self.canAssist else { return }
            let now = self.now
            let reversed = self.upIsPrevious
            guard let track = self.gesture.confirm(token, at: now, upIsPrevious: reversed) else { return }
            self.onEvent?(track == .previous ? "[App] 请求上一曲" : "[App] 请求下一曲")
            self.onTrack?(track)
        }
    }
}
