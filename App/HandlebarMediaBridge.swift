// SPDX-License-Identifier: AGPL-3.0-or-later
// SPDX-FileCopyrightText: CarWithin-450SR 二次开发
//
// 车把按键桥（HandlebarMediaBridge）
//
// 450SR 车把的上/下键在投屏状态下经车机蓝牙以 AVRCP 绝对音量命令送达 iPhone
// （每按一下系统音量变化 1 步，共 16 步）。iOS 不向第三方 App 开放「拦截音量键」的 API，
// 只能观察 AVAudioSession.outputVolume 的变化。本模块：
//   1. KVO 观察音量步进 → 判定短按/长按（实测车把按住时步进间隔可能大于 0.3 秒，
//      因此判定不依赖「步进是否连续」，而看窗口内的步进次数与总时长）：
//      单次步进（0.5 秒内无后续步进）→ CarPlay HID 媒体键切歌，并把音量复位；
//      0.5 秒内累计 ≥3 次步进视为「按住」：松手后音量保持（有意微调，不切歌不复位）；
//      按住且从首次步进起累计 ≥2 秒 → 音量调整模式，音量真实变化，松手 0.6 秒后结束；
//   2. 来电响铃或通话中按下按键 → CarPlay HID 电话 hookSwitch（接听/挂断）；
//   3. 短按确认后把音量一次性复位到按键前的值；复位引发的音量回调按「期望值」精确忽略，
//      不再使用时间静默窗（避免吞掉紧接着的下一次按键）；
//   4. ENT 键：AVRCP 播放/暂停命令由系统直接交给正在播放的音乐 App 处理，
//      本 App 的 MPRemoteCommandCenter 注册收不到，命令层无法拦截。若本 App 恰好是
//      正在播放的 App（罕见）则吞掉并改发 CarPlay HID 媒体键；
//   5. 车机抢占声音通道的自动恢复：监听路由变化，当输出被切到车机蓝牙——
//      原输出是扬声器则自动 override 回扬声器；原输出是蓝牙耳机则提示到控制中心
//      选回（iOS 无公开 API 可指定某个蓝牙设备输出）。10 秒内不反复抢，避免与
//      用户手动切换打架。

import AVFoundation
import MediaPlayer
import CallKit
import UserNotifications

final class HandlebarMediaBridge: NSObject {

    static let shared = HandlebarMediaBridge()

    private static let enabledKey = "handlebarEnabled"
    private static let swappedKey = "handlebarSwapped"
    private static let restoreKey = "handlebarRestoreVolume"
    private static let blockEntKey = "handlebarBlockEnt"
    private static let routeRestoreKey = "handlebarRouteRestore"
    /// 实验开关：用「音量步进」反推车把按键（默认关）。
    ///
    /// iOS 只把车机的 AVRCP 传输键（长按切歌）交给 Now Playing App，音量步进是一个
    /// 无法区分来源的信号（手机键 / 耳机键 / 车把键都是「音量变了 1 步」）。早期版本
    /// 默认开启，导致手机和耳机音量键被误判成切歌。现在默认关闭，只做记录与诊断；
    /// 只有在确认车机不发精确按键、且愿意接受误判时才手动打开。
    private static let volumeGestureKey = "handlebarVolumeGesture"

    /// 单次按键判定窗：最后一步进之后静默多久才算松手（需大于车把按住时的步进间隔）。
    private static let singleTapWindow: TimeInterval = 0.5
    /// 按住判定：窗口内累计多少次步进后视为按住（≥3 避免把一次按键的多次回调误判）。
    private static let holdStepCount = 3
    /// 长按阈值：从首次步进起累计多久后转入音量调整模式。
    private static let longPressThreshold: TimeInterval = 2.0
    /// 长按结束后静默多久退出音量调整模式。
    private static let longPressEndWindow: TimeInterval = 0.6
    /// 抢占后等待多久再恢复（给系统路由稳定时间；0.8 秒内声音会从车机漏出来，尽量缩短）。
    private static let routeRestoreDelay: TimeInterval = 0.4

