// SPDX-License-Identifier: AGPL-3.0-or-later
// SPDX-FileCopyrightText: CarWithin-450SR 二次开发
//
// 车把按键桥（HandlebarMediaBridge）
//
// 450SR 车把的上/下键在投屏状态下由车机经蓝牙以 AVRCP 绝对音量下发，而不是
// 「上一曲/下一曲」命令——实测：短按只改变 1 步系统音量（0.0625），长按约每
// 0.17 秒改变 1 步（长按 1 秒 ≈ 6 步）。所以「长按切歌」只能在音量通道上重建：
//   1. 连续快速步进（相邻间隔 ≤0.32 秒）累计 ≥3 步 → 判定长按 → 发 CarPlay HID
//      媒体键切歌一次，并把长按期间被拉高的音量拨回原值；
//   2. 短按（1 步）与慢速连按一律不干预——按原样调音量，不复位、不切歌；
//   3. 手机实体音量键由系统私有通知（reason 含 ExplicitVolumeButton）识别并忽略；
//      耳机本地音量键无法与车把区分：短按不切歌，长按可能被当成车把长按；
//   4. 来电响铃或通话中按下按键 → CarPlay HID 电话 hookSwitch（接听/挂断）；
//   5. 车机抢占声音通道的自动恢复：监听路由变化，当输出被切到车机蓝牙——
//      原输出是扬声器则自动 override 回扬声器；原输出是蓝牙耳机则尝试重激活会话
//      切回，失败发系统通知提醒（iOS 无公开 API 可指定某个蓝牙设备输出）。
//   6. 诊断：每次音量步进后对比系统 Now Playing 标题，判断系统有没有自己切歌。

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
    /// 长按车把 ▲/▼ 切歌（默认开）。实测短按 = 1 步音量、长按 1 秒 ≈ 6 步，
    /// 因此用「连续快速步进」识别长按；短按和慢速连按一律当调音量，不干预。
    private static let longPressSkipKey = "handlebarLongPressSkip"
    /// 相邻步进的间隔上限：小于它才算「按住」的连续步进（实测长按约 0.17 秒一步）。
    private static let rapidStepGap: TimeInterval = 0.32
    /// 连续多少步算长按（短按只有 1 步）。
    private static let longPressSteps = 3

    /// 抢占后等待多久再恢复（给系统路由稳定时间；0.4 秒内声音会从车机漏出来，尽量缩短）。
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

    // 长按判定状态
    private var baseVolume: Float = 0
    private var lastStepUp = false
    private var rapidSteps = 0
    private var lastStepAt: TimeInterval = 0
    private var longPressFired = false
    private var pendingTap: DispatchWorkItem?
    /// 诊断节流：长按 1 秒有 6 步，没必要 6 条。
    private var lastDiagAt: TimeInterval = 0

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
    /// 长按车把 ▲/▼ 切歌（默认开，短按照旧调音量）。
    var longPressSkipEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.longPressSkipKey) == nil ? true : UserDefaults.standard.bool(forKey: Self.longPressSkipKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.longPressSkipKey) }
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
                log("车把按键桥已启用（长按 ▲/▼ 切歌 · 短按调音量 · 手机音量键已过滤）")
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
        rapidSteps = 0
        longPressFired = false
        lastStepAt = 0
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
        // 一次 KVO 回调可能只跳 1 步，也可能把连续几步合并成一次（v0.2.9 日志里长按
        // 就出现过单次 +6）。判定必须按「步数」累加，不能按回调次数，否则合并回调
        // 永远凑不够 3 次，长按切歌会失效。
        let steps = max(1, Int((abs(delta) / Self.stepSize).rounded()))

        // 诊断（只对短按采样）：记录音量变化 + 系统有没有自己切歌。回答的问题是——
        // 投屏状态下按车把，AVRCP 传输键到底有没有被 iOS 交给正在放歌的音乐 App。
        // 长按本来就走音量重建，无需再查 Now Playing，避免长按期间反复查询。
        if steps <= 1, now - lastDiagAt > 1.5 {
            lastDiagAt = now
            NowPlayingProbe.shared.noteVolumeStep(
                up: delta > 0,
                steps: steps,
                route: Self.outputSummary(),
                gestureEnabled: longPressSkipEnabled,
                onEvent: onEvent
            )
        }

        // 长按切歌。实测（v0.2.9 日志）：投屏状态下短按 = 1 步音量，长按 1 秒 = 6 步
        // （约每 0.17 秒 1 步）。车机不会为长按发 AVRCP 上一曲/下一曲，只发连续绝对音量，
        // 所以「长按切歌」只能在音量通道上重建，但方向必须反过来：
        //   短按 / 慢速连按 → 调音量（不干预，音量保留）
        //   连续快速 ≥3 步 → 切歌一次，并把长按期间拉高的音量拨回
        guard longPressSkipEnabled else { return }

        let isUp = delta > 0
        // 长按必然是同一方向连续；上下交替的快速连按应在下面重置序列，不判长按。
        let sameDirection = (lastStepUp == isUp)
        lastStepUp = isUp

        // 手机实体音量键（私有通知可识别）：完全忽略，且不打断正在进行的车把长按。
        if lastVolumeFromExplicitButton.yes,
           now - lastVolumeFromExplicitButton.at < 0.8 {
            return
        }

        if incomingCall || onGoingCall {
            pendingTap?.cancel(); pendingTap = nil
            rapidSteps = 0
            longPressFired = false
            onCommand?(.hookSwitch)
            onEvent?("车把「\(isUp ? "上" : "下")」键 → \(incomingCall ? "接听来电" : "挂断通话")")
            return
        }

        // 相邻步进间隔够短才算「按住」——快速连按（间隔通常 > 0.3 秒）不会被误判。
        // 注意这里累加的是「步数」而不是「回调次数」：iOS 可能把连续几步合并成一次回调。
        let gap = lastStepAt > 0 ? now - lastStepAt : .greatestFiniteMagnitude
        if lastStepAt > 0, gap <= Self.rapidStepGap, sameDirection {
            rapidSteps += steps
        } else {
            rapidSteps = steps
            baseVolume = old            // 新序列的音量基准 = 首步之前的值
            longPressFired = false
        }
        lastStepAt = now
        let gapText = gap.isFinite && gap < 60 ? String(format: "%.2f", gap) + "s" : "—"
        Log.i("Handlebar", "音量步进 \(isUp ? "＋" : "－")\(steps)｜累计 \(rapidSteps) 步｜间隔 \(gapText)")

        if rapidSteps >= Self.longPressSteps && !longPressFired {
            longPressFired = true
            fireLongPress(isUp: isUp)
        } else if longPressFired && restoresVolume {
            // 长按还在继续：持续把音量拨回基准，避免音量被一路拉高。
            restoreVolume(to: baseVolume)
        }

        // 松手判定：静默两倍步进间隔后结束本次序列。
        pendingTap?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.sequenceEnded() }
        pendingTap = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rapidStepGap * 2, execute: item)
    }

    /// 松手：清空本次步进序列，等待下一次按键。
    private func sequenceEnded() {
        pendingTap = nil
        rapidSteps = 0
        longPressFired = false
        lastStepAt = 0
    }

    /// 长按确认：切歌一次，并把长按期间被拉高的音量拨回。
    private func fireLongPress(isUp: Bool) {
        let isNext = isUp != swapsDirection
        onEvent?("车把长按「\(isUp ? "上" : "下")」→ \(isNext ? CWL("下一曲") : CWL("上一曲"))（累计 \(rapidSteps) 步，已拨回音量）")
        onCommand?(isNext ? .next : .previous)
        if restoresVolume {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                self.restoreVolume(to: self.baseVolume)
            }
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

    /// iOS 没有公开 API 可以指定某个蓝牙设备作为输出，只能靠触发系统重新选择路由。
    /// 日志证据（v0.3.1）：长按切歌后路由自己从车机回到了耳机——说明「音乐 App 重新
    /// 走一遍播放流程」会让 iOS 把输出重新选回耳机。据此按优先级尝试：
    ///   A. 让音乐暂停再播放（同一首歌，不换曲），重新激活时路由回到耳机；
    ///   B. A 失败则短暂失活再激活本 App 的音频会话；
    ///   C. 都失败则保留通知，请用户从控制中心选回。
    private func tryRestoreBluetooth(deviceName: String) {
        notifyBikeTakeover(deviceName: deviceName)
        attemptMediaReclaim()
    }

    private var isOnBikeOutput: Bool {
        bikeAudioName(in: AVAudioSession.sharedInstance().currentRoute.outputs) != nil
    }

    /// 方案 A：暂停 → 播放。车机收到 ENT 的 play 后成为「最近活跃」输出；音乐暂停会
    /// 释放车机链路，重新播放时 iOS 重新选设备，通常回到耳机。全程不换曲。
    private func attemptMediaReclaim() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.restoresRoute, self.isOnBikeOutput else { return }
            self.onEvent?(CWL("正在用「暂停 → 播放」把声音拉回耳机"))
            self.onMediaKey?(.pause)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self, self.restoresRoute else { return }
                self.onMediaKey?(.play)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self, self.restoresRoute else { return }
                    let names = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: "、")
                    if self.isOnBikeOutput {
                        self.onEvent?(CWL("暂停再播放未切回（当前输出 {1}），改用重激活会话", [names]))
                        self.attemptBluetoothReactivate(retry: true)
                    } else {
                        self.onEvent?(CWL("已自动切回输出：{1}", [names]))
                    }
                }
            }
        }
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
                        self.onEvent?(CWL("稍后将再次尝试自动切回"))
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
