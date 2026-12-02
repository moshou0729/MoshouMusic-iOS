import AVFoundation
import MediaPlayer
import UIKit
import Foundation

// MARK: - 试用/赞助版音源拦截
/// 某些用户导入的洛雪社区脚本（如 ikun 音源）在试用到期后会返回一个「真实可播放」的
/// TTS 音频链接（内容是一段“请在 xxx 购买卡密”的语音播报）。AVPlayer 会把它当正版
/// 歌曲播出来，于是每首歌都变成那段购买提示。
/// 这里在「拿到链接、尚未播放」前做一次拦截：命中则**不播放该链接**，改走自动换源
/// （kg/tx/wy/mg），既不播那段提示音，也能用正常音源把歌放出来。
struct SourceGuard {
    /// 音源 id（小写）命中其一即视为试用/赞助版，禁止直接播放
    static let blockedSourceSubstrings = ["ikun", "shopicanshare", "卡密", "赞助版", "trial"]
    /// 返回的播放链接（小写）命中其一即视为伪造链接（试用提示托管地址等）
    static let forgedUrlTokens = ["shopicanshare", "ikun", "卡密", "购买卡密", "赞助版", "试用", "trial"]

    static func isBlockedSource(_ id: String) -> Bool {
        let s = id.lowercased()
        return blockedSourceSubstrings.contains { s.contains($0) }
    }

    static func isForgedUrl(_ url: String) -> Bool {
        let s = url.lowercased()
        return forgedUrlTokens.contains { s.contains($0) }
    }

    /// v1.0.86：脚本内容级黑名单 —— 用户导入的试用脚本可能改名（id 不含 ikun），
    /// 但其 TTS 提示文案/托管地址必然出现在脚本源码里，按内容拦截。
    static let blockedContentTokens = ["shopicanshare", "购买卡密", "卡密后", "赞助版ikun", "以继续试用", "试用版音源"]

    static func isBlockedScriptContent(_ code: String) -> Bool {
        let s = code.lowercased()
        return blockedContentTokens.contains { s.contains($0.lowercased()) }
    }
}

/// 播放管理器 — 单例，管理音频播放、队列、锁屏控制、歌词同步
class PlayerManager: NSObject {

    static let shared = PlayerManager()

    // MARK: - 状态 (用于 UI 绑定)

    var onStateChanged: ((PlayerState) -> Void)?
    var onTimeChanged: ((Double, Double) -> Void)? // (currentTime, duration)
    var onLyricsChanged: ((Int, [LRCLine]) -> Void)? // (currentIndex, allLines)
    var onSongChanged: ((Song?) -> Void)?

    private(set) var isPlaying = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var currentSong: Song?
    private(set) var currentSource: String = "kg"
    private(set) var currentLyrics: [LRCLine] = []
    private(set) var currentLyricIndex: Int = -1
    /// 当前封面（供播放页/迷你条在出场后补显，避免错过 artworkLoaded 通知）
    private(set) var currentArtwork: UIImage?

    /// 最近一次播放失败的原因（供播放页展示，便于排查是哪个源/哪一步失败）
    private(set) var lastPlayError: String?

    private(set) var playMode: PlayMode {
        get { PlayMode(rawValue: ConfigStore.shared.playMode) ?? .listRepeat }
        set { ConfigStore.shared.playMode = newValue.rawValue }
    }

    // MARK: - 私有

    private var player: AVPlayer!
    private var timeObserverToken: Any?
    /// v1.0.78：当前音源是否被标记为已知试用/赞助版，用于 readyToPlay 阶段的极短音频兜底拦截
    private var suspectCurrentSource = false
    /// KVO 不再使用 context 指针：旧实现用 static let 指针做上下文比较，
    /// 在 observeValue 内读取它会触发 Swift 独占访问运行时（swift_endAccess → abort）崩溃。
    /// 改为 addObserver 传 context: nil，observeValue 内仅按「object 身份 + keyPath」判定，
    /// 并把处理统一派发到主线程，避免后台线程 KVO 与切歌时的 observedItem 写操作竞争。
    /// 当前正在观察的播放项，切歌前必须先移除其 KVO 观察者，否则旧项释放时会闪退
    private var observedItem: AVPlayerItem?

    private var playQueue: [Song] = []
    private var queueIndex: Int = 0

    private var sourceSwitcher: SourceSwitcher!
    private var isSwitchingSource = false

    /// v1.0.88 切歌取消令牌：每次 play()/switchTo() 自增。取链链路（内置源 → LX 兜底 →
    /// 自动换源）可能耗时数十秒，旧链路的 completion 若不作废，会在用户已经切到新歌后
    /// 才返回并顶掉新歌（播错歌 / 状态错乱）。所有异步回调先比对令牌再继续。
    private var playGeneration = 0

    /// v1.0.95 播放提交标记：本代取链一旦真正开播（commitStartPlayback），
    /// 同代的其余竞速结果（直接取链 / 提前跨源兜底）一律作废，防止重复开播或顶歌。
    private var playbackCommitted = false

    /// v1.0.172 取链总闸门（秒）：从「开始尝试播放这首歌」算起，到点还没真正出声就跳下一首。
    /// musicUrl 10s 超时 + 搜索 12s 超时，个别脚本还会挂死不回调 —— 坏源歌曲
    /// 会一直卡在「正在尝试其他音源…」（实测数十秒甚至永久不动），必须有个硬上限。
    private static let playableDeadline: TimeInterval = 15
    private var playableDeadlineWork: DispatchWorkItem?
    /// 连续自动跳过的次数（真正开播即清零）——整队都是坏歌时跳一圈就停，防无限切歌
    private var consecutiveSkipCount = 0

    /// v1.0.173 起播确认：链接挂上播放器**不等于出声**。
    /// 现场：换源拿到 tx 链接 → commit → 404 → 之后 wy/mg/LX 全部命中却再也播不起来，
    /// 卡在 waiting 整整 5 分钟（v1.0.172 的闸门判据是 !playbackCommitted，commit 即撤销）。
    /// 这里以「时间轴真的在走」为准（currentTime > 0.3），commit 后再给 15s。
    private var playbackAudible = false
    private var audibleConfirmWork: DispatchWorkItem?

    /// v1.0.136 串歌防线：URL -> songmid 绑定表（最近 8 条）。
    /// 实测「很多歌都播出同一首《唯一》」：源端对失败/异常请求返回同一个默认音频，
    /// 不同歌曲解析到同一 URL。正常场景不同歌绝无相同 URL，二次绑定 = 错源，拦截换源。
    private var committedUrlBindings: [String: String] = [:]
    private var committedUrlOrder: [String] = []
    /// v1.0.138：绑定表跨会话持久化 —— 毒 URL（如《唯一》错误音频）重启后仍能拦截
    private static let urlBindingMapKey = "moshou_url_binding_map_v1"
    private static let urlBindingOrderKey = "moshou_url_binding_order_v1"
    private static let urlBindingCapacity = 32

    // MARK: - Init

    override init() {
        super.init()
        loadCommittedUrlBindings()
        setupPlayer()
        setupRemoteCommand()
        startPlaybackEndFuse()
        sourceSwitcher = SourceSwitcher()
    }

    // MARK: - 播放器初始化

    private func setupPlayer() {
        player = AVPlayer()
        player.actionAtItemEnd = .none

        // 时间监听
        let interval = CMTime(seconds: 0.5, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserverToken = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] time in
            self?.handleTimeUpdate(time)
        }