    private var observation: NSKeyValueObservation?
    private var lastVolume: Float = AVAudioSession.sharedInstance().outputVolume
    // 私有通知（本 App 为 sideload 自装、不上架，可用非公开 API）：能区分「手机实体音量键」
    // 与远程（AVRCP：车把经车机 / 耳机本地键）音量变化。手机键的 reason 含 ExplicitVolumeButton。
    private static let systemVolumeChangedNotification = Notification.Name("AVSystemController_AudioVolumeChangedNotification")
    private static let systemVolumeReasonKey = "AVSystemController_AudioVolumeChangeReasonNotificationParameter"
    private var volumeReasonObserver: NSObjectProtocol?
    private var lastVolumeFromExplicitButton = (yes: false, at: TimeInterval(0))
    /// 待确认的音量复位：回调值命中期望值就当作复位本身，不当作按键。
    private var pendingRestore: (value: Float, deadline: TimeInterval)?
    private var volumeView: MPVolumeView?
    private var callObserver: CXCallObserver?
    private var incomingCall = false
    private var onGoingCall = false

    // 短按/长按状态机
    private var windowStart: TimeInterval = 0
    private var baseVolume: Float = 0
    private var stepCount = 0
    private var holdPending = false
    private var lastStepUp = false
    private var volumeAdjusting = false
    private var pendingTap: DispatchWorkItem?

    // ENT（AVRCP 播放/暂停）转发
    private var entHandlers: [Any] = []

