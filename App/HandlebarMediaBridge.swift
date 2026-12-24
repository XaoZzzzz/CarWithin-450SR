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
            bridge.outputID = bridge.routeID
            bridge.gesture.cancel(at: bridge.now)
            bridge.onEvent?(AudioRouteSnapshot.change(note, session: bridge.session))
        }
        observe(AVAudioSession.interruptionNotification) { bridge, note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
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
