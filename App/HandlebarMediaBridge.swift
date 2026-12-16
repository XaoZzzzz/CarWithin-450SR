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
//      原输出是扬声器则自动 override 回扬声器；原输出是蓝牙耳机则用「免提（HFP）
//      点名耳机」把输出钉回去（实测唯一有效的手段）。全程不暂停、不播放，
//      用户按 ENT 暂停就保持暂停；音乐本来处于暂停时先不折腾，等开始播放再抢。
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
    /// 达到步数阈值后先等这么久再确认。切换输出设备时 iOS 会先改音量、后发路由通知，
    /// 只看「收到回调那一刻」的路由会漏判，必须等通知落地再决定切不切歌。
    private static let longPressConfirmDelay: TimeInterval = 0.5
    /// 路由变化后这段时间内的音量回调一律视为「设备切换的整体跳变」，不是按键。
    private static let routeJumpWindow: TimeInterval = 0.8
    /// 抢占后最多尝试几轮把声音拉回耳机。
    private static let reclaimRounds = 3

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
    /// 本次序列由几次独立的音量回调组成。单次回调就 ≥3 步、且没有第二次回调时，
    /// 它只可能是设备切换的整体跳变，不能当长按（v0.3.3 手动切输出就切歌的根因）。
    private var sequenceEvents = 0
    private var pendingLongPress: DispatchWorkItem?
    /// 最近一次路由变化时刻（任何 reason）。用于识别「切设备带来的音量跳变」。
    private var lastRouteChangeAt: TimeInterval = 0
    /// 本 App 自己拨音量期间的静默窗口：拨回会再次触发音量回调，不能反过来当成按键。
    private var volumeAdjustSuppressedUntil: TimeInterval = 0
    /// 抢占恢复进行中，避免路由抖动时重复进入。
    private var reclaiming = false
    /// 本轮要抢回的目标设备名（耳机）。
    private var reclaimTarget = ""
    /// 换回立体声后被车机再抢一次时，最多补钉一次免提，避免来回打。
    private var rebounceAttempts = 0
    /// 本次抢回结束后用户期望的状态：true = 暂停，false = 播放。
    /// 由「按 ENT 之前的稳定播放状态」决定，不能由抢回过程中的瞬时读数改判。
    private var reclaimWantsPaused = false
    /// 路由稳定期间持续采样的播放状态（0.25 秒一次）。用户按 ENT 是「切换」播放
    /// 状态，按下前的稳定值就是他的意图（在放 → 要暂停；暂停 → 要播放）。
    private var stablePlaying = false
    private var stablePlayingAt: TimeInterval = 0
    private var stableSampleTimer: Timer?
    /// 上一次抢回结束的时刻：之后 1.5 秒不刷新稳定采样，避开切换抖动。
    private var lastReclaimEndAt: TimeInterval = 0
    /// 抢回流程开始的时刻，用来判断期间用户有没有再按车把键。
    private var reclaimStartedAt: TimeInterval = 0
    /// 最近一次真实的车把/耳机按键活动（不含「切设备引起的音量跳变」）。
    private var lastKeyActivityAt: TimeInterval = 0
    /// 诊断节流：长按 1 秒有 6 步，没必要 6 条。
    private var lastDiagAt: TimeInterval = 0

    // ENT（AVRCP 播放/暂停）转发
    private var entHandlers: [Any] = []
    /// 我们下发给 CarPlay 的 HID 媒体键会被系统回环投递回本 App 的 MPRemoteCommandCenter，
    /// 不拦会形成「下发 → 收到 → 再下发」死循环（v0.3.9 日志里 1 秒出现 7 次播放/暂停）。
    private var suppressEntUntil: TimeInterval = 0
    private static let entEchoWindow: TimeInterval = 0.6
    /// 最近一次真实用户 ENT 命令到达的时刻（用于让抢回流程沿用刚算出的期望状态）。
    private var userIntentAt: TimeInterval = 0
    /// 抢回完成后若路由又立刻落回车机，先等系统自己回耳机，不马上再开一轮免提。
    private var settleRecheckScheduled = false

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
        startStableSampler()
        // 抢占提醒通知：启动时预请求权限，避免第一次抢占时才弹授权框。
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        UNUserNotificationCenter.current().delegate = self
    }

    /// 持续采样「路由稳定时音乐是否在播放」。只在类别为 playback、输出不是车机、
    /// 且距上次路由变化/抢回结束足够久时写入，避开 HFP 切换期间的瞬时误读。
    private func startStableSampler() {
        guard stableSampleTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.sampleStableState() }
        RunLoop.main.add(timer, forMode: .common)
        stableSampleTimer = timer
    }

    private func stopStableSampler() {
        stableSampleTimer?.invalidate()
        stableSampleTimer = nil
    }

    private func sampleStableState() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !reclaiming else { return }
        guard now - lastRouteChangeAt > 0.7, now - lastReclaimEndAt > 1.8 else { return }
        let session = AVAudioSession.sharedInstance()
        guard session.category == .playback else { return }
        guard bikeAudioName(in: session.currentRoute.outputs) == nil else { return }
        stablePlaying = isAudioPlaying
        stablePlayingAt = now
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
        resetStepSequence()
        reclaiming = false
        stopStableSampler()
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
        // 本 App 自己拨音量（长按后复位）引发的回调：整段忽略。pendingRestore 只能命中
        // 第一次回调，若音量被分几次改回，后面的回调会漏网并被当成新的按键。
        if now < volumeAdjustSuppressedUntil { return }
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
            sequenceEvents = 0
            longPressFired = false
            onCommand?(.hookSwitch)
            onEvent?("车把「\(isUp ? "上" : "下")」键 → \(incomingCall ? "接听来电" : "挂断通话")")
            return
        }

        // 切换输出设备（控制中心手动选耳机/车机/扬声器）、车机抢通道、本 App override，
        // 都会让系统音量整体跳到新设备的音量——一次回调就是 ±3~±8 步。它不是按键，
        // 必须整段忽略：不累加、不切歌，更不能把新设备的音量「拨回」旧值。
        if lastRouteChangeAt > 0, now - lastRouteChangeAt < Self.routeJumpWindow {
            resetStepSequence()
            Log.i("Handlebar", "输出切换引起音量跳变 \(isUp ? "＋" : "－")\(steps) 步，已忽略（不切歌）")
            return
        }

        // 真实按键活动（用来判断「抢回后音乐自己响了」是不是用户按的）。
        lastKeyActivityAt = now

        // 相邻步进间隔够短才算「按住」——快速连按（间隔通常 > 0.3 秒）不会被误判。
        // 注意这里累加的是「步数」而不是「回调次数」：iOS 可能把连续几步合并成一次回调。
        let gap: TimeInterval = lastStepAt > 0 ? now - lastStepAt : -1
        if lastStepAt > 0, gap <= Self.rapidStepGap, sameDirection {
            rapidSteps += steps
            sequenceEvents += 1
        } else {
            rapidSteps = steps
            sequenceEvents = 1
            baseVolume = old            // 新序列的音量基准 = 首步之前的值
            longPressFired = false
            pendingLongPress?.cancel()
            pendingLongPress = nil
        }
        lastStepAt = now
        // greatestFiniteMagnitude.isFinite 为 true，不能用 isFinite 判断首步。
        let gapText = gap >= 0 ? String(format: "%.2f", gap) + "s" : "—"
        Log.i("Handlebar", "音量步进 \(isUp ? "＋" : "－")\(steps)｜累计 \(rapidSteps) 步｜\(sequenceEvents) 次回调｜间隔 \(gapText)")

        if rapidSteps >= Self.longPressSteps && !longPressFired {
            scheduleLongPressConfirm(isUp: isUp, firstSteps: steps)
        } else if longPressFired && restoresVolume {
            // 长按已确认、手还按着：持续把音量拨回基准，避免音量被一路拉高。
            restoreVolume(to: baseVolume)
        }

        // 松手判定：静默两倍步进间隔后结束本次序列。
        pendingTap?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.sequenceEnded() }
        pendingTap = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rapidStepGap * 2, execute: item)
    }

    /// 达到步数阈值后延迟确认一次：等路由通知落地，排除「切换输出设备」的假长按。
    private func scheduleLongPressConfirm(isUp: Bool, firstSteps: Int) {
        // 确认窗口从「第一次达到阈值」起算；后续步进只更新累计值，不推迟确认，
        // 否则按住 1 秒会有 6 步、每步都重置计时，永远等不到确认。
        guard pendingLongPress == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingLongPress = nil
            let now = ProcessInfo.processInfo.systemUptime

            // 确认窗口内发生了路由变化 → 是切换设备，不是按键。
            if self.lastRouteChangeAt > 0, now - self.lastRouteChangeAt < Self.routeJumpWindow + 0.4 {
                self.onEvent?("识别为切换输出设备（音量跳变 \(isUp ? "＋" : "－")\(firstSteps) 步），已忽略")
                self.resetStepSequence()
                return
            }
            // 单次回调就 ≥3 步、且没有第二次回调 → 只可能是设备音量的整体跳变。
            if self.sequenceEvents < 2, firstSteps >= 3, self.rapidSteps <= firstSteps {
                self.onEvent?("单次音量跳变 \(isUp ? "＋" : "－")\(firstSteps) 步（无连续步进），已忽略")
                self.resetStepSequence()
                return
            }
            guard !self.longPressFired else { return }
            self.longPressFired = true
            self.fireLongPress(isUp: isUp)
        }
        pendingLongPress = item
        // 已有多次连续回调时基本可以确定是「按住」，缩短确认延时让切歌跟手；
        // 只有「单次大跳变」才用完整确认窗口，等路由通知落地。
        let delay = sequenceEvents >= 2 ? 0.25 : Self.longPressConfirmDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// 松手：清空本次步进序列，等待下一次按键。
    private func sequenceEnded() {
        pendingTap = nil
        rapidSteps = 0
        sequenceEvents = 0
        longPressFired = false
        lastStepAt = 0
    }

    /// 整段作废（路由变化 / 识别为设备跳变时）：连待确认的长按一起取消。
    private func resetStepSequence() {
        pendingTap?.cancel()
        pendingTap = nil
        pendingLongPress?.cancel()
        pendingLongPress = nil
        rapidSteps = 0
        sequenceEvents = 0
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

    /// 车机 ENT 传来的是「播放/暂停」命令，但车机自己的状态会滞后（音乐已暂停时仍可能
    /// 发「暂停」）。用户按这个键就是「切换」：按当前实际播放状态算出该下发什么，
    /// 不信任命令名。另外先判断是不是我们自己刚发出去的键被系统回环回来。
    private func forwardEnt(_ key: CarPlayInfo.MediaKey, name: String) {
        let now = ProcessInfo.processInfo.systemUptime
        if now < suppressEntUntil { return }   // 自己发出的 HID 键回环，忽略
        let playing = (stablePlayingAt > 0 && now - stablePlayingAt < 1.0) ? stablePlaying : isAudioPlaying
        let desiredPlaying = !playing
        reclaimWantsPaused = !desiredPlaying
        userIntentAt = now
        // 这是一次新的用户操作：解除刚抢回后的静默/节流窗口，让这次按下的抢回立刻进行。
        lastReclaimEndAt = 0
        lastRouteRestoreAt = 0
        onEvent?(CWL("车机 ENT（收到「{1}」）→ 当前{2}，下发{3}",
                     [name, playing ? CWL("播放中") : CWL("已暂停"), desiredPlaying ? CWL("播放") : CWL("暂停")]))
        sendMediaKey(desiredPlaying ? .play : .pause)
    }

    /// 所有由本 App 主动下发的 HID 媒体键都走这里：登记回声窗口，避免被系统回环后
    /// 再次进入 forwardEnt 造成死循环。
    private func sendMediaKey(_ key: CarPlayInfo.MediaKey) {
        suppressEntUntil = ProcessInfo.processInfo.systemUptime + Self.entEchoWindow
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
        let now = ProcessInfo.processInfo.systemUptime
        // 任何路由变化都作废当前按键序列：切设备时音量整体跳到新设备的值，
        // 那一次大回调绝不能当成长按（v0.3.3「手动切输出就切歌」的根因）。
        lastRouteChangeAt = now
        resetStepSequence()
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
        // 刚抢回就又被车机拿回去：多数是切回 A2DP 时 iOS 重算默认输出造成的短暂回落，
        // 通常 1 秒内会自己回到耳机（v0.3.8 日志 21:17:39 就是这样）。这时不要立刻再开
        // 一轮免提——v0.3.9 日志里正是每 4~6 秒重来一轮、来回弹了一分钟。
        // 等 1.5 秒复查，仍未恢复才重新抢回。
        if now - lastReclaimEndAt < 3.0 {
            guard !settleRecheckScheduled else { return }
            settleRecheckScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.settleRecheckScheduled = false
                guard self.restoresRoute, !self.reclaiming, self.isOnBikeOutput else { return }
                self.onEvent?(CWL("回落仍未恢复，重新把输出钉回耳机"))
                self.lastRouteRestoreAt = ProcessInfo.processInfo.systemUptime
                self.tryRestoreBluetooth(deviceName: self.reclaimTarget)
            }
            return
        }
        // 4 秒内不重复抢：避免路由抖动时连环打架（用户新按 ENT 时 forwardEnt 会清零它）。
        guard now - lastRouteRestoreAt > 4 else { return }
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

    /// iOS 没有公开 API 可以指定某个蓝牙设备作为输出，能用的只有「制造一次设备变化，
    /// 让系统重新挑默认输出」。三轮实测结论（v0.3.4~v0.3.6）：
    ///   1. `setActive(false/true)` 重激活——无效，系统仍认定车机是活跃设备；
    ///   2. override 到扬声器再撤销——无效，回去还是车机；
    ///   3. 免提（HFP）点名耳机——**有效**：把耳机的 A2DP 降级成 HFP 再放回来，
    ///      耳机就成了「刚出现」的设备，系统把输出给它。
    ///
    /// HFP 会打开 SCO 链路，耳机/手机会出现「通话」提示，所以只在免提上停 ~0.5 秒，
    /// 随即换回 A2DP。
    ///
    /// 另一条必须守住的原则：**不擅自改动播放状态**。v0.3.6 走的是「pause → 抢回 → play」，
    /// 用户按 ENT 想暂停时，1~2 秒后音乐被自己的恢复逻辑又播了起来。现在的做法是：
    /// 只按「用户按 ENT 之前的稳定播放状态」推断他想要的结果（原来在放 → 保持暂停；
    /// 原来暂停 → 保持播放），抢回过程本身不 pause/play。
    private func tryRestoreBluetooth(deviceName: String) {
        guard !reclaiming else { return }
        reclaiming = true
        reclaimTarget = deviceName.isEmpty ? (lastNonBikeOutput?.portName ?? "") : deviceName
        rebounceAttempts = 0
        reclaimStartedAt = ProcessInfo.processInfo.systemUptime
        // 期望状态优先用「刚收到的真实 ENT 命令」算出的结果（forwardEnt 已按实际播放
        // 状态做了切换判定）；没有新命令时，用路由抖动前的稳定播放状态推断
        // （在放 → 暂停；暂停 → 播放）。绝不能读抢回过程中的瞬时状态——HFP 切换
        // 期间 isOtherAudioPlaying 会短暂变 false（v0.3.8 因此把「播放」误判成「暂停」）。
        let now = reclaimStartedAt
        if now - userIntentAt < 2.0 {
            onEvent?(CWL("沿用 ENT 意图：抢回后保持{1}", [reclaimWantsPaused ? CWL("暂停") : CWL("播放")]))
        } else if stablePlayingAt > 0, now - stablePlayingAt < 1.0 {
            reclaimWantsPaused = stablePlaying
            onEvent?(CWL("按 ENT 前{1} → 抢回后期望{2}",
                         [stablePlaying ? CWL("播放中") : CWL("已暂停"), stablePlaying ? CWL("暂停") : CWL("播放")]))
        } else {
            // 刚抢回过、采样还没恢复（1 秒内连按）：退回到当前读数判断。
            reclaimWantsPaused = !isAudioPlaying
        }
        beginReclaim()
    }

    /// 别的 App 是不是正在放声音（这里就是我们关心的那份音乐）。
    private var isAudioPlaying: Bool {
        AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    private func beginReclaim() {
        reclaimStartedAt = ProcessInfo.processInfo.systemUptime
        reclaimBluetooth(round: 1)
    }

    private var isOnBikeOutput: Bool {
        bikeAudioName(in: AVAudioSession.sharedInstance().currentRoute.outputs) != nil
    }

    private func currentOutputNames() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: "、")
    }

    /// 三轮按「实测有效程度」排序：免提是唯一验证成功的手段，放第一；
    /// 后两轮只是兜底，免得免提端口刚好不可用时一动不动。
    private func reclaimBluetooth(round: Int) {
        guard round <= Self.reclaimRounds else {
            reclaiming = false
            onEvent?(CWL("自动切回失败（当前输出 {1}），请从控制中心选回 {2}",
                         [currentOutputNames(), reclaimTarget.isEmpty ? CWL("耳机") : reclaimTarget]))
            notifyBikeTakeover(deviceName: reclaimTarget)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.reclaiming else { return }
            guard self.restoresRoute else { self.reclaiming = false; return }
            if !self.isOnBikeOutput {
                self.finishReclaim()
                return
            }
            var wait: TimeInterval = 0.55
            switch round {
            case 1:
                self.onEvent?(CWL("第 1 轮：用免提把输出钉回耳机（不动播放）"))
                self.forceThroughHFP(deviceName: self.reclaimTarget)
            case 2:
                self.onEvent?(CWL("第 2 轮：免提再钉一次"))
                self.forceThroughHFP(deviceName: self.reclaimTarget)
            default:
                self.onEvent?(CWL("第 3 轮：重激活音频会话"))
                self.reactivateSession()
                wait = 0.7
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, self.reclaiming else { return }
                guard self.restoresRoute else { self.reclaiming = false; return }
                if self.isOnBikeOutput {
                    self.onEvent?(CWL("第 {1} 次自动切回未成功（当前输出 {2}）", ["\(round)", self.currentOutputNames()]))
                    self.reclaimBluetooth(round: round + 1)
                } else {
                    self.finishReclaim()
                }
            }
        }
    }

    private func reactivateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(.none)
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            try? session.setActive(true)
        }
    }

    /// 第 1/2 轮：用免提通道把输出钉到耳机。
    /// iOS 的路由规则里，同一台设备同时支持 HFP 与 A2DP 时 HFP 端口优先级更高；
    /// playAndRecord 下输出跟随输入，所以 setPreferredInput 指到耳机的免提端口，
    /// 输出也会落到耳机。代价是这一小段时间走免提音质、且会出现「通话」提示，
    /// 所以调用方只等 0.55 秒就换回立体声。
    private func forceThroughHFP(deviceName: String) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .mixWithOthers])
            try session.setActive(true)
        } catch {
            onEvent?(CWL("免提模式切换失败（{1}）", [error.localizedDescription]))
            return
        }
        let inputs = session.availableInputs ?? []
        let match = inputs.first {
            ($0.portType == .bluetoothHFP || $0.portType == .bluetoothLE)
                && (deviceName.isEmpty || $0.portName.localizedCaseInsensitiveContains(deviceName))
        }
        if let match {
            try? session.setPreferredInput(match)
            onEvent?(CWL("输入钉到「{1}」，输出随行走免提", [match.portName]))
        } else {
            let names = inputs.map { $0.portName }.joined(separator: "、")
            onEvent?(CWL("没有匹配的免提端口（可选：{1}）", [names.isEmpty ? "无" : names]))
        }
    }

    /// 抢回成功：只把类别换回立体声，**不碰播放状态**——用户按 ENT 暂停就该一直暂停。
    private func finishReclaim() {
        reclaiming = false
        lastReclaimEndAt = ProcessInfo.processInfo.systemUptime
        onEvent?(CWL("已把输出切回 {1}（未改动播放状态）", [currentOutputNames()]))
        let session = AVAudioSession.sharedInstance()
        if session.category == .playAndRecord {
            try? session.setPreferredInput(nil)
            try? session.setCategory(.playback, mode: .default, options: [.allowBluetoothA2DP, .mixWithOthers])
            try? session.setActive(true)
        }
        // 设备重连后自己发 play 的时刻不确定（车机通常 0.5~1 秒后），查几次。
        schedulePauseRestoreChecks()
        // 换回立体声那一瞬车机常会再抢一次，耳机通常 1 秒后自己回来。这里只补一次：
        // 1.5 秒后仍在车机上才再钉一次免提，不无限循环。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.reportPlaybackState(tag: CWL("抢回后 1.5 秒"))
            guard self.restoresRoute, !self.reclaiming else { return }
            guard self.isOnBikeOutput else {
                self.enforceDesiredPlayback()
                return
            }
            guard self.rebounceAttempts < 1 else {
                self.onEvent?(CWL("换回立体声后仍被车机占着（当前输出 {1}），请从控制中心选回", [self.currentOutputNames()]))
                self.enforceDesiredPlayback()
                return
            }
            self.rebounceAttempts += 1
            self.onEvent?(CWL("换回立体声后又被车机抢走，再钉一次免提"))
            self.reclaiming = true
            self.reclaimBluetooth(round: 2)
        }
    }

    /// 设备链路重建（车机/耳机从 A2DP 掉下来又连上）后，它们自己会发一条 play
    /// ——「连上就自动播放」是车机和多数蓝牙耳机的固有行为，iOS 拦不住。
    /// 所以抢回结束后按用户的期望状态校正一次：
    ///   * 期望暂停：音乐若自己响了 → 再暂停一次（v0.3.8）；
    ///   * 期望播放：音乐若没在播 → 补发一次播放（v0.3.9 实测 HFP 切换可能把播放吃掉，
    ///     导致「按 ENT 暂停可以，再按 ENT 放不出来」）。
    /// 期间用户按过车把键（会留下音量步进）就不插手。
    private func enforceDesiredPlayback() {
        guard lastKeyActivityAt <= reclaimStartedAt else {
            onEvent?(CWL("抢回后检测到车把按键，播放状态交回给你"))
            return
        }
        let playing = isAudioPlaying
        if reclaimWantsPaused {
            guard playing else { return }
            onEvent?(CWL("链路重建后设备自己开始播放了，已按你的暂停状态再暂停一次"))
            lastReclaimEndAt = ProcessInfo.processInfo.systemUptime
            sendMediaKey(.pause)
        } else {
            guard !playing else { return }
            onEvent?(CWL("抢回后音乐没有在播放，已按你的播放意图补发一次播放"))
            lastReclaimEndAt = ProcessInfo.processInfo.systemUptime
            sendMediaKey(.play)
        }
    }

    /// 车机/耳机发 play 的时刻不确定（通常链路重建后 0.5~1.5 秒），隔几次各查一遍。
    /// 只查三次，避免和「用户就是按了播放/暂停」打架。
    private func schedulePauseRestoreChecks() {
        for delay in [0.8, 1.8, 3.0] as [TimeInterval] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.enforceDesiredPlayback()
            }
        }
    }

    /// 诊断：把抢回结束时的播放状态写进日志，便于判断「音乐自己响」发生在哪一步。
    private func reportPlaybackState(tag: String) {
        onEvent?(CWL("{1}：{2}｜输出 {3}",
                     [tag, isAudioPlaying ? CWL("播放中") : CWL("已暂停"), currentOutputNames()]))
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
        // 拨回本身会触发音量回调（可能是多次），一段时间内全部静默，避免自己触发自己。
        volumeAdjustSuppressedUntil = ProcessInfo.processInfo.systemUptime + 0.6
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