    // 车机抢占声音通道的自动恢复
    private var routeObserver: NSObjectProtocol?
    private var lastRouteRestoreAt: TimeInterval = 0
    /// 最近一次非车机输出，作为旧路由为空时的兜底恢复目标。
    private var lastNonBikeOutput: (portType: AVAudioSession.Port, portName: String)?

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.enabledKey) }
    }
    /// true = 上键是上一曲；false（默认）= 上键是下一曲。
    var swapsDirection: Bool {
        get { UserDefaults.standard.bool(forKey: Self.swappedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.swappedKey) }
    }
    var restoresVolume: Bool {
        get { UserDefaults.standard.object(forKey: Self.restoreKey) == nil ? true : UserDefaults.standard.bool(forKey: Self.restoreKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.restoreKey) }
    }
    var forwardsEntKey: Bool {
        get { UserDefaults.standard.object(forKey: Self.blockEntKey) == nil ? true : UserDefaults.standard.bool(forKey: Self.blockEntKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.blockEntKey) }
    }
    /// 声音通道被车机抢占后自动恢复（扬声器可自动切回；蓝牙耳机只能提示）。
    var restoresRoute: Bool {
        get { UserDefaults.standard.object(forKey: Self.routeRestoreKey) == nil ? true : UserDefaults.standard.bool(forKey: Self.routeRestoreKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.routeRestoreKey) }
    }
    /// 实验：用音量步进反推车把按键（默认关，见 volumeGestureKey 注释）。
    var volumeGestureEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.volumeGestureKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.volumeGestureKey) }
    }

    /// 按键事件的回调（用于日志与 UI 提示）。
    var onEvent: ((String) -> Void)?
    /// 命令回调：由 UI 层注入，转发给 NativeReceiver.press(.next/.previous/.hookSwitch)。
    var onCommand: ((CarPlayControl) -> Void)?
    /// 媒体键回调：ENT 播放/暂停经 CarPlay HID 精确下发（play/pause/playPause）。
    var onMediaKey: ((CarPlayInfo.MediaKey) -> Void)?

    private override init() {}

    // MARK: - 启停（投屏运行期间启用）

    func start() {
        // 音量切歌 / 通话检测依赖 isEnabled；路由自动恢复独立于它——
        // 只要有 restoresRoute 开关就装监听（v0.2.4 及之前绑死在 isEnabled 上，
        // 车把切歌没开时抢占通道的自动恢复完全失效）。
        if isEnabled {
            if observation == nil {
                lastVolume = AVAudioSession.sharedInstance().outputVolume
                observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                    guard let self, let new = change.newValue else { return }
                    DispatchQueue.main.async { self.volumeChanged(from: self.lastVolume, to: new) }
                }
                installVolumeReasonObserver()
                let observer = CXCallObserver()
                observer.setDelegate(self, queue: .main)
                callObserver = observer
                if forwardsEntKey { installEntForward() }
                log("车把按键桥已启用（诊断模式：只记录音量步进与 Now Playing，不介入按键判定）")
            }
        }
        if restoresRoute { installRouteWatch() }
        // 抢占提醒通知：启动时预请求权限，避免第一次抢占时才弹授权框。
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        UNUserNotificationCenter.current().delegate = self
    }

    /// 记录最近一次音量变化的来源 reason（私有通知）。
    private func installVolumeReasonObserver() {
        guard volumeReasonObserver == nil else { return }
        volumeReasonObserver = NotificationCenter.default.addObserver(
            forName: Self.systemVolumeChangedNotification, object: nil, queue: nil
        ) { [weak self] note in
            let reason = (note.userInfo?[Self.systemVolumeReasonKey] as? String) ?? ""
            DispatchQueue.main.async {
                self?.lastVolumeFromExplicitButton = (reason.localizedCaseInsensitiveContains("ExplicitVolumeButton"),
                                                       ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    func stop() {
        observation?.invalidate()
        observation = nil
        if let volumeReasonObserver { NotificationCenter.default.removeObserver(volumeReasonObserver) }
        volumeReasonObserver = nil
        callObserver = nil
        incomingCall = false
        onGoingCall = false
        pendingTap?.cancel()
        pendingTap = nil
        volumeAdjusting = false
        holdPending = false
        windowStart = 0
        removeEntForward()
        removeRouteWatch()
        if isEnabled { log("车把按键桥已停用") }
    }

    // MARK: - 音量步进 → 短按/长按

    /// iOS 系统音量步长（1/16）。
    private static let stepSize: Float = 0.0625

    /// 蓝牙名称过滤，与自动启动的「蓝牙名称包含」共用同一个设置；留空匹配任意蓝牙。
    private var bikeAudioFilter: String {
        let name = UserDefaults.standard.string(forKey: "autoStartBluetoothName") ?? "CFMOTO"
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func bikeAudioName(in outputs: [AVAudioSessionPortDescription]) -> String? {
        let filter = bikeAudioFilter
        for port in outputs {
            switch port.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
                if filter.isEmpty || port.portName.localizedCaseInsensitiveContains(filter) {
                    return port.portName
                }
            default:
                continue
            }
        }
        return nil
    }

    private func volumeChanged(from old: Float, to new: Float) {
        defer { lastVolume = new }
        let now = ProcessInfo.processInfo.systemUptime
        // 音量复位引发的回调：值命中期望值就当作复位本身，不当作按键。
        if let restore = pendingRestore {
            if now >= restore.deadline {
                pendingRestore = nil
            } else if abs(new - restore.value) < 0.005 {
                pendingRestore = nil
                return
            }
        }
        let delta = new - old
        guard abs(delta) >= Self.stepSize / 2 else { return }

        // 诊断（始终记录，不改行为）：把每一次音量变化连同「系统有没有自己切歌」写进日志。
        // 这一步是为了回答一个关键问题——投屏状态下，车把长按发出的 AVRCP 传输键
        // 到底有没有被 iOS 交给正在放歌的音乐 App。Now Playing 的标题变了就说明交给了。
        let steps = max(1, Int((abs(delta) / Self.stepSize).rounded()))
        NowPlayingProbe.shared.noteVolumeStep(
            up: delta > 0,
            steps: steps,
            route: Self.outputSummary(),
            gestureEnabled: volumeGestureEnabled,
            onEvent: onEvent
        )

        // 默认只诊断、不干预：音量步进交给系统按原车逻辑处理（短按调音量）。
        // 只有手动打开「实验：音量推断车把按键」才走下面的状态机。
        guard volumeGestureEnabled else { return }

        // 实验模式的来源过滤：手机实体音量键（私有通知 reason 含 ExplicitVolumeButton）
        // 与蓝牙耳机本地音量键（当前输出是非车机蓝牙）都不是车把按键——忽略并清理手势状态。
        let recentButton = lastVolumeFromExplicitButton.yes
            && ProcessInfo.processInfo.systemUptime - lastVolumeFromExplicitButton.at < 1.0
        if recentButton || isHeadphoneOutput() {
            windowStart = 0; holdPending = false; volumeAdjusting = false
            pendingTap?.cancel(); pendingTap = nil
            return
        }

        let isUp = delta > 0
        lastStepUp = isUp

        if incomingCall || onGoingCall {
            pendingTap?.cancel(); pendingTap = nil
            volumeAdjusting = false
            onCommand?(.hookSwitch)
            onEvent?("车把「\(isUp ? "上" : "下")」键 → \(incomingCall ? "接听来电" : "挂断通话")")
            return
        }

        // 步进序列开始：记录窗口起点与音量基准。
        if windowStart == 0 {
            windowStart = now
            baseVolume = old
            stepCount = 0
            holdPending = false
        }
        stepCount += 1
        let elapsed = now - windowStart
        Log.i("Handlebar", "音量步进 #\(stepCount)（\(isUp ? "+" : "-")1，窗口 \(String(format: "%.2f", elapsed))s）")
        if !holdPending && stepCount >= Self.holdStepCount {
            holdPending = true
            onEvent?("车把按住（窗口内第 \(stepCount) 次步进）")
        }

        if holdPending && !volumeAdjusting && elapsed >= Self.longPressThreshold {
            // 长按确认：转入音量调整模式，停止复位，音量开始真实变化。
            volumeAdjusting = true
            pendingTap?.cancel(); pendingTap = nil
            onEvent?("车把长按 → 音量调整模式（松手结束）")
        }

        pendingTap?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.windowEnded() }
        pendingTap = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (volumeAdjusting ? Self.longPressEndWindow : Self.singleTapWindow), execute: item)
    }

    /// 判定窗结束：按窗口内容决定切歌、保持音量还是结束音量调整。
    private func windowEnded() {
        pendingTap = nil
        if volumeAdjusting {
            volumeAdjusting = false
            windowStart = 0
            holdPending = false
            onEvent?("音量调整结束")
            return
        }
        if holdPending {
            // 多次步进但未到长按阈值：当作有意微调音量——保持现状，不切歌、不复位。
            let elapsed = ProcessInfo.processInfo.systemUptime - windowStart
            windowStart = 0
            holdPending = false
            onEvent?(CWL("车把多步进（{1} 步 / {2} 秒）→ 保持音量", [String(stepCount), String(format: "%.1f", elapsed)]))
            return
        }
        fireSingleTap(isUp: lastStepUp)
    }

    /// 短按确认：切歌一次，并把音量复位到按键前的值。
    private func fireSingleTap(isUp: Bool) {
        windowStart = 0
        holdPending = false
        let isNext = isUp != swapsDirection
        onEvent?("车把「\(isUp ? "上" : "下")」键 → \(isNext ? CWL("下一曲") : CWL("上一曲"))")
        onCommand?(isNext ? .next : .previous)
        if restoresVolume {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.restoreVolume(to: self?.baseVolume ?? 0) }
        }
    }

    // MARK: - ENT（AVRCP 播放/暂停）→ CarPlay 转发

    /// 注意：ENT 的 AVRCP 命令实际由系统交给正在播放的音乐 App，本注册通常收不到
    /// （仅当本 App 自己是正在播放的 App 时才会触发）。真正的通道抢占防护见路由监听。
    private func installEntForward() {
        let center = MPRemoteCommandCenter.shared()
        entHandlers = [
            center.playCommand.addTarget { [weak self] _ in
                self?.forwardEnt(.play, name: CWL("播放")); return .success
            },
            center.pauseCommand.addTarget { [weak self] _ in
                self?.forwardEnt(.pause, name: CWL("暂停")); return .success
            },
            center.togglePlayPauseCommand.addTarget { [weak self] _ in
                self?.forwardEnt(.playPause, name: CWL("播放/暂停")); return .success
            }
        ]
    }

    private func forwardEnt(_ key: CarPlayInfo.MediaKey, name: String) {
        onEvent?(CWL("车机 ENT 键 → CarPlay {1}（不动音频路由）", [name]))
        onMediaKey?(key)
    }

    private func removeEntForward() {
        guard !entHandlers.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(entHandlers[0])
        center.pauseCommand.removeTarget(entHandlers[1])
        center.togglePlayPauseCommand.removeTarget(entHandlers[2])
        entHandlers = []
    }

    // MARK: - 车机抢占声音通道 → 自动恢复

    /// 车机蓝牙收到播放命令（ENT）时，iOS 会把音频路由切到车机蓝牙。
    /// 命令层拦不住，只能在路由变化后恢复：扬声器可自动 override 回去；
    /// 蓝牙耳机没有公开 API 可以指定，只能提示用户到控制中心选回。
    private func installRouteWatch() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            self?.routeChanged(note)
        }
    }

    private func removeRouteWatch() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
    }

    private func routeChanged(_ note: Notification) {
        let session = AVAudioSession.sharedInstance()
        // 关键：旧路由的键是 PreviousRoute，不是 OldRoute。用错键会取到空数组，
        // 导致下面的恢复分支永远走不到（v0.2.3 及之前的行为）。
        let oldOutputs = (note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)?.outputs ?? []
        let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reasonName = reasonRaw.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }.map { Self.reasonName($0) } ?? "?"
        let currentIsBike = bikeAudioName(in: session.currentRoute.outputs) != nil
        let oldHadBike = bikeAudioName(in: oldOutputs) != nil
        let oldDesc = oldOutputs.map { $0.portName }.joined(separator: "、")
        // 记录最近一次「非车机」输出，供旧路由信息缺失时兜底。
        if !currentIsBike, let primary = session.currentRoute.outputs.first {
            lastNonBikeOutput = (primary.portType, primary.portName)
        }

        // 诊断：每次输出被切到车机蓝牙都留痕（含 reason 与旧输出）。
        guard currentIsBike, !oldHadBike else { return }
        onEvent?(CWL("路由变化 → 车机蓝牙（原因 {1}，原输出 {2}）", [reasonName, oldDesc]))
        guard restoresRoute else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 10 秒内不反复抢：如果这是用户自己的选择，不要和用户打架。
        // 注意：ENT 抢占在 iOS 上也报 newDeviceAvailable(1)，不能再按 reason 过滤。
        guard now - lastRouteRestoreAt > 10 else { return }
        lastRouteRestoreAt = now

        let oldPrimary = oldOutputs.first
        switch oldPrimary?.portType {
        case .builtInSpeaker:
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.routeRestoreDelay) { [weak self] in
                guard let self, self.restoresRoute else { return }
                guard self.bikeAudioName(in: AVAudioSession.sharedInstance().currentRoute.outputs) != nil else { return }
                try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
                self.onEvent?(CWL("车机抢占声音通道 → 已恢复扬声器输出"))
            }
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            onEvent?(CWL("车机抢占了声音通道（原输出：{1}），正在尝试自动切回", [oldPrimary?.portName ?? "?"]))
            tryRestoreBluetooth(deviceName: oldPrimary?.portName ?? "")
        default:
            // 旧输出仍为空（少数 iOS 版本不填）：用最近记录的非车机输出兜底。
            if let fallback = lastNonBikeOutput {
                switch fallback.portType {
                case .builtInSpeaker:
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.routeRestoreDelay) { [weak self] in
                        guard let self, self.restoresRoute else { return }
                        guard self.bikeAudioName(in: AVAudioSession.sharedInstance().currentRoute.outputs) != nil else { return }
                        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
                        self.onEvent?(CWL("车机抢占声音通道 → 已恢复扬声器输出"))
                    }
                case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
                    onEvent?(CWL("车机抢占了声音通道（原输出：{1}），正在尝试自动切回", [fallback.portName]))
                    tryRestoreBluetooth(deviceName: fallback.portName)
                default:
                    break
                }
            }
        }
    }

    /// 当前输出的一句话描述（诊断日志用）。
    private static func outputSummary() -> String {
        guard let primary = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return "无输出" }
        return "\(primary.portName)/\(primary.portType.rawValue)"
    }

    /// 当前输出是否为蓝牙耳机（蓝牙输出但不是车机）。
    private func isHeadphoneOutput() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard let primary = outputs.first else { return false }
        switch primary.portType {
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            return bikeAudioName(in: outputs) == nil
        default:
            return false
        }
    }

    /// iOS 没有公开 API 可以指定某个蓝牙设备作为输出。尽力而为的招：
    /// 等车机的 ENT（play）命令结束（1.5 秒）后短暂失活再重新激活本 App 的音频会话，
    /// 失败再等 3 秒重试一次。v0.2.7 实测立即（0.4 秒）重激活无效——iOS 会选「最近活跃」
    /// 的车机蓝牙；避开命令活跃期后有概率回到耳机。无论成败都会发出系统通知提醒选回。
    private func tryRestoreBluetooth(deviceName: String) {
        notifyBikeTakeover(deviceName: deviceName)
        attemptBluetoothReactivate(retry: true)
    }

    private func attemptBluetoothReactivate(retry: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.restoresRoute else { return }
            let session = AVAudioSession.sharedInstance()
            // 已经不在车机上（手动切回或抢占短暂），无需处理。
            guard self.bikeAudioName(in: session.currentRoute.outputs) != nil else { return }
            try? session.overrideOutputAudioPort(.none)
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                try? session.setActive(true)
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
                let names = outputs.map { $0.portName }.joined(separator: "、")
                if self.bikeAudioName(in: outputs) != nil {
                    self.onEvent?(CWL("自动切回未成功（当前输出 {1}）", [names]))
                    if retry {
                        self.onEvent?(CWL("3 秒后将再次尝试自动切回"))
                        self.attemptBluetoothReactivate(retry: false)
                    } else {
                        self.onEvent?(CWL("自动切回未成功，请从控制中心选回耳机"))
                    }
                } else {
                    self.onEvent?(CWL("已自动切回输出：{1}", [names]))
                }
            }
        }
    }

    // MARK: - 抢占提醒通知

    /// 车机抢占耳机时发本地通知：骑行中盯仪表，横幅 + 提示音（从车机响出来）是最可靠的提醒。
    private func notifyBikeTakeover(deviceName: String) {
        let content = UNMutableNotificationContent()
        content.title = CWL("声音通道被车机抢占")
        content.body = CWL("请从控制中心把声音选回 {1}", [deviceName.isEmpty ? CWL("耳机") : deviceName])
        content.sound = .default
        let request = UNNotificationRequest(identifier: "bike-takeover.\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private static func reasonName(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .unknown: return "unknown(0)"
        case .newDeviceAvailable: return "newDeviceAvailable(1)"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable(2)"
        case .categoryChange: return "categoryChange(3)"
        case .override: return "override(4)"
        case .wakeFromSleep: return "wakeFromSleep(5)"
        case .routeConfigurationChange: return "routeConfigurationChange(7)"
        default: return "raw(\(reason.rawValue))"
        }
    }

    // MARK: - 音量复位（MPVolumeView 滑块方式）

    private func restoreVolume(to target: Float) {
        pendingRestore = (value: target, deadline: ProcessInfo.processInfo.systemUptime + 1.0)
        let view = ensureVolumeView()
        guard let slider = view.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.value = target
    }

    private func ensureVolumeView() -> MPVolumeView {
        if let volumeView { return volumeView }
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.isHidden = true
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow })
            .first {
            window.addSubview(view)
        }
        volumeView = view
        return view
    }

    private func log(_ message: String) {
        onEvent?(message)
        Log.i("Handlebar", message)
    }
}