        // 播放结束
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerItemDidReachEnd),
            name: .AVPlayerItemDidPlayToEndTime,
            object: nil
        )

        // v1.0.110：系统中断 / 音频路由变化后自动续播。
        // 背景：用户删除了自带「音乐」App 后，iOS mediaserverd 在媒体会话恢复 /
        // 路由切换时仍会尝试唤起「音乐」的上次播放（弹「恢复音乐？」），并顺带
        // 中断第三方播放。系统只负责打断、不负责恢复 —— 这里补上恢复逻辑。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        // v1.0.112：mediaserverd 被系统重启（「恢复音乐」弹窗场景高发）后，
        // 音频会话被强制反激活、AVPlayer 管线失效 → 「进 App 也播不了」。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMediaServicesReset),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )
        // v1.0.121：亮屏 Darwin 通知 —— 亮屏瞬间 mediaserverd 的媒体仲裁中断随之而来
        registerDisplayStatusObserver()
        // v1.0.122：后台歌词驱动 —— AVPlayer 周期时间观察者进后台经常停摆（与渲染
        // 同步挂钩），悬浮歌词随之停在占位不翻句。补一个挂在主 runloop common 模式
        // 的 0.5s Timer 兜底驱动（后台音频活跃时主 runloop 持续运行，Timer 不熄火）。
        startLyricDriveTimer()
    }

    /// v1.0.122：后台歌词驱动 Timer（0.5s，主 runloop common 模式，后台不熄火）
    private var lyricDriveTimer: Timer?
    /// v1.0.127：后台心跳计数（20 tick = 10s）
    private var lyricDriveTick = 0

    private func startLyricDriveTimer() {
        guard lyricDriveTimer == nil else { return }
        Logger.info("后台歌词驱动 Timer 已启动(0.5s 主runloop兜底)")
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.updateLyrics()
            // v1.0.127 后台心跳：每 10s 持久化一条 —— 进程被杀后可精确锁定死亡
            // 时间窗（最后一条心跳与下次启动之间），并记录死亡前内存足迹
            self.lyricDriveTick += 1
            if self.lyricDriveTick >= 20 {
                self.lyricDriveTick = 0
                // v1.0.140：随心跳持久化播放快照（被杀续播的判定依据）
                self.savePlaybackSnapshot()
                // v1.0.147：心跳带上 AVPlayer 真实状态 —— 旧版只有 isPlaying 标记，
                // 分不清「真的在出声」和「标记说在播、管线其实停了」
                if UIApplication.shared.applicationState != .active {
                    let pos = self.currentTime.isFinite ? Int(self.currentTime) : 0
                    let dur = self.duration.isFinite ? Int(self.duration) : 0
                    // v1.0.166：先落 8 字节存活探针（强制落盘），再写可读日志 ——
                    // 即使进程在写日志途中被杀，「上次存活于 Ns 前」依然可读。
                    Logger.beatAlive()
                    Logger.persist("后台心跳存活 isPlaying=\(self.isPlaying) rate=\(String(format: "%.2f", self.player.rate)) 控制=\(self.playerTimeControlName) 会话已激活=\(self.audioSessionActivated ? 1 : 0) 位置=\(pos)s/\(dur)s")
                    // v1.0.168：锁定期间不得持有 SB 注册的系统级窗口（亮屏仲裁会被回收）
                    FloatingLyricsManager.shared.enforceNoWindowWhileLocked()
                }
                // v1.0.147：停滞自愈 + 后台保活（防止「无声 → 被挂起 → 被清杀」）
                self.checkPlaybackStall()
                self.refreshPlayKeepAlive()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        lyricDriveTimer = timer
    }

    // MARK: - v1.0.147 后台播放保活 + 播放停滞自愈

    private var playerTimeControlName: String {
        switch player.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        @unknown default: return "unknown"
        }
    }

    /// v1.0.148：播放健康度 —— 悬浮窗在后台重建系统级窗口前，必须先确认音频管线真的在跑。
    /// 「标记在播、管线已停」时再去注册窗口，是 v1.0.146/147 两次静默强杀现场的共同特征。
    var isPlaybackHealthy: Bool {
        return isPlaying && player.rate > 0 && player.timeControlStatus == .playing
    }

    /// 上一次心跳时的播放位置（停滞检测基准）
    private var lastHeartbeatPosition: Double = -1
    /// 连续两次心跳位置都没推进的计数
    private var stallHitCount = 0
    private var playKeepAliveTask: UIBackgroundTaskIdentifier = .invalid
    private var playKeepAliveRenewCount = 0

    /// v1.0.147：播放停滞自愈。
    /// 症状：状态标记 isPlaying=true、锁屏里进度条也还在，但两次心跳（20s）位置都不推进
    /// —— 实际是音频管线已经停了（mediaserverd 仲裁中断被吞 / 换源后没真正起播）。
    /// 后台进程一旦没有音频输出，几秒内就会被系统挂起，心跳与看门狗随之停摆，随后被清杀，
    /// 用户看到的就是「锁屏听着听着自动停了」。这里主动重激活会话并重新起播。
    private func checkPlaybackStall() {
        guard isPlaying else {
            lastHeartbeatPosition = -1
            stallHitCount = 0
            return
        }
        let t = currentTime
        guard t.isFinite else { return }
        let firstProbe = lastHeartbeatPosition < 0
        let moved = !firstProbe && abs(t - lastHeartbeatPosition) > 0.5
        lastHeartbeatPosition = t
        if firstProbe || moved || t < 0.5 {
            stallHitCount = 0
            return
        }
        stallHitCount += 1
        Logger.persist("播放停滞：位置停在 \(Int(t))s（控制=\(playerTimeControlName)）第 \(stallHitCount) 次心跳")
        guard stallHitCount >= 2 else { return }
        stallHitCount = 0
        Logger.persist("播放停滞自愈：重新激活音频会话并重新起播")
        let ok = ensureAudioSessionActive()
        player.play()
        isPlaying = true
        updateNowPlayingInfo()
        notifyStateChanged()
        verifyResumeStarted()
        if !ok { Logger.warn("停滞自愈：音频会话激活失败，等待下次心跳重试") }
    }

    /// v1.0.147：后台保活。
    /// 只要在后台且「声明在播 / 正在等中断恢复」，就持有一个后台任务并定时续期。
    /// 目的：即使音频瞬时停住，也别让进程在几秒内被系统挂起 —— 挂起后自愈逻辑根本跑不了。
    private func refreshPlayKeepAlive() {
        let background = UIApplication.shared.applicationState != .active
        let need = background && (isPlaying || wasPlayingBeforeInterruption)
        if need {
            if playKeepAliveTask == .invalid { beginPlayKeepAlive() }
        } else {
            if playKeepAliveTask != .invalid { playKeepAliveRenewCount = 0 }
            endPlayKeepAlive()
        }
    }

    private func beginPlayKeepAlive() {
        endPlayKeepAlive()
        playKeepAliveTask = UIApplication.shared.beginBackgroundTask(withName: "playback-keepalive") { [weak self] in
            guard let self = self else { return }
            // 🚨 到期必须立刻 end（时间用尽后不释放会被系统强杀）。
            // v1.0.148：**不再自动续期** —— v1.0.147 实测「到期后立刻重新申请」会让进程
            // 在进后台约 30s 就被系统静默强杀（无崩溃记录，比不保活还短命）。
            // 现在只申请一次，用于覆盖换源/起播的瞬时抖动，到期即释放。
            Logger.persist("播放保活任务到期：释放（v1.0.148 起不续期）")
            self.endPlayKeepAlive()
        }
    }

    private func endPlayKeepAlive() {
        guard playKeepAliveTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(playKeepAliveTask)
        playKeepAliveTask = .invalid
    }

    /// 中断前是否在播（来电 / 系统弹窗打断 → 结束后按此恢复）
    /// 🚨 v1.0.112：只在「确实在播时被打断」置 true，且**收到 .ended 不清、验证真正续播成功才清**——
    /// 「恢复音乐？」弹窗型中断的 .ended 经常不送达，过早清标记会让恢复链路彻底断掉。
    private var wasPlayingBeforeInterruption = false
    /// 中断看门狗（.ended 通知被系统吞掉时接管恢复）
    private var interruptionWatchdog: DispatchWorkItem?
    /// 上次「整链重建重播」兜底的时间（10s 内只兜底一次，防失败循环）
    private var lastRebuildReplayAt = Date.distantPast

    /// 系统中断处理：中断结束后自动续播（系统只打断不恢复，播放器需自行接管）
    @objc private func handleAudioSessionInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        DispatchQueue.main.async {
            switch type {
            case .began:
                // 🚨 v1.0.165：保活必须**先于** pause 申请（顺序反了会让进程在中断瞬间
                // 失去后台执行资格）。旧顺序：pause() → 其内部无条件 endPlayKeepAlive()
                // 立刻释放 playKeepAliveTask → App「已停止出声 + 无后台任务」
                // → iOS 立即开始挂起倒计时；虽随后 beginRecoveryKeepAlive() 补了新任务，
                // 但系统可能已在这个窗口内判定该进程不再需要后台执行。
                // 症状＝「通知亮屏后音乐停住，且看门狗/激活重试全部停摆
                // （一直停到用户手动点播放）」，命中率接近 100% 而非偶发。
                self.recoveryKeepAliveRenewed = false
                self.beginRecoveryKeepAlive()
                // v1.0.165：判定「本意是否在听歌」从单一 isPlaying 放宽为多信号 OR。
                // isPlaying 是自定义布尔标记，在切歌取链/缓冲中/上下首间隙为 false，
                // 但用户本意显然仍在听 —— 只看它会漏判，导致整条恢复链路空转。
                let avActive = self.player.timeControlStatus == .playing
                    || self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    || self.player.rate > 0
                if self.isPlaying || avActive {
                    self.wasPlayingBeforeInterruption = true
                    Logger.persist("中断 .began 到达，暂停播放等待恢复（isPlaying=\(self.isPlaying) 控制=\(self.playerTimeControlName) 率=\(String(format: "%.2f", self.player.rate))）")
                    // 中断暂停 ≠ 用户主动暂停：保留后台保活
                    self.pause(byUser: false)
                } else {
                    // v1.0.125 诊断：中断到达时并未在播 —— 排查「中断前标记丢失」场景
                    // v1.0.165：补记 AVPlayer 真实控制态，区分「真没在播」与「isPlaying 漏标」
                    Logger.persist("中断 .began 到达但当前未在播（wasPlaying=\(self.wasPlayingBeforeInterruption) 控制=\(self.playerTimeControlName) 率=\(String(format: "%.2f", self.player.rate))）")
                }
                // v1.0.165：按「(在播 || 待中断恢复)」重新裁定后台保活，
                // 让 recoveryBgTask 与 playKeepAliveTask 双任务并存，避免任一被提前释放。
                self.refreshPlayKeepAlive()
                // 🚨 v1.0.112：「恢复音乐？」弹窗在亮屏瞬间弹出 → 中断 .began；
                // 但 .ended 在弹窗被丢弃/吞掉时永远不来 → 音乐永远停着。
                // 看门狗：接管恢复（若仍在 .interrupted 会自动避让，不与来电抢）。
                self.scheduleInterruptionWatchdog()
            case .ended:
                // v1.0.123 诊断：确认 .ended 是否送达（弹窗型中断常被吞，靠看门狗接管）
                Logger.persist("中断 .ended 通知已送达，0.2s 后抢回")
                // v1.0.121：统一 0.2s 立即抢回（shouldResume 与否都先试，恢复入口自带守卫）
                let delay: TimeInterval = 0.2
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self = self, self.wasPlayingBeforeInterruption, !self.isPlaying else { return }
                    self.recoverAfterInterruption(reason: "中断结束通知")
                }
            @unknown default:
                break
            }
        }
    }

    /// 中断后统一恢复入口：先重新激活会话（被系统中断后 session 处于反激活状态，
    /// 不激活就 play() 会静默无声 —— 「进 App 点播放也没反应」的真凶），再续播
    private func recoverAfterInterruption(reason: String) {
        guard wasPlayingBeforeInterruption, !isPlaying else { return }
        Logger.info("中断恢复（\(reason)）：重新激活音频会话后续播")
        if ensureAudioSessionActive() {
            resume()
        } else {
            // 激活失败（mediaserverd 可能卡在找已删除的「音乐」App）：稍后重试，
            // 期间由后台任务保活防止进程被挂起、看门狗停摆
            scheduleActivationRetry(attemptsLeft: 5)
        }
    }
    /// 🚨 v1.0.116：参考主流音乐 App（网易云等）的「占坑」策略 —— 回前台立即
    /// 抢占会话恢复播放。「恢复音乐？」弹窗关闭后系统不会通知我们，但用户解锁
    /// 回到 App 这个动作本身就是可靠的恢复时机，主动接管，不再只依赖看门狗。
    func recoverIfInterruptedOnForeground() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.wasPlayingBeforeInterruption, !self.isPlaying else { return }
            Logger.info("回前台：接管被中断的播放（网易云式占坑）")
            self.recoverAfterInterruption(reason: "回前台接管")
        }
    }

    private var activationRetryWork: DispatchWorkItem?

    /// 激活失败重试：先 deactivate 回收再 activate（对卡死的会话偶有奇效）
    private func scheduleActivationRetry(attemptsLeft: Int) {
        activationRetryWork?.cancel()
        guard attemptsLeft > 0 else {
            Logger.persist("音频会话激活重试全部失败（mediaserverd 疑似卡死）")
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.wasPlayingBeforeInterruption, !self.isPlaying else { return }
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            if self.ensureAudioSessionActive() {
                Logger.info("音频会话激活重试成功，续播")
                self.resume()
            } else {
                self.scheduleActivationRetry(attemptsLeft: attemptsLeft - 1)
            }
        }
        activationRetryWork = work
        // v1.0.123：重试间隔 1.5s→1.0s（mediaserverd 忙是秒级抖动，没必要等 1.5s）
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// 🚨 v1.0.115：中断期间进程失去「后台音频」保活资格（没在出声），几秒内会被
    /// iOS 挂起 —— 看门狗/重试全停摆，这就是「关掉弹窗后几秒内不续播」的原因。
    /// 中断开始即申请 ~30s 后台任务，撑完整个看门狗周期。
    private func beginRecoveryKeepAlive() {
        endRecoveryKeepAlive()
        recoveryBgTask = UIApplication.shared.beginBackgroundTask(withName: "interruption-recovery") { [weak self] in
            guard let self = self, self.wasPlayingBeforeInterruption, !self.isPlaying else {
                self?.endRecoveryKeepAlive()
                return
            }
            // v1.0.121：到期仍处中断未恢复 → 续期一次（总恢复窗口 ~60s），
            // 覆盖「亮屏后长时间停在锁屏 / 其他应用」的场景
            if self.recoveryKeepAliveRenewed {
                Logger.persist("恢复保活二次到期仍中断未恢复，停止续期 —— 此后进程随时可能被系统挂起/回收")
                self.endRecoveryKeepAlive()
                return
            }
            self.recoveryKeepAliveRenewed = true
            Logger.info("恢复保活到期仍中断未恢复，续期后台任务")
            self.beginRecoveryKeepAlive()
        }
    }

    private func endRecoveryKeepAlive() {
        guard recoveryBgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(recoveryBgTask)
        recoveryBgTask = .invalid
    }

    private var recoveryBgTask: UIBackgroundTaskIdentifier = .invalid
    /// 恢复保活是否已续期过一次（防无限续期）
    private var recoveryKeepAliveRenewed = false

    // MARK: - 亮屏侦测（v1.0.121）

    private var displayStatusRegistered = false

    /// 监听 Darwin 通知 com.apple.iokit.hid.displayStatus（亮屏/灭屏，后台也送达）
    private func registerDisplayStatusObserver() {
        guard !displayStatusRegistered else { return }
        displayStatusRegistered = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            nil,
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    PlayerManager.shared.handleScreenWoke()
                }
            },
            "com.apple.iokit.hid.displayStatus" as CFString,
            nil,
            .deliverImmediately
        )
    }

    /// 亮屏回调：mediaserverd 仲裁中断往往紧随其后 —— 备好保活并缩短看门狗首检
    func handleScreenWoke() {
        // v1.0.125 诊断：displayStatus 亮/灭屏都会回调 —— 若复现熄屏停播时连这条都没有，
        // 说明 Darwin 通知根本没送达（观察器失效），是另一个层面的故障
        Logger.persist("displayStatus 通知回调: isPlaying=\(isPlaying) 中断挂起=\(wasPlayingBeforeInterruption) 前台=\(UIApplication.shared.applicationState == .active ? 1 : 0)")
        // v1.0.134：根因已由 v1.0.132 开关实验坐实——亮屏瞬间后台进程托管悬浮窗被系统清杀
        //（开关打开后熄屏点亮不再停播）。自保改为强制生效（不依赖开关），
        // 恢复链（保活/抢占激活/看门狗）保持不动——开关实验证明它们无害。
        // 悬浮窗由 screenWakeSelfGuardTeardown 内部延迟 8s 自动重建。
        if isPlaying, UIApplication.shared.applicationState != .active {
            // 🚨 v1.0.164：顺序反转 —— **先保音频，再动窗口**。
            // 17:49:25 那次（App 已后台 6.5 分钟、且当时**根本没有悬浮窗**）点亮后 1.5s 内
            // 进程就失去执行权（屏变心跳一条没出）→ 死因已不在窗口侧（没有窗口可拆），
            // 而是 v1.0.148 注释里写明的那条老链：点亮瞬间 mediaserverd 重排音频所有者
            // → 管线静默停住 → 后台无音频输出 → 数秒内被挂起/清杀。
            // 一旦被挂起，所有定时器（含看门狗）全部停摆，任何补救都来不及 ——
            // 所以「占住会话」必须在一切动作之前。
            _ = ensureAudioSessionActive()
            if player.timeControlStatus != .playing { player.play() }
            screenWakeSnapshot(tag: "屏变抢占后")
            startScreenWakeAudioProbe()
            FloatingLyricsManager.shared.screenWakeSelfGuardTeardown()
        }
        beginRecoveryKeepAlive()
        // v1.0.148：亮屏音频自检 —— 亮屏时 mediaserverd 会重排音频所有者，若中断通知被系统
        // 吞掉，管线会静默停住（UI 仍显示在播）→ 后台无音频输出 → 数秒后被挂起 → 被清杀。
        // 这里探一次真实控制态，不健康就立刻恢复。
        screenWakeAudioCheck()
        if wasPlayingBeforeInterruption && !isPlaying {
            Logger.info("亮屏：检测到中断未恢复，立即进入恢复节奏")
            attemptInterruptionRecovery(retriesLeft: 8)
        } else if isPlaying {
            // v1.0.133：后台+在播的亮屏已在上面 return；走到这里=前台亮屏（罕见），
            // 维持 v1.0.123 抢占激活（赶在 mediaserverd 媒体仲裁前占住会话）
            if !ensureAudioSessionActive() {
                Logger.warn("亮屏抢占激活失败，交由中断恢复链接管")
            }
            // v1.0.164：1.2 → 0.5。实测死亡可以在 1.5s 内发生（比首检还早，
            // 17:49:25 连一条 1.5s 心跳都没出），首检必须比它更快，
            // 否则看门狗永远等不到执行机会 —— 等于没有看门狗。
            scheduleInterruptionWatchdog(firstDelay: 0.5)
        } else {
            // 中断通常在亮屏后几百毫秒才到：看门狗首检提前到 0.5s
            scheduleInterruptionWatchdog(firstDelay: 0.5)
        }
    }

    /// v1.0.164：屏变瞬间的音频现场快照（持久化，跨进程保留）。
    ///
    /// 目的：把「音频被系统抢走」从推测变成证据。17:49:25 那次点亮后进程在 1.5s 内消失，
    /// 日志里连一条心跳都没有 —— 说明死因发生在「后台无音频输出 → 被挂起」这条链上，
    /// 而我们对当时的会话归属一无所知。`isOtherAudioPlaying` /
    /// `secondaryAudioShouldBeSilencedHint` 一旦为 true，就证明会话已被别的 App 接管、
    /// 或系统要求本 App 静音 —— 那正是「无音频输出 → 数秒后被挂起」的前置条件。
    /// 判读规则：先看「他源在播=1 / 需静音=1」是否与死亡同现；再看「保护数据=1 且 锁=1」
    /// 这类矛盾组合（锁屏延迟生效的假 true，v1.0.162 栽过一次）。
    func screenWakeSnapshot(tag: String) {
        let s = AVAudioSession.sharedInstance()
        Logger.persist("屏变现场快照（\(tag)）：控制=\(playerTimeControlName) 率=\(String(format: "%.2f", player.rate)) 会话已激活=\(audioSessionActivated ? 1 : 0) 他源在播=\(s.isOtherAudioPlaying ? 1 : 0) 需静音=\(s.secondaryAudioShouldBeSilencedHint ? 1 : 0) 音量=\(String(format: "%.2f", s.outputVolume)) 前台=\(UIApplication.shared.applicationState == .active ? 1 : 0) 锁=\(FloatingWindowHosting.deviceLockState()) 保护数据=\(UIApplication.shared.isProtectedDataAvailable ? 1 : 0)")
    }

    /// v1.0.148：亮屏音频自检 —— 只在「声明在播但管线已停」时动手；健康时只记一条日志。
    func screenWakeAudioCheck() {
        guard isPlaying else { return }
        if isPlaybackHealthy {
            Logger.persist("亮屏音频自检：管线正常（率=\(String(format: "%.2f", player.rate))）")
            return
        }
        Logger.persist("亮屏音频自检：管线未在播（控制=\(playerTimeControlName) 率=\(String(format: "%.2f", player.rate))）→ 主动恢复")
        _ = ensureAudioSessionActive()
        player.play()
        isPlaying = true
        updateNowPlayingInfo()
        notifyStateChanged()
        verifyResumeStarted()
    }

    // MARK: - v1.0.166 屏变音频探针

    private var screenProbeWork: DispatchWorkItem?
    private var screenProbeSeq = 0

    /// 屏变后 3 秒的高频音频探针（0.15s 首检 + 0.25s × 11）。
    ///
    /// 为什么必须加：09-14 那三轮里前两轮屏变都安然存活，第三轮却「一条日志都没留下」。
    /// 在 persist 强制落盘之前（v1.0.166 已修），既可能是「0.5s 内被挂起」，
    /// 也可能是「日志跑了但没落盘」—— 两种可能指向完全相反的修法。
    /// 更致命的是另一个盲区：我们**从来没有记录过「会话是否还在本 App 手里」**——
    /// 因为 AVAudioSession 压根没有公开的 isActive 属性（CI #221 编译坐实）。
    /// 而「后台无音频输出 → 被挂起 → 被清杀」这条链的起点，正是会话被系统收走；
    /// 之前只能靠 `rate` / `timeControlStatus` 间接推断，而这两者在会话已被收走时
    /// 仍然可以保持 playing，是彻底的假阴性。
    /// 探针同时承担两件事：取证（把失活/死亡时刻压到 0.15s 精度）与抢救（发现失活立刻抢回）。
    func startScreenWakeAudioProbe() {
        screenProbeWork?.cancel()
        screenProbeSeq = 0
        scheduleScreenWakeProbeTick()
    }

    private func scheduleScreenWakeProbeTick() {
        guard screenProbeSeq < 12 else { return }
        // 首检 0.15s：要能区分「挂起发生在 0.15s 内」与「0.5s 之后」——
        // 后者意味着仍有抢救窗口（看门狗首检就在 0.5s）。
        let delay: Double = screenProbeSeq == 0 ? 0.15 : 0.25
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.screenProbeSeq += 1
            self.screenWakeProbeTick()
            self.scheduleScreenWakeProbeTick()
        }
        screenProbeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func screenWakeProbeTick() {
        // 每次探针都幂等地重新声明一次所有权 —— 「能否 setActive 成功」就是此刻
        // 会话是否还在本 App 手里的**实时判据**（AVAudioSession 无公开 isActive）。
        // 这一步本身就是抢回动作，与健康检查合二为一，不额外增加开销。
        let claimed = claimAudioSessionQuietly()
        Logger.beatAlive()
        Logger.persist("屏变音频探针 #\(screenProbeSeq)（会话可用=\(claimed ? 1 : 0) 率=\(String(format: "%.2f", player.rate)) 控制=\(playerTimeControlName) 后台剩余=\(backgroundRemainingText())）")
        guard claimed, player.rate > 0, player.timeControlStatus == .playing else {
            guard isPlaying || wasPlayingBeforeInterruption else { return }
            _ = ensureAudioSessionActive()
            player.play()
            refreshPlayKeepAlive()
            Logger.persist("屏变音频探针 #\(screenProbeSeq)：检测到音频失活，已重新抢占会话（会话可用=\(claimAudioSessionQuietly() ? 1 : 0)）")
            return
        }
    }

    /// 静默重新声明会话所有权（幂等）。成功 = 此刻会话归本 App；
    /// 抛错（典型 2003329396 = mediaserverd 正忙 / 已判给别的 App）= 已被收走。
    ///
    /// ⚠️ AVAudioSession **没有公开的 isActive 属性**（CI #221 编译坐实：
    /// `value of type 'AVAudioSession' has no member 'isActive'`）—— 这也是
    /// v1.0.165 之前三版日志里从来没有这一项的原因。「能否 setActive 成功」
    /// 是唯一可用的实时判据，且它同时就是抢回动作。
    private func claimAudioSessionQuietly() -> Bool {
        let s = AVAudioSession.sharedInstance()
        do {
            if s.category != .playback {
                try s.setCategory(.playback, mode: .default,
                                  options: [.allowBluetooth, .allowAirPlay])
            }
            try s.setActive(true)
            audioSessionActivated = true
            return true
        } catch {
            audioSessionActivated = false
            return false
        }
    }

    /// 自维护的会话激活标记。AVAudioSession 无公开 isActive，只能自己记账：
    /// 每次成功激活置 true、失败（mediaserverd 抢走/忙）置 false。
    private var audioSessionActivated = false

    /// 供 AppDelegate 在启动配置成功后同步标记
    func markAudioSessionActivated(_ v: Bool) { audioSessionActivated = v }

    /// 后台剩余执行时间：持有播放保活任务时系统返回 DBL_MAX（记为「无限」）；
    /// 一旦它开始变成有限值，说明保活已被系统收回、挂起进入倒计时。
    private func backgroundRemainingText() -> String {
        let r = UIApplication.shared.backgroundTimeRemaining
        return r >= 1e100 ? "无限" : String(format: "%.0fs", r)
    }

    /// 供悬浮窗侧在拆窗前调用：若会话已被系统收走，先抢回来再动窗口。
    ///
    /// 理由：拆窗会触发 SpringBoard 释放托管会话；若此时音频也处于失活态，
    /// App 就同时失去「可见 UI」与「音频输出」两项后台资格 —— 挂起几乎必然发生。
    /// 顺序必须是「先抢回会话，再拆窗」（与 v1.0.164 的「先保音频再动窗口」同源）。
    @discardableResult
    func reassertAudioSession() -> Bool {
        return ensureAudioSessionActive()
    }

    /// 确保音频会话处于激活状态（幂等，激活状态下调用无害）
    @discardableResult
    private func ensureAudioSessionActive() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default,
                                        options: [.allowBluetooth, .allowAirPlay])
            }
            try session.setActive(true)
            audioSessionActivated = true
            return true
        } catch {
            // 不再吞错误：mediaserverd 卡死 / 会话冲突时这里会抛，留下日志方便定位
            Logger.error("音频会话激活失败: \(error.localizedDescription)")
            audioSessionActivated = false
            return false
        }
    }

    /// 看门狗：中断 .began 后周期性检查。若播放器已脱离 .interrupted 但仍暂停
    /// （说明 .ended 通知被吞），主动接管恢复；仍在 .interrupted（来电/弹窗未关）
    /// 则避让并稍后重试。🚨 v1.0.122/123 提速：首检 3s→1.2s、重试 4s→2s、轮数 6→10
    /// （约 1.2s + 10×2s ≈ 21s，仍在 ~60s 恢复保活窗口内）——目标：熄屏点亮
    /// 1~2s 内续播；旧节奏（3s 首检 + 4s 重试）最快也要 3s+ 才恢复。
    private func scheduleInterruptionWatchdog(firstDelay: Double = 1.2) {
        interruptionWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.attemptInterruptionRecovery(retriesLeft: 10)
        }
        interruptionWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + firstDelay, execute: work)
    }

    private func attemptInterruptionRecovery(retriesLeft: Int) {
        guard retriesLeft > 0 else {
            endRecoveryKeepAlive()
            return
        }
        guard wasPlayingBeforeInterruption, !isPlaying else { return }
        // 已脱离中断但没人在播（timeControlStatus=.paused）→ .ended 被吞，主动接管；
        // 正在播/缓冲中则不处理。来电期间恢复尝试会静默失败（setActive 报错被吞），
        // 状态如实回滚，不会真正干扰通话。
        if player.timeControlStatus == .paused {
            Logger.persist("中断后播放未恢复（.ended 未送达），看门狗自动接管")
            recoverAfterInterruption(reason: "看门狗接管")
        }
        if !isPlaying, retriesLeft > 1 {
            let next = DispatchWorkItem { [weak self] in
                self?.attemptInterruptionRecovery(retriesLeft: retriesLeft - 1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: next)
        }
    }

    /// mediaserverd 重启（系统级媒体服务崩溃/复位）：会话反激活、播放器失效。
    /// 重建会话；若此前在播，自动重播当前歌（走完整取链链路）。
    @objc private func handleMediaServicesReset() {
        DispatchQueue.main.async {
            Logger.warn("mediaserverd 已重启，重建音频会话")
            self.endRecoveryKeepAlive()
            self.activationRetryWork?.cancel()
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default,
                                     options: [.allowBluetooth, .allowAirPlay])
            try? session.setActive(true)
            let shouldReplay = self.wasPlayingBeforeInterruption || self.isPlaying
            self.wasPlayingBeforeInterruption = false
            self.interruptionWatchdog?.cancel()
            guard shouldReplay, let song = self.currentSong else { return }
            self.isPlaying = false
            self.play(song: song, queue: self.playQueue)
        }
    }

    /// 音频路由变化：连上新输出设备（蓝牙耳机/车机）且此前在播 → 续播；
    /// 拔出耳机保持系统默认暂停（防外放尴尬），但记住播放意图
    @objc private func handleAudioRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
        DispatchQueue.main.async {
            switch reason {
            case .newDeviceAvailable:
                guard self.wasPlayingBeforeInterruption || self.isPlaying else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self = self, !self.isPlaying else { return }
                    self.recoverAfterInterruption(reason: "音频路由切换")
                }
            case .oldDeviceUnavailable:
                if self.isPlaying {
                    self.wasPlayingBeforeInterruption = true
                }
            default:
                break
            }
        }
    }

    // MARK: - 播放控制

    /// 播放一首歌
    func play(song: Song, queue: [Song]? = nil) {
        // v1.0.88：作废上一条还在路上的取链链路（其 completion 会因令牌不符被丢弃）
        playGeneration += 1
        playbackCommitted = false
        // v1.0.112：主动切歌 = 用户明确意图，清中断恢复标记
        wasPlayingBeforeInterruption = false
        interruptionWatchdog?.cancel()
        activationRetryWork?.cancel()
        endRecoveryKeepAlive()
        // v1.0.172：本首歌的取链总闸门（15s 未出声 → 自动跳下一首）
        schedulePlayableDeadline()
        if let queue = queue, !queue.isEmpty {
            playQueue = queue
            queueIndex = queue.firstIndex(where: { $0.id == song.id }) ?? 0
            saveQueueSnapshot()
        }

        postQueueChanged()
        currentSong = song
        currentSource = song.source
        isSwitchingSource = false

        // v1.0.88：立刻停掉旧歌。旧实现要等新歌取链链路（可能几十秒）走完才
        // replaceCurrentItem，期间上一首一直在响，体感就是「切歌慢半拍」。
        // 现在切歌瞬间静音，新歌就绪后无缝接上。
        player.pause()
        isPlaying = false
        currentTime = 0
        // v1.0.94：同步清零进度回调——否则新歌取链期间，播放页左侧时间还挂着
        // 上一首停下来的 currentTime，右侧却是新歌的 "--:--"，观感割裂
        onTimeChanged?(0, 0)

        onSongChanged?(song)
        notifyStateChanged()

        // v1.0.71：把当前播放写入「最近播放」歌单。play(song:) 是所有播放入口
        // 的汇聚点（手动播 / next / previous / 列表播完自动 next / playAll），
        // 在这里记一次就全覆盖。PlaylistStore.recordPlayed 内部做去重 + 上限裁剪。
        PlaylistStore.shared.recordPlayed(song)

        loadAndPlay { [weak self] success in
            guard let self = self else { return }
            if !success {
                // 明确反馈播放失败，而不是静默吞掉
                Logger.error("播放失败，源=\(self.currentSource)")
                self.notifyStateChanged()
            }
        }
    }

    /// 恢复播放
    func resume() {
        // v1.0.88：没有可恢复的播放项（刚切歌还在取链 / 上一首已因失败被摘除）时，
        // 不要把可能残留的旧音频放出来
        guard observedItem != nil else { return }
        // 🚨 v1.0.112：系统中断（尤其「恢复音乐？」弹窗型）后 session 处于反激活状态，
        // 且 .ended 可能不送达；不重新激活就 play() 会静默无声 —— 用户「点播放没反应」的真凶。
        ensureAudioSessionActive()
        player.play()
        isPlaying = true
        // v1.0.147：重新起播 → 重置停滞基准并恢复后台保活
        lastHeartbeatPosition = -1
        stallHitCount = 0
        refreshPlayKeepAlive()
        updateNowPlayingInfo()
        notifyStateChanged()
        verifyResumeStarted()
    }

    /// v1.0.112：0.8s 后核对播放是否真正起来了（不信任 isPlaying 标记，以
    /// AVPlayer.timeControlStatus 为准）。没起来 → 回滚状态 + 重新激活再试一次。
    private var resumeVerifyWorkItem: DispatchWorkItem?

    private func verifyResumeStarted() {
        resumeVerifyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isPlaying else { return }
            if self.player.timeControlStatus == .paused {
                Logger.warn("恢复播放未真正生效(timeControlStatus=.paused)，重新激活会话后重试")
                self.ensureAudioSessionActive()
                self.player.play()
                // 再给一次机会，若仍 paused 则如实回滚状态（UI 显示停止，看门狗可再接管）
                let retry = DispatchWorkItem { [weak self] in
                    guard let self = self, self.isPlaying else { return }
                    if self.player.timeControlStatus == .paused {
                        self.isPlaying = false
                        self.notifyStateChanged()
                        // 🚨 v1.0.115：续播两次都没起来 → 会话/播放器管线疑似卡死，
                        // 整链重建（重新取链 + 新 AVPlayerItem）做最终兜底。
                        // 10s 内只兜底一次，防失败循环。
                        if let song = self.currentSong,
                           Date().timeIntervalSince(self.lastRebuildReplayAt) > 10 {
                            self.lastRebuildReplayAt = Date()
                            Logger.warn("续播多次未生效，整链重建重播当前歌：\(song.name)")
                            self.play(song: song, queue: self.playQueue)
                        }
                    } else {
                        self.wasPlayingBeforeInterruption = false
                        self.interruptionWatchdog?.cancel()
                        self.endRecoveryKeepAlive()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: retry)
            } else {
                // 真正在播（或缓冲中）：中断恢复闭环完成
                self.wasPlayingBeforeInterruption = false
                self.interruptionWatchdog?.cancel()
                self.endRecoveryKeepAlive()
            }
        }
        resumeVerifyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// 暂停
    /// - parameter byUser: 是否「用户主动暂停」。
    ///   🚨 v1.0.165：中断（.began）导致的暂停**必须传 false**。
    ///   本方法原本的语义是「用户主动暂停 → 明确不需要后台保活 → 立刻释放」，
    ///   被 .began 复用后会把刚申请/仍在持的后台任务拆掉 —— App 变成
    ///   「已停止出声 + 无后台任务」，iOS 立即开始挂起倒计时，随后所有
    ///   恢复定时器（看门狗/激活重试/心跳）全部停摆，症状就是
    ///   「通知亮屏后音乐一直停着，要手动点播放」（命中率近 100%）。
    ///   默认 true：所有既有调用点（用户点击 / 控制中心暂停）行为不变。
    func pause(byUser: Bool = true) {
        player.pause()
        isPlaying = false
        // v1.0.173：用户/中断主动暂停 → 撤销起播确认，别在人家暂停时跳下一首
        cancelAudibleConfirm()
        // v1.0.147：用户主动暂停 = 明确不需要后台保活，立刻释放（并清零续期计数）
        // v1.0.165：中断暂停不释放 —— 保活交给 beginRecoveryKeepAlive / refreshPlayKeepAlive
        if byUser {
            endPlayKeepAlive()
            playKeepAliveRenewCount = 0
        }
        lastHeartbeatPosition = -1
        updateNowPlayingInfo()
        notifyStateChanged()
    }

    /// 切换播放/暂停
    func togglePlayPause() {
        // 用户手动操作 = 明确意图，清掉中断恢复标记（防看门狗违背用户意图反复拉起）
        wasPlayingBeforeInterruption = false
        interruptionWatchdog?.cancel()
        activationRetryWork?.cancel()
        endRecoveryKeepAlive()
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    /// 下一首
    func next() {
        guard !playQueue.isEmpty else { return }

        // queueIndex 可能因队列被替换而越界，先夹紧
        if queueIndex < 0 || queueIndex >= playQueue.count { queueIndex = 0 }

        switch playMode {
        case .random:
            queueIndex = Int.random(in: 0..<playQueue.count)
        default:
            queueIndex = (queueIndex + 1) % playQueue.count
        }

        play(song: playQueue[queueIndex])
    }

    /// 上一首
    func previous() {
        guard !playQueue.isEmpty else { return }

        // 如果播放超过3秒，回到开头
        if currentTime > 3 {
            seek(to: 0)
            return
        }

        if queueIndex < 0 || queueIndex >= playQueue.count { queueIndex = 0 }
        queueIndex = (queueIndex - 1 + playQueue.count) % playQueue.count
        play(song: playQueue[queueIndex])
    }

    // MARK: - 手动切换音源

    /// 手动把当前这首歌换到指定音源播放
    /// 逻辑：在目标音源里按「歌名 + 歌手」搜索并匹配，再取播放链接
    /// - Parameter completion: 是否成功（失败时 lastPlayError 有原因）
    func switchTo(source target: String, completion: @escaping (Bool) -> Void) {
        guard let song = currentSong else {
            completion(false)
            return
        }

        guard ScriptEngine.shared.hasHandler(for: target) else {
            lastPlayError = "\(ConfigStore.shared.displayName(for: target)) 脚本未加载"
            notifyStateChanged()
            completion(false)
            return
        }

        let targetName = ConfigStore.shared.displayName(for: target)
        Logger.info("手动切换音源 → \(targetName)")

        lastPlayError = "正在切换到 \(targetName)…"
        notifyStateChanged()

        // v1.0.88：手动换源同样作废旧的取链链路，并立刻停掉旧歌（与切歌一致，
        // 避免「点了换源，旧歌还响半天」的迟滞感）
        playGeneration += 1
        let generation = playGeneration
        playbackCommitted = false
        player.pause()
        isPlaying = false
        currentTime = 0
        // v1.0.94：换源同样清零进度回调（与切歌一致）
        onTimeChanged?(0, 0)

        // 借用 SourceSwitcher 的搜索+匹配+取链接流程，但只限定目标这一个源
        sourceSwitcher.findPlayable(
            name: song.name,
            singer: song.singer,
            excluding: Set(ConfigStore.shared.selectableSourceIds.filter { $0 != target }),
            quality: ConfigStore.shared.defaultQuality,
            interval: song.interval
        ) { [weak self] hit in
            guard let self = self else { return }
            DispatchQueue.main.async {
                // 用户在切换期间又点了别的歌 → 本次结果作废
                guard generation == self.playGeneration else { return }
                guard let hit = hit, let url = URL(string: hit.url) else {
                    self.lastPlayError = "\(targetName) 没有找到这首歌"
                    self.notifyStateChanged()
                    completion(false)
                    return
                }

                self.currentSource = hit.source
                self.currentSong = hit.song
                self.lastPlayError = nil
                self.duration = 0
                self.currentTime = 0
                self.onSongChanged?(hit.song)
                self.onTimeChanged?(0, 0)
                self.currentLyrics = []
                self.currentLyricIndex = -1
                self.onLyricsChanged?(-1, [])

                self.startPlayback(url: url, song: hit.song)
                completion(true)
            }
        }
    }

    /// 跳转
    ///
    /// 必须过滤 NaN / 无穷 —— 流媒体（chunked / indefinite duration）下
    /// `item.duration.seconds` 会是 NaN，若直接构造 CMTime 交给 AVPlayer.seek 会立即崩溃。
    /// 这是「排行榜点播放闪退」的直接原因之一。
    func seek(to time: Double) {
        let target = PlayerManager.sane(time)
        // 已知总时长时不允许越界
        let clamped = duration > 0 ? min(target, duration) : target
        let cmTime = CMTime(seconds: clamped, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        guard cmTime.isValid, !cmTime.isIndefinite else {
            Logger.warn("忽略无效的 seek 目标: \(time)")
            return
        }
        player.seek(to: cmTime) { [weak self] _ in
            self?.updateNowPlayingInfo()
        }
    }

    /// 把 NaN / ±Infinity / 负数统一压成 0，杜绝把脏值传给 AVPlayer 或锁屏信息中心
    static func sane(_ value: Double) -> Double {
        guard value.isFinite, value >= 0 else { return 0 }
        return value
    }

    /// 切换播放模式
    func togglePlayMode() {
        let allCases = PlayMode.allCases
        let currentIndex = allCases.firstIndex(of: playMode) ?? 0
        let nextIndex = (currentIndex + 1) % allCases.count
        playMode = allCases[nextIndex]
        notifyStateChanged()
    }

    // MARK: - 加载并播放

    /// 移除某播放项的 KVO 观察者（防止其释放后仍被观察而闪退）
    private func removeObservers(from item: AVPlayerItem) {
        item.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.status), context: nil)
        item.removeObserver(self, forKeyPath: #keyPath(AVPlayerItem.duration), context: nil)
    }

    private func loadAndPlay(completion: @escaping (Bool) -> Void) {
        guard let song = currentSong else {
            completion(false)
            return
        }

        // v1.0.88：本条取链链路的令牌。期间用户再切歌（令牌自增）则本链路全部作废。
        let generation = playGeneration

        // v1.0.78：标记当前音源是否为已知试用/赞助版（用于 readyToPlay 阶段兜底拦截）
        suspectCurrentSource = SourceGuard.isBlockedSource(currentSource) || SourceGuard.isBlockedSource(song.source)

        // 记录上一次播放错误，供播放页展示
        lastPlayError = nil

        // 切歌时必须把时间轴归零：残留的旧时长（或上一首的 NaN）
        // 会被 updateNowPlayingInfo / 进度条读到并引发崩溃
        duration = 0
        currentTime = 0
        onTimeChanged?(0, 0)

        // 清理旧歌词
        currentLyrics = []
        currentLyricIndex = -1
        onLyricsChanged?(-1, [])

        notifyStateChanged()

        // v1.0.90：内置源与 LX 兼容层「并行竞速」——旧版串行（内置源超时 10s 挂掉后
        // 才轮到洛雪脚本），同步歌的内置官方源经常失效，每次都白等十几秒。
        // 现在两路同时发出，先拿到有效链接的立即开播，另一路结果作废；
        // 两路都失败才进入自动换源链路。
        // 🚨 v1.0.161：songmid 已被历史 `%g` 污染（如 "3.32238e+09"）→ 直接取链必然
        // 失败（脚本的 /^\d+$/ 过不了、中转接口 404），白等十几秒后才落到换源。
        // 这里直接改走「全源搜索重匹配」，且 **不排除本源** —— 只在网易云上架的
        // 翻唱 / 烟嗓版，排掉本源就等于判死刑（用户实测的「无法播放」正是如此）。
        // 命中后回写曲库，下次即为正常直接取链。
        if song.hasSuspectSongmid {
            Logger.warn("LX PlayerManager: songmid 疑似损坏「\(song.songmid)」(\(song.source))，改用全源搜索重匹配")
            handlePlayFailure(song: song, reason: "音源ID异常，正在重新匹配",
                              generation: generation, completion: completion,
                              allowSameSource: true)
            return
        }

        let race = DualRace()
        let quality = ConfigStore.shared.defaultQuality
        let extra = song.meta ?? [:]

        let failToSwitch: (String) -> Void = { [weak self] reason in
            self?.handlePlayFailure(song: song, reason: reason, generation: generation, completion: completion)
        }

        // ① 内置源（ScriptEngine，官方平台脚本）
        // v1.0.174：非内置源（如 LX 专属的 kw/酷我）发内置请求必然「该音源脚本未加载」——
        // 每首歌都白发一次，还会让 DualRace 提前记一张失败票。这里直接跳过，只走 LX 通道。
        if ScriptEngine.shared.hasHandler(for: currentSource) {
        ScriptEngine.shared.getMusicUrl(
            source: currentSource,
            songId: song.songmid,
            quality: quality,
            extra: extra
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                // v1.0.88：切歌后旧链路结果一律作废
                guard generation == self.playGeneration else {
                    Logger.info("LX PlayerManager: 旧取链链路已作废（用户已切歌）")
                    return
                }
                if case .success(let url) = result,
                   !SourceGuard.isBlockedSource(self.currentSource),
                   !SourceGuard.isBlockedSource(song.source),
                   !SourceGuard.isForgedUrl(url),
                   let playUrl = URL(string: url) {
                    if race.settle(success: true) {
                        Logger.info("LX PlayerManager: 内置源竞速胜出 \(self.currentSource)")
                        self.startPlayback(url: playUrl, song: song)
                        completion(true)
                    }
                } else {
                    if case .failure(let error) = result {
                        Logger.error("获取播放链接失败[\(self.currentSource)]: \(error.localizedDescription)")
                    }
                    if race.settle(success: false) {
                        failToSwitch("该音源无法获取播放链接")
                    }
                }
            }
        }
        } else {
            Logger.info("LX PlayerManager: \(currentSource) 非内置音源，跳过内置取链（改由 LX 兼容层提供）")
            if race.settle(success: false) {
                failToSwitch("该音源无法获取播放链接")
            }
        }

        // ② LX 兼容层（洛雪社区脚本，首选脚本 dujia 已置顶且最先发出）
        if LXCompatEngine.shared.isPlatformAvailable(song.source) {
            LXCompatEngine.shared.getMusicUrl(
                platform: song.source,
                songId: song.songmid,
                quality: quality,
                extra: extra
            ) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    guard generation == self.playGeneration else { return }
                    if case .success(let url) = result,
                       !SourceGuard.isBlockedSource(song.source),
                       !SourceGuard.isForgedUrl(url),
                       let playUrl = URL(string: url) {
                        if race.settle(success: true) {
                            Logger.info("LX PlayerManager: LX竞速胜出 \(song.source)")
                            self.startPlayback(url: playUrl, song: song)
                            completion(true)
                        }
                    } else {
                        if race.settle(success: false) {
                            failToSwitch("该音源无法获取播放链接")
                        }
                    }
                }
            }
        } else {
            if race.settle(success: false) {
                failToSwitch("该音源无法获取播放链接")
            }
        }

        // v1.0.95：2.5s 宽限后仍无结果 → 提前启动跨源兜底（与直接取链并行，谁先有效谁播）。
        // 桌面端体感「源挂了 1 秒切其他源」，是因为它的兜底不等当前源超时；
        // 旧版要等本源竞速全部失败（最长 ~13s）才开始换源，坏源歌曲始终慢。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self, generation == self.playGeneration, !self.playbackCommitted else { return }
            Logger.info("LX PlayerManager: 直接取链 2.5s 未果，提前启动跨源兜底")
            self.handlePlayFailure(
                song: song,
                reason: "正在其他音源查找这首歌",
                generation: generation,
                completion: { _ in }
            )
        }
    }

    /// 真正把 item 挂上播放器
    private func startPlayback(url: URL, song: Song) {
        // v1.0.95：本代已开播（提前跨源兜底或直接取链先到者）→ 其余竞速结果作废
        guard !playbackCommitted else {
            Logger.warn("LX PlayerManager: 取链结果已弃用（本代已提交播放，歌=\(song.name) 源=\(currentSource)）")
            return
        }
        Logger.info("开始播放: \(song.name) - \(song.singer) [\(currentSource)] mid=\(song.songmid) url=\(url.absoluteString.prefix(110))")

        // v1.0.166：后台起播的音频资格确认（延后 1s）。
        // 09-14 的死亡序列是「后台取链（4 个并发 HTTP）→ 切歌 → 7s 后屏变 → 进程消失」。
        // 后台刚起播的头几秒是最脆弱的窗口：网络活动刚刚结束（系统给的后台宽限到期）、
        // 缓冲区尚未填满。这里确认一次会话是否真的落在本 App 手里，
        // 把「切歌后音频是否还活着」从推测变成可判读的证据。
        if UIApplication.shared.applicationState != .active {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self else { return }
                Logger.persist("后台起播音频确认（\(song.name)）：会话已激活=\(self.audioSessionActivated ? 1 : 0) 率=\(String(format: "%.2f", self.player.rate)) 控制=\(self.playerTimeControlName)")
            }
        }

        // v1.0.84：入口统一拦截 —— 覆盖「内置源 / LX 兼容层 / 自动换源」所有取链路径
        // （v1.0.90 起内置与 LX 并行竞速，两路的链接都经过这里）。命中已知试用/赞助版
        // 音源 id 或伪造链接时拒绝播放，交给 handlePlayFailure 换下一个候选源。
        let suspect = SourceGuard.isBlockedSource(currentSource)
            || SourceGuard.isBlockedSource(song.source)
            || SourceGuard.isForgedUrl(url.absoluteString)
        // 同步给 readyToPlay 的 duration<25s 兜底：换源/兜底链路同样启用短音频检测
        suspectCurrentSource = suspect
        if suspect {
            Logger.warn("LX PlayerManager: startPlayback 拦截试用音源链接 (\(currentSource) / \(url.absoluteString.prefix(60)))")
            if let song = currentSong {
                handlePlayFailure(song: song, reason: "该音源为试用/赞助版，已为你切换其他音源", completion: { _ in })
            }
            return
        }

        // v1.0.136：串歌防线 —— 该 URL 已绑定过其他歌曲 = 源端返回了默认/错误音频
        if let bound = committedUrlBindings[url.absoluteString], bound != song.songmid {
            Logger.persist("串歌防线：该 URL 已绑定其他歌曲(\(bound))，拦截 \(song.name) [\(currentSource)]")
            // v1.0.138：定位并惩罚返回错误音频的源（10 分钟内排到同平台队尾）
            LXCompatEngine.shared.penalizeLastWinner(platform: song.source,
                                                     reason: "返回过已绑定其他歌曲的URL")
            handlePlayFailure(song: song, reason: "音源返回了错误音频，已自动切换其他音源",
                              completion: { _ in })
            return
        }

        // v1.0.94：时长一致性预检 —— 桌面同步歌带权威时长（interval）。音源对某个
        // songmid 直接返回错音频（翻唱/错版顶号）是链接层检测不到的盲区，但音频
        // 时长会露馅（错版与目标普遍差几十秒）。出声前用 AVURLAsset 探时长，
        // 偏差超过 max(12s, 目标10%) → 拦截并走换源链；拿不到时长则放行不卡。
        if song.interval > 0 {
            verifyDurationThenStart(url: url, song: song)
            return
        }
        commitStartPlayback(url: url, song: song)
    }

    /// v1.0.94：出声前时长校验。4 秒内探不到时长就放行（宁慢勿卡）。
    private func verifyDurationThenStart(url: URL, song: Song) {
        let generation = playGeneration
        let expected = TimeInterval(song.interval)
        let tolerance = max(12.0, expected * 0.10)
        let asset = AVURLAsset(url: url)
        var finished = false
        let decide: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                guard let self = self, generation == self.playGeneration else { return }
                if ok {
                    self.commitStartPlayback(url: url, song: song)
                } else {
                    Logger.warn("LX PlayerManager: 音频时长与目标不符（目标 \(Int(expected))s），拦截错版音频并换源")
                    LXCompatEngine.shared.penalizeLastWinner(platform: song.source,
                                                             reason: "返回过时长不符的音频")
                    self.handlePlayFailure(
                        song: song,
                        reason: "音源返回的音频与歌曲时长不符，已拦截并尝试其他音源",
                        generation: generation,
                        completion: { _ in }
                    )
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { decide(true) }
        asset.loadValuesAsynchronously(forKeys: ["duration"]) {
            var error: NSError?
            let status = asset.statusOfValue(forKey: "duration", error: &error)
            let d = status == .loaded ? CMTimeGetSeconds(asset.duration) : -1
            DispatchQueue.main.async {
                if d.isFinite && d > 0 {
                    decide(abs(d - expected) <= tolerance)
                } else {
                    decide(true)
                }
            }
        }
    }

    /// v1.0.138：绑定表持久化（UserDefaults），App 重启后毒 URL 仍会被拦截
    private func loadCommittedUrlBindings() {
        let d = UserDefaults.standard.dictionary(forKey: Self.urlBindingMapKey) as? [String: String] ?? [:]
        committedUrlBindings = d
        var order = UserDefaults.standard.stringArray(forKey: Self.urlBindingOrderKey) ?? []
        order = order.filter { d[$0] != nil }
        if order.count > Self.urlBindingCapacity {
            let dropKeys = Array(order.prefix(order.count - Self.urlBindingCapacity))
            order.removeFirst(order.count - Self.urlBindingCapacity)
            for k in dropKeys { committedUrlBindings.removeValue(forKey: k) }
        }
        committedUrlOrder = order
    }

    private func saveCommittedUrlBindings() {
        UserDefaults.standard.set(committedUrlBindings, forKey: Self.urlBindingMapKey)
        UserDefaults.standard.set(committedUrlOrder, forKey: Self.urlBindingOrderKey)
    }

    // MARK: - v1.0.140 被杀续播快照

    private static let lastPlaySnapshotKey = "moshou_lastplay_snapshot_v1"
    /// v1.0.169：正在播放队列（独立于上面的轻量快照，原因见 saveQueueSnapshot）
    private static let playQueueSnapshotKey = "moshou_playqueue_v1"
    /// 队列持久化上限（首）。超大歌单（几千首）整条塞进 UserDefaults 会把每次
    /// 写盘拖到几十 KB 以上；截断只影响「被杀后还能往回翻多少」，不影响续播。
    private static let playQueueSnapshotLimit = 1000
    /// 续播 seek 目标（commitStartPlayback 挂上 item 后一次性消费）
    private var pendingResumeSeek: TimeInterval?

    /// 随心跳/开播持久化：正在播的歌 + 进度。进程被系统清杀后音乐不会静默丢场，
    /// 用户重新打开 App 时按快照自动接续。
    private func savePlaybackSnapshot() {
        guard isPlaying, let song = currentSong else { return }
        let songB64 = (try? JSONEncoder().encode(song).base64EncodedString()) ?? ""
        guard !songB64.isEmpty else { return }
        let snap: [String: Any] = [
            "song": songB64,
            "position": currentTime,
            // v1.0.169：只存下标（一个 Int），队列本体另存 —— 心跳每 10s 跑一次，
            // 把整条队列塞进来等于每 10s 重写一次几十 KB 的 blob。
            "queueIndex": queueIndex,
            "ts": Date().timeIntervalSince1970
        ]
        UserDefaults.standard.set(snap, forKey: Self.lastPlaySnapshotKey)
    }

    /// v1.0.169：把「正在播放队列」单独落盘。
    ///
    /// 为什么必须独立存、且只在内容变化时写：续播快照（savePlaybackSnapshot）是
    /// 10s 心跳粒度的，而队列常常有几百首（几十~几百 KB）—— 若跟心跳一起写，
    /// 每 10s 就要 fsync 一次大 blob，等于给自己制造 I/O 压力（后台更容易被杀）。
    /// 队列内容只在 playAll / addToQueue / clearQueue / remove / move / 换队列开播
    /// 时变，这些动作低频；心跳快照只带一个 Int 下标就够了。
    private func saveQueueSnapshot() {
        let slice = playQueue.count > Self.playQueueSnapshotLimit
            ? Array(playQueue.prefix(Self.playQueueSnapshotLimit)) : playQueue
        let list = slice.compactMap { try? JSONEncoder().encode($0).base64EncodedString() }
        UserDefaults.standard.set(list, forKey: Self.playQueueSnapshotKey)
        UserDefaults.standard.synchronize()
    }

    private func loadQueueSnapshot() -> [Song] {
        guard let list = UserDefaults.standard.array(forKey: Self.playQueueSnapshotKey) as? [String] else { return [] }
        return list.compactMap { b64 -> Song? in
            guard let data = Data(base64Encoded: b64) else { return nil }
            return try? JSONDecoder().decode(Song.self, from: data)
        }
    }

    /// v1.0.140：进程被系统强制终止后用户重新打开 App → 自动接续上一首（快照进度 seek）。
    /// 仅在「本次启动检测到上次异常收尾」且快照 6 小时内时触发（ AppDelegate 调用）。
    func autoResumeLastPlaybackAfterKill() {
        guard currentSong == nil, !playbackCommitted else { return }
        guard let snap = UserDefaults.standard.dictionary(forKey: Self.lastPlaySnapshotKey),
              let b64 = snap["song"] as? String, !b64.isEmpty,
              let data = Data(base64Encoded: b64),
              let song = try? JSONDecoder().decode(Song.self, from: data) else { return }
        let ts = snap["ts"] as? Double ?? 0
        guard Date().timeIntervalSince1970 - ts < 6 * 3600 else { return }
        let pos = snap["position"] as? Double ?? 0
        Logger.persist("自动续播：上次被杀于播放 \(song.name) - \(song.singer)，从 \(Int(pos))s 接续")
        if pos > 8 { pendingResumeSeek = pos }
        // 🚨 v1.0.169：此前只播单曲 —— 队列是进程内变量，被杀后随之蒸发，
        // 于是「正在播放」列表只剩这一首，播完就断（用户原话：「播放列表就清空了，
        // 只剩停止前播放的那首歌，应该是继续播放之前的那个清单」）。
        // 被杀对 sideload App 是常态（后台寿命天花板），正确姿势不是
        //「再想办法不被杀」，而是**让被杀无感**：队列随快照一起活过来。
        let savedQueue = loadQueueSnapshot()
        if !savedQueue.isEmpty {
            play(song: song, queue: savedQueue)
            // play(song:queue:) 用 song.id 反查下标；队列里若有同名重复曲目会落到
            // 第一条，这里用快照里存的下标校正回去（更贴近被杀前的真实位置）。
            if let qi = snap["queueIndex"] as? Int, qi >= 0, qi < playQueue.count {
                queueIndex = qi
            }
            postQueueChanged()
            Logger.persist("自动续播：队列已恢复 \(playQueue.count) 首（当前下标 \(queueIndex)），播完自动接下一首")
        } else {
            play(song: song)
            Logger.persist("自动续播：无可恢复队列（快照仅单曲），播完即止")
        }
    }

    private func commitStartPlayback(url: URL, song: Song) {
        // v1.0.95：标记本代已开播；清掉兜底阶段挂出的过渡性错误提示
        playbackCommitted = true
        // v1.0.172：已经出声 → 撤销本首的取链超时闸门，并清零连续跳过计数
        cancelPlayableDeadline()
        consecutiveSkipCount = 0
        // v1.0.173：链接挂上去只是「提交」，404 / 防盗链 / 缓冲挂死照样没声音 —— 再给 15s
        playbackAudible = false
        scheduleAudibleConfirm()
        // v1.0.136：记录 URL -> songmid 绑定（串歌防线的判定依据，保留最近 8 条）
        let urlKey = url.absoluteString
        if let idx = committedUrlOrder.firstIndex(of: urlKey) {
            committedUrlOrder.remove(at: idx)
        }
        committedUrlOrder.append(urlKey)
        if committedUrlOrder.count > Self.urlBindingCapacity {
            committedUrlBindings.removeValue(forKey: committedUrlOrder.removeFirst())
        }
        committedUrlBindings[urlKey] = song.songmid
        saveCommittedUrlBindings()
        // v1.0.140：开播即更新续播快照（心跳是 10s 粒度，切歌后立刻被杀也接得上）
        savePlaybackSnapshot()
        lastPlayError = nil
        // 先移除上一个播放项的观察者，避免其释放后被观察而崩溃
        if let old = observedItem {
            removeObservers(from: old)
        }

        let item = AVPlayerItem(url: url)

        // 在 addObserver 之前先把 observedItem 指向新项：
        // 这样 .initial 同步 KVO 也能正确命中「当前项」判定。
        observedItem = item

        item.addObserver(
            self,
            forKeyPath: #keyPath(AVPlayerItem.status),
            options: [.new, .initial],
            context: nil
        )
        item.addObserver(
            self,
            forKeyPath: #keyPath(AVPlayerItem.duration),
            options: [.new],
            context: nil
        )

        player.replaceCurrentItem(with: item)
        // v1.0.141：均衡器/频谱 tap（异步等音轨就绪后挂载，失败静默透传）
        // v1.0.144：audioMix 播放中设置不会生效，挂载完成后 seek 强制重渲染
        AudioEqualizer.shared.onMounted = { [weak self] in self?.applyEqSeek() }
        AudioEqualizer.shared.attachIfNeeded(to: item)
        // v1.0.112：开播前确保会话激活（mediaserverd 重启/中断后 session 可能仍反激活）
        ensureAudioSessionActive()
        player.play()
        // v1.0.140：被杀续播 seek（快照进度 >8s 才恢复，避免开头重放）
        if let target = pendingResumeSeek {
            pendingResumeSeek = nil
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        }
        isPlaying = true
        updateNowPlayingInfo()
        fetchLyrics()
        fetchArtwork()
        notifyStateChanged()
        verifyResumeStarted()
    }

    // MARK: - v1.0.144 均衡器即时挂载

    /// audioMix 挂载完成后 seek 到当前进度，强制音频管线重渲染（否则播放中挂的 tap 不生效）
    private func applyEqSeek() {
        guard observedItem != nil else { return }
        let t = player.currentTime()
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        Logger.info("audioMix 已生效（seek 强制重渲染）")
    }

    /// 均衡器开关切换后立即重新挂载当前音轨（无需切歌）
    func remountEqualizer() {
        guard let item = observedItem else { return }
        AudioEqualizer.shared.onMounted = { [weak self] in self?.applyEqSeek() }
        AudioEqualizer.shared.attachIfNeeded(to: item)
        // v1.0.146：关闭路径不会触发 mount 回调（audioMix 被清空），这里也 seek 一次 ——
        // 实测 audioMix 的增删都要 seek 才真正生效，否则关掉后仍在滤音
        applyEqSeek()
        Logger.info("均衡器：重新挂载当前音轨（免切歌生效）")
    }

    /// 把音源返回的原始报错转成更易读的中文
    private func friendlyReason(_ raw: String) -> String {
        if raw.contains("仅") && (raw.contains("客户端") || raw.contains("App") || raw.contains("手机端")) {
            return "该歌曲需对应音乐客户端才能播放，已为你尝试其他音源"
        }
        if raw.contains("应用市场") || raw.contains("超低价") {
            return "该歌曲暂无法在本机音源播放，已为你尝试其他音源"
        }
        return raw
    }

    /// 播放失败统一处理：按设置决定是否自动换源
    private func handlePlayFailure(
        song: Song,
        reason: String,
        generation: Int? = nil,
        completion: @escaping (Bool) -> Void,
        allowSameSource: Bool = false
    ) {
        // v1.0.88：切歌后旧失败链路不再换源（generation 为 nil 的调用点来自
        // readyToPlay 短音频兜底等「当前歌仍然有效」的场景，不受限）
        if let generation = generation, generation != playGeneration { return }
        // v1.0.172：generation 为 nil 的调用点（KVO 兜底等）用当前令牌兜底，
        // 让「自动跳下一首」同样受切歌作废保护（不会跳到一半又被旧链路拽回）。
        let gen = generation ?? playGeneration

        let reason = friendlyReason(reason)
        let sourceName = ConfigStore.shared.displayName(for: currentSource)

        guard ConfigStore.shared.autoSwitchSource, !isSwitchingSource else {
            lastPlayError = "\(sourceName)：\(reason)"
            isPlaying = false
            notifyStateChanged()
            completion(false)
            return
        }

        isSwitchingSource = true
        lastPlayError = "\(sourceName) 失败，正在尝试其他音源…"
        notifyStateChanged()

        // v1.0.161：songmid 损坏时允许「本源重匹配」（用歌名+歌手搜本源、拿到正确 id）。
        let excluded: Set<String> = allowSameSource ? [] : [currentSource]
        sourceSwitcher.findPlayable(
            name: song.name,
            singer: song.singer,
            excluding: excluded,
            quality: ConfigStore.shared.defaultQuality,
            interval: song.interval
        ) { [weak self] hit in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.isSwitchingSource = false

                // v1.0.88：换源期间用户又切了歌 → 本次结果作废
                if let generation = generation, generation != self.playGeneration { return }

                guard let hit = hit, let playUrl = URL(string: hit.url) else {
                    self.lastPlayError = "\(sourceName)：\(reason)（其他音源也未找到）"
                    self.isPlaying = false
                    // v1.0.88：彻底失败时把旧音频从播放器上摘掉——否则播放页显示的
                    // 是新歌、点播放键 resume 的却是上一首的音频（名实不符）。
                    if let old = self.observedItem {
                        self.removeObservers(from: old)
                        self.observedItem = nil
                    }
                    self.player.replaceCurrentItem(with: nil)
                    self.notifyStateChanged()
                    // v1.0.172：所有候选音源都没有这首歌 → 不用死等 15s 闸门，
                    // 短暂展示错误提示后自动跳下一首（开关/队列长度/连续次数三重保护）
                    self.scheduleAutoSkip(delay: 1.2, reason: "所有音源都没有这首歌", generation: gen)
                    completion(false)
                    return
                }

                // 换源成功：切换当前源与当前歌曲元数据（songmid 属于新源）
                // v1.0.83：用 withDisplay 保留「歌单里的原名/歌手」展示，播放链接仍是
                // 新源匹配到的版本——否则换到 live/翻唱版时播放页名字也跟着变，用户
                // 会误以为播错了歌。id/songmid 保持新源版本不变（后续切歌/收藏以它为准）。
                let displaySong = hit.song.withDisplay(name: song.name, singer: song.singer)
                self.currentSource = hit.source
                self.currentSong = displaySong
                self.lastPlayError = nil
                self.onSongChanged?(displaySong)

                let newName = ConfigStore.shared.displayName(for: hit.source)
                Logger.info("已自动换源到 \(newName)（保留原名显示）")

                // v1.0.161：曲库里这条 songmid 是坏的 → 用刚匹配到的正确身份**就地回写**，
                // 下次直接取链（不再走搜索重匹配的慢路径）。
                // 只在「同源重匹配」时回写：跨源命中会改变歌曲的平台归属，不悄悄改用户的库。
                if song.hasSuspectSongmid, hit.source == song.source {
                    let repaired = Song(id: Song.makeId(source: hit.source, songmid: hit.song.songmid),
                                        name: song.name, singer: song.singer, source: hit.source,
                                        songmid: hit.song.songmid, albumName: song.albumName,
                                        albumId: song.albumId, imgUrl: song.imgUrl,
                                        quality: song.quality, interval: song.interval,
                                        meta: hit.song.meta)
                    let n = PlaylistStore.shared.replaceSongIdentity(oldId: song.id, with: repaired)
                    Logger.persist("曲库修复：songmid「\(song.songmid)」→「\(hit.song.songmid)」（命中 \(n) 处）")
                }

                self.startPlayback(url: playUrl, song: displaySong)
                completion(true)
            }
        }
    }

    // MARK: - v1.0.172 取链超时闸门（15s 匹配不到可播放音源 → 自动跳下一首）

    /// 给本代取链链路（直接取链 + 2.5s 提前跨源兜底 + 自动换源）挂一个硬上限。
    /// 每次 play() 重新计时；playGeneration 自增（用户切歌）会自动作废旧闸门。
    private func schedulePlayableDeadline() {
        playableDeadlineWork?.cancel()
        cancelAudibleConfirm()
        let generation = playGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard generation == self.playGeneration, !self.playbackCommitted else { return }
            guard let song = self.currentSong else { return }
            Logger.persist("取链超时闸门：超过 \(Int(Self.playableDeadline)) 秒仍未匹配到可播放音源（\(song.name) - \(song.singer)），自动跳下一首")
            self.skipUnplayable(reason: "取链超时", song: song)
        }
        playableDeadlineWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.playableDeadline, execute: work)
    }

    private func cancelPlayableDeadline() {
        playableDeadlineWork?.cancel()
        playableDeadlineWork = nil
    }

    /// v1.0.173 起播确认：commitStartPlayback 之后 15s 内时间轴没有推进 → 视为起播失败。
    /// 覆盖「拿到链接但 404 / 防盗链 / 缓冲挂死」这条 v1.0.172 完全没管到的路径
    /// （它的判据是 !playbackCommitted，链接一挂上就撤销了闸门）。
    private func scheduleAudibleConfirm() {
        audibleConfirmWork?.cancel()
        let generation = playGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard generation == self.playGeneration, !self.playbackAudible else { return }
            guard let song = self.currentSong else { return }
            Logger.persist("起播确认超时：链接已挂上但 15 秒没有声音（\(song.name) - \(song.singer)，源=\(self.currentSource)，控制=\(self.playerTimeControlName)），自动跳下一首")
            self.skipUnplayable(reason: "起播超时", song: song)
        }
        audibleConfirmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.playableDeadline, execute: work)
    }

    private func cancelAudibleConfirm() {
        audibleConfirmWork?.cancel()
        audibleConfirmWork = nil
    }

    /// 明确失败（所有候选音源都没找到）时用：短暂展示错误后提前跳，不必死等到 15s。
    private func scheduleAutoSkip(delay: TimeInterval, reason: String, generation: Int) {
        cancelPlayableDeadline()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, !self.playbackCommitted else { return }
            guard generation == self.playGeneration, let song = self.currentSong else { return }
            Logger.persist("无可播放音源（\(reason)）：\(song.name) - \(song.singer)，自动跳下一首")
            self.skipUnplayable(reason: reason, song: song)
        }
    }

    /// 自动跳下一首。三重保护：设置开关 / 队列长度 / 连续次数上限。
    /// ⚠️ 上限是必须的：整队都是坏歌时若无限 next()，会对每个源疯狂刷请求并刷屏日志。
    private func skipUnplayable(reason: String, song: Song) {
        cancelPlayableDeadline()
        cancelAudibleConfirm()
        guard ConfigStore.shared.autoSkipUnplayable else {
            Logger.info("自动跳下一首已关闭，保持当前歌曲（原因：\(reason)）")
            return
        }
        guard playQueue.count > 1 else {
            Logger.info("自动跳下一首跳过执行：队列只有这一首歌（\(song.name)）")
            return
        }
        let limit = min(playQueue.count, 8)
        guard consecutiveSkipCount < limit else {
            consecutiveSkipCount = 0
            Logger.persist("自动跳下一首已达上限：连续 \(limit) 首都找不到可播放音源，停止继续跳")
            lastPlayError = "连续多首歌都找不到可播放音源，已停止自动跳过"
            isPlaying = false
            notifyStateChanged()
            return
        }
        consecutiveSkipCount += 1
        Logger.persist("自动跳下一首：第 \(consecutiveSkipCount) 次连续跳过（原因：\(reason)，原歌 \(song.name)）")
        next()
    }

    // MARK: - KVO

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard let item = object as? AVPlayerItem else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }

        // KVO 可能由 AVFoundation 在后台线程回调，而切歌时会改写 observedItem（主线程）。
        // 统一把「身份判定 + 处理」派发到主线程，杜绝跨线程读写 observedItem 造成的独占访问崩溃。
        let handle: () -> Void = { [weak self] in
            guard let self = self, item === self.observedItem else { return }

            if keyPath == #keyPath(AVPlayerItem.status) {
                switch item.status {
                case .readyToPlay:
                    let dur = PlayerManager.sane(item.duration.seconds)
                    // v1.0.195（P0）：试听片段检测。
                    // 旧逻辑只对 suspectCurrentSource 生效且硬阈值 <25s —— 聚合源返回的
                    // 40s / 45s / 60s 试听片段全部漏网，播完片段才停（用户实感「40多秒断」）。
                    // 新判据用「音频真实时长 vs 歌曲权威时长 song.interval」：
                    //   - 只对权威时长 >=60s 的歌判定（真·短曲/铃声不误伤）
                    //   - dur < interval*0.6 或 dur 比 interval 短 15s 以上 → 判为试听片段
                    // 🚨 关键：readyToPlay 阶段 playbackCommitted 已为 true，换源必经的
                    //    startPlayback 有 `guard !playbackCommitted`，不撤销则换源静默失败 ——
                    //    这正是旧 <25s 兜底形同虚设的根因。
                    if let song = self.currentSong, dur > 0, song.interval >= 60 {
                        let shortByRatio = dur < Double(song.interval) * 0.6
                        let shortByGap = Double(song.interval) - dur > 15
                        if shortByRatio || shortByGap {
                            Logger.warn("LX PlayerManager: 检测到试听片段(\(Int(dur))s vs 权威\(song.interval)s)，换源 [\(self.currentSource)]")
                            // P1：给返回试听片段的源记一笔，10 分钟内排到换源队尾
                            SourceSwitcher.shared.penalizeSource(
                                self.currentSource,
                                reason: "返回试听片段(\(Int(dur))s/权威\(song.interval)s)"
                            )
                            self.suspectCurrentSource = false
                            self.player.pause()
                            self.playbackCommitted = false
                            self.playbackAudible = false
                            self.cancelAudibleConfirm()
                            self.handlePlayFailure(song: song, reason: "音源返回试听片段，已切换其他音源", completion: { _ in })
                            return
                        }
                    }
                    // v1.0.78 保留：已知试用音源的极短 TTS 音频（<25s）仍立即拦截
                    if self.suspectCurrentSource, dur > 0, dur < 25 {
                        Logger.warn("LX PlayerManager: 检测到试用音源短音频(\(dur)s)，换源")
                        self.suspectCurrentSource = false
                        self.player.pause()
                        self.playbackCommitted = false
                        self.playbackAudible = false
                        self.cancelAudibleConfirm()
                        if let song = self.currentSong {
                            self.handlePlayFailure(song: song, reason: "试用音源，已切换其他音源", completion: { _ in })
                        }
                        return
                    }
                    self.duration = dur
                    self.onTimeChanged?(self.currentTime, self.duration)
                case .failed:
                    let reason = item.error?.localizedDescription ?? "链接无法播放"
                    Logger.error("播放项状态失败: \(reason)")
                    // v1.0.173：本代提交的播放项已彻底失败 → 撤销提交标记。
                    // 不撤销的话，之后换源/竞速拿到的新链接全被 startPlayback 的
                    // `guard !playbackCommitted` 拦掉，这首歌就永久卡在 waiting。
                    self.playbackCommitted = false
                    // v1.0.174：拿到链接却播不出来（404 / 防盗链 / 死链）的源必须付出代价 ——
                    // 记入短时冷却，换源时排到队尾，否则下一首还会先撞同一个坏源。
                    SourceSwitcher.shared.penalizeSource(self.currentSource, reason: reason)
                    // 关键：失败时把时间轴清零，否则残留 NaN 会在下一次
                    // updateNowPlayingInfo / 进度条计算时引发崩溃
                    self.duration = 0
                    self.currentTime = 0
                    self.isPlaying = false
                    self.onTimeChanged?(0, 0)

                    if let song = self.currentSong {
                        // 链接拿到了但播不动（防盗链/地域限制/试听片段失效）→ 同样尝试换源
                        self.handlePlayFailure(song: song, reason: "链接无法播放") { _ in }
                    } else {
                        self.lastPlayError = "播放器无法播放该链接（可能源失效或地域限制）"
                        self.notifyStateChanged()
                    }
                default:
                    break
                }
            } else if keyPath == #keyPath(AVPlayerItem.duration) {
                self.duration = PlayerManager.sane(item.duration.seconds)
                // v1.0.76：duration 首次确定时把真实值推给锁屏 / 控制中心，
                // 否则 MPMediaItemPropertyPlaybackDuration 一直停在 0，
                // 锁屏进度条会「卡死不动」且无法拖动快进（系统无 duration 无法映射 scrub）。
                if self.duration > 0 {
                    Logger.info("LX PlayerManager: nowPlaying duration pushed")
                    self.updateNowPlayingInfo()
                }
                self.onTimeChanged?(self.currentTime, self.duration)
            }
        }

        if Thread.isMainThread {
            handle()
        } else {
            DispatchQueue.main.async { handle() }
        }
    }

    // MARK: - 时间更新

    private func handleTimeUpdate(_ time: CMTime) {
        currentTime = PlayerManager.sane(time.seconds)

        // v1.0.173：时间轴真的推进了才算「出声」，起播确认到此为止
        if currentTime > 0.3 && !playbackAudible {
            playbackAudible = true
            cancelAudibleConfirm()
        }

        // 更新锁屏信息（NaN 会让 MPNowPlayingInfoCenter 抛异常，必须过滤）
        if isPlaying {
            var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyPlaybackRate] = 1.0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }

        onTimeChanged?(currentTime, duration)
        NotificationCenter.default.post(
            name: .playerTimeChanged,
            object: nil,
            userInfo: ["current": currentTime, "duration": duration]
        )
        updateLyrics()
    }

    // MARK: - 歌词

    private func fetchLyrics() {
        guard let song = currentSong else { return }

        // v1.0.124：换歌先清空旧歌词并广播（否则拉词期间悬浮窗残留上一首的句子）
        currentLyrics = []
        currentLyricIndex = -1
        NotificationCenter.default.post(name: .lyricsLoaded, object: nil)

        ScriptEngine.shared.getLyrics(
            source: currentSource,
            songId: song.songmid,
            extra: song.meta ?? [:]
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }

                if case .success(let lrcText) = result, !lrcText.isEmpty {
                    self.currentLyrics = LRCParser.parse(lrcText)
                    self.currentLyricIndex = -1
                    self.onLyricsChanged?(-1, self.currentLyrics)
                    Logger.info("歌词加载完成: \(self.currentLyrics.count) 行")
                } else {
                    Logger.warn("无歌词")
                    self.currentLyrics = []
                }
                // v1.0.124：歌词状态落定，通知悬浮窗刷新（新歌第一句 / 歌名占位）
                NotificationCenter.default.post(name: .lyricsLoaded, object: nil)
            }
        }
    }

    private func updateLyrics() {
        guard !currentLyrics.isEmpty else { return }

        if let newIndex = LRCParser.findCurrentIndex(at: currentTime, in: currentLyrics) {
            if newIndex != currentLyricIndex {
                currentLyricIndex = newIndex
                onLyricsChanged?(newIndex, currentLyrics)

                // 通知悬浮歌词（带 index，供三行歌词取上/下句）
                NotificationCenter.default.post(
                    name: .lyricsLineChanged,
                    object: currentLyrics[newIndex],
                    userInfo: ["index": newIndex]
                )
            }
        }
    }

    // MARK: - 封面

    private func fetchArtwork() {
        guard let song = currentSong else { return }

        if let imgUrl = song.imgUrl, !imgUrl.isEmpty {
            loadArtwork(from: imgUrl)
        } else {
            // 搜索结果无封面时，通过音源脚本获取
            ScriptEngine.shared.getPic(
                source: song.source,
                songId: song.songmid,
                extra: song.meta ?? [:]
            ) { [weak self] result in
                if case .success(let url) = result, !url.isEmpty {
                    DispatchQueue.main.async {
                        self?.loadArtwork(from: url)
                    }
                }
            }
        }
    }

    private func loadArtwork(from urlString: String) {
        NetworkManager.shared.loadImage(url: urlString) { [weak self] data in
            guard let data = data, let image = UIImage(data: data) else { return }
            // v1.0.144：NetworkManager 回调在后台线程 —— currentArtwork / nowPlayingInfo /
            // artworkLoaded 通知一律回主线程（后台线程直调 UIKit 会随机闪退）
            DispatchQueue.main.async {
                self?.currentArtwork = image

                var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(
                    boundsSize: image.size
                ) { _ in image }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info

                // 通知 UI 更新封面
                NotificationCenter.default.post(
                    name: .artworkLoaded,
                    object: image
                )
            }
        }
    }

    // MARK: - 锁屏信息

    private func updateNowPlayingInfo() {
        guard let song = currentSong else { return }

        // 所有时间值必须是有限数 —— 传 NaN 给锁屏信息中心会直接崩溃
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.name,
            MPMediaItemPropertyArtist: song.singer,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: PlayerManager.sane(currentTime),
            MPMediaItemPropertyPlaybackDuration: PlayerManager.sane(duration),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]

        if let album = song.albumName {
            info[MPMediaItemPropertyAlbumTitle] = album
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - 远程控制

    private func setupRemoteCommand() {
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.addTarget { [weak self] _ in
            self?.resume()
            return .success
        }

        cc.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }

        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause()
            return .success
        }

        cc.nextTrackCommand.addTarget { [weak self] _ in
            self?.next()
            return .success
        }

        cc.previousTrackCommand.addTarget { [weak self] _ in
            self?.previous()
            return .success
        }

        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent {
                self?.seek(to: event.positionTime)
            }
            return .success
        }
    }

    // MARK: - 播放结束

    @objc private func playerItemDidReachEnd(_ notification: Notification) {
        handlePlaybackEnded(reason: "播放结束通知")
    }

    // MARK: - 自动切歌（v1.0.103 加保险丝）

    /// 上次自动切歌的时间，用于 2 秒内防重复触发（通知 + 保险丝可能同时到达）
    private var lastAutoAdvanceAt: Date?
    private var endFuseTimer: Timer?

    /// 每秒检查一次「已经播到结尾，但 AVPlayerItemDidPlayToEndTime 没送达」的情况。
    /// 部分音源（尤其是换源得到的流）播完不发送结束通知，旧版就会「播完停住不下一首」。
    private func startPlaybackEndFuse() {
        guard endFuseTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkPlaybackEndFuse()
        }
        RunLoop.main.add(timer, forMode: .common)
        endFuseTimer = timer
    }

    private func checkPlaybackEndFuse() {
        guard isPlaying, duration > 1 else { return }
        guard duration - currentTime <= 0.8 else { return }
        // 网络缓冲导致的暂停不算播完，避免误切
        if let item = player.currentItem, player.rate == 0, !item.isPlaybackLikelyToKeepUp { return }
        handlePlaybackEnded(reason: "结尾保险丝")
    }

    /// 自动切歌统一入口
    private func handlePlaybackEnded(reason: String) {
        if let last = lastAutoAdvanceAt, Date().timeIntervalSince(last) < 2 {
            Logger.info("自动切歌：2 秒内已处理，忽略重复触发（\(reason)）")
            return
        }
        lastAutoAdvanceAt = Date()
        Logger.info("自动切歌（\(reason)）：模式=\(playMode.displayName) 队列=\(playQueue.count) 下标=\(queueIndex)")

        switch playMode {
        case .singleRepeat:
            seek(to: 0)
            resume()
        case .listRepeat:
            next()
        case .listOrder:
            if queueIndex < playQueue.count - 1 {
                next()
            } else {
                // v1.0.147：列表播完即停 —— 后台随之失去音频输出资格，容易被系统挂起/清杀。
                // 这条日志用于把「播完自然停止」与「被系统杀掉」区分开（历史日志分不出来）。
                Logger.persist("队列播放完毕（列表顺序模式最后一首），停止播放")
                isPlaying = false
                endPlayKeepAlive()
                playKeepAliveRenewCount = 0
                lastHeartbeatPosition = -1
                notifyStateChanged()
            }
        case .random:
            next()
        }
    }

    // MARK: - 状态通知

    private func notifyStateChanged() {
        let state = PlayerState(
            isPlaying: isPlaying,
            currentTime: currentTime,
            duration: duration,
            currentSong: currentSong,
            currentSource: currentSource,
            playMode: playMode,
            lyricIndex: currentLyricIndex,
            totalLyrics: currentLyrics.count
        )
        onStateChanged?(state)
        // 广播给所有观察者（迷你播放条、锁屏组件等），避免被播放页的闭包覆盖
        NotificationCenter.default.post(name: .playerStateChanged, object: state)
    }

    // MARK: - 队列管理

    var currentQueue: [Song] {
        return playQueue
    }

    var currentQueueIndex: Int {
        return queueIndex
    }

    func playAll(_ songs: [Song], from index: Int = 0) {
        guard !songs.isEmpty else { return }
        playQueue = songs
        // 夹紧下标，避免调用方传入越界值导致崩溃
        queueIndex = max(0, min(index, songs.count - 1))
        saveQueueSnapshot()
        play(song: songs[queueIndex])
        postQueueChanged()
    }

    func addToQueue(_ song: Song) {
        // 去重：同一首歌（按 id）已在队列里就跳过，
        // 避免详情页重复点「加入队列」或「全部播放」时队列被反复加长
        if playQueue.contains(where: { $0.id == song.id }) {
            return
        }
        playQueue.append(song)
        saveQueueSnapshot()
        postQueueChanged()
    }

    /// 清空当前播放队列（不停止当前播放）。详情页点「全部播放」时调用，
    /// 确保旧队列被清掉，只播放这个歌单的曲目。
    func clearQueue() {
        playQueue.removeAll()
        queueIndex = 0
        saveQueueSnapshot()
        postQueueChanged()
    }

    /// 从队列移除指定位置（同步维护当前播放下标）
    func removeFromQueue(at index: Int) {
        guard index >= 0, index < playQueue.count else { return }
        playQueue.remove(at: index)
        if index < queueIndex {
            queueIndex = max(0, queueIndex - 1)
        } else if index == queueIndex {
            if queueIndex >= playQueue.count {
                queueIndex = max(0, playQueue.count - 1)
            }
        }
        saveQueueSnapshot()
        postQueueChanged()
    }

    /// 移动队列中某首歌到新位置（同步维护当前播放下标）
    func moveQueueItem(from: Int, to: Int) {
        guard from != to, from >= 0, from < playQueue.count,
              to >= 0, to < playQueue.count else { return }
        let moved = playQueue.remove(at: from)
        playQueue.insert(moved, at: to)
        if from < queueIndex, to >= queueIndex {
            queueIndex -= 1
        } else if from > queueIndex, to <= queueIndex {
            queueIndex += 1
        } else if from == queueIndex {
            queueIndex = to
        }
        saveQueueSnapshot()
        postQueueChanged()
    }

    private func postQueueChanged() {
        NotificationCenter.default.post(name: .playerQueueChanged, object: nil)
    }

    // MARK: - 清理

    deinit {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        if let item = observedItem {
            removeObservers(from: item)
        }
        NotificationCenter.default.removeObserver(self)
    }
}

// MARK: - PlayerState

struct PlayerState {
    let isPlaying: Bool
    let currentTime: Double
    let duration: Double
    let currentSong: Song?
    let currentSource: String
    let playMode: PlayMode
    let lyricIndex: Int
    let totalLyrics: Int
}

// MARK: - 通知名称

extension Notification.Name {
    static let lyricsLineChanged = Notification.Name("LyricsLineChanged")
    /// v1.0.124：歌词状态落定（换歌清空 / 解析完成 / 无歌词）
    static let lyricsLoaded = Notification.Name("MoshouMusicLyricsLoaded")
    static let artworkLoaded = Notification.Name("ArtworkLoaded")
    static let playerStateChanged = Notification.Name("PlayerStateChanged")
    static let playerTimeChanged = Notification.Name("PlayerTimeChanged")
    static let playerQueueChanged = Notification.Name("PlayerQueueChanged")
}