extension HandlebarMediaBridge: CXCallObserverDelegate {
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        if call.isOutgoing {
            onGoingCall = call.hasConnected && !call.hasEnded
        } else {
            if call.hasEnded { incomingCall = false; onGoingCall = false }
            else if call.hasConnected { incomingCall = false; onGoingCall = true }
            else { incomingCall = true }
        }
    }
}

extension HandlebarMediaBridge: UNUserNotificationCenterDelegate {
    /// App 在前台时也显示抢占提醒横幅。
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

// MARK: - Now Playing 诊断（只读）

/// 查询系统当前 Now Playing 的标题，用来回答一个关键问题：
/// 投屏状态下按车把长按，AVRCP 传输键到底有没有被 iOS 交给正在放歌的音乐 App？
/// 按键前记一次标题，1.2 秒后再记一次——变了就是系统自己切了歌，没变就是被 CarPlay 吞了。
/// 用私有 MediaRemote（本 App 为 sideload 自装、不上架）；查询失败只写一行日志，不影响任何功能。
final class NowPlayingProbe {

    static let shared = NowPlayingProbe()

    private typealias GetInfoFn = @convention(c) (DispatchQueue, @escaping ([String: Any]) -> Void) -> Void
    private let getInfo: GetInfoFn?

    private init() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(path, RTLD_NOW),
              let symbol = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else {
            getInfo = nil
            return
        }
        getInfo = unsafeBitCast(symbol, to: GetInfoFn.self)
    }

    private func snapshot(_ completion: @escaping (String) -> Void) {
        guard let getInfo else { completion("MediaRemote 不可用"); return }
        getInfo(DispatchQueue.main) { info in
            let title = (info["kMRMediaRemoteNowPlayingInfoTitle"] as? String) ?? ""
            let artist = (info["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
            guard !title.isEmpty else { completion("（无）"); return }
            completion(artist.isEmpty ? title : "\(artist) - \(title)")
        }
    }

    func noteVolumeStep(up: Bool, steps: Int, route: String,
                        gestureEnabled: Bool, onEvent: ((String) -> Void)?) {
        snapshot { before in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self.snapshot { after in
                    let usable = before != "（无）" && before != "MediaRemote 不可用"
                    let changed = usable && before != after
                    let verdict = changed ? "系统已自己切歌" : "系统未切歌"
                    let text = "音量步进 \(up ? "＋" : "－")\(steps)｜输出 \(route)｜音量手势\(gestureEnabled ? "开" : "关")｜按键前 Now Playing：\(before)｜1.2 秒后：\(after)｜\(verdict)"
                    onEvent?(text)
                    Log.i("Handlebar", text)
                }
            }
        }
    }
}
