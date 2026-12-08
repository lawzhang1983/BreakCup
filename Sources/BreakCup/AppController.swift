import AppKit
import BreakCupCore
import SystemConfiguration

/// 应用总控：每秒采集一次系统状态，推进调度状态机，再把界面对齐到当前阶段。
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let store = SettingsStore()
    private var scheduler: BreakScheduler
    private let model: AppModel
    private let media = MediaUsageMonitor()
    private let activity = SystemActivity()
    private let restOverlay = RestOverlayController()
    private let warningToast = WarningToastController()
    private let restLog = RestLog()
    private var statusBar: StatusBarController?
    private var timer: Timer?
    private var napGuard: NSObjectProtocol?
    private var overlayShownForRest = false
    private var lastMediaState: MediaState?
    private let sync = SyncServer()
    private var link = PeerLink()
    private var peerConnected = false
    /// 「系统设置 › 通用 › 关于本机」里的电脑名；Host.current() 会做反向解析，可能卡住主线程，不用它
    private let hostName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    private var peerAddress = ""

    override init() {
        let settings = store.load()
        scheduler = BreakScheduler(settings: settings, now: Date())
        model = AppModel(settings: settings)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if terminateIfAlreadyRunning() { return }

        // 菜单栏应用在后台容易被 App Nap 降频，计时会被拖慢
        napGuard = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "歇一杯需要准时计时"
        )

        model.todayRestCount = restLog.todayCount()
        model.onSettingsChange = { [weak self] in self?.apply(settings: $0) }
        model.onRestNow = { [weak self] in self?.restNow() }
        model.onRestartWork = { [weak self] in self?.restartWork() }
        statusBar = StatusBarController(model: model)

        activity.start { [weak self] in self?.tick() }
        updateSync(scheduler.settings)

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 休息中拒绝退出（包括 ⌘Q、AppleScript 退出和注销时的询问）
        scheduler.isResting || restOverlay.isPresented ? .terminateCancel : .terminateNow
    }

    // MARK: - 调度

    private func tick() {
        let now = Date()
        let mediaState = media.currentState()
        if mediaState != lastMediaState {
            Log.write("设备占用：\(mediaState.summary)")
            lastMediaState = mediaState
        }
        let local = ActivityEnvironment(
            idleSeconds: activity.idleSeconds(),
            mediaInUse: mediaState.inUse,
            screenLocked: activity.isScreenLocked
        )
        var environment = local
        if sync.isRunning {
            // 先按另一台的状态跟随（休息、重新计时、预告），再用两台合起来的环境推进本机
            if let latest = sync.latestPeer() {
                link.receive(latest.state, at: latest.receivedAt)
                peerAddress = latest.address
            }
            if let follow = link.follow(into: &scheduler, now: now), let peer = link.peer {
                Log.write("跟着 \(peer.host) \(follow.logText)")
            }
            environment = link.merge(local, now: now)
            noteConnection(now: now)
        }
        scheduler.tick(now: now, environment: environment)
        reconcile()
        if sync.isRunning {
            sync.publish(PeerWire.encode(PeerState.snapshot(of: scheduler, environment: local, host: hostName, now: now)))
        }
        model.refresh(scheduler: scheduler, media: mediaState, now: now)
        let hint = syncHint(now: now)
        if model.syncHint != hint { model.syncHint = hint }
        statusBar?.refresh()
    }

    // MARK: - 两台电脑同步

    private func updateSync(_ settings: BreakSettings) {
        if settings.syncEnabled && !settings.syncToken.isEmpty {
            sync.start(token: settings.syncToken)
        } else if sync.isRunning {
            sync.stop()
            link = PeerLink()
            peerConnected = false
            Log.write("同步已关闭，本机独立计时")
        }
    }

    private func noteConnection(now: Date) {
        let connected = link.isConnected(now: now)
        guard connected != peerConnected else { return }
        peerConnected = connected
        let name = link.peer?.host ?? "另一台电脑"
        Log.write(connected ? "已与 \(name) 同步（\(peerAddress)）" : "与 \(name) 断开，本机独立计时")
    }

    private func syncHint(now: Date) -> String {
        var lines = [
            "两台电脑同时预告、同时休息，在任一台点「重新计时」两台一起生效",
            "两台都没人碰才算离开，任一台在开会都先不休息",
            "只在同一个局域网里同步，带出门就各自计时"
        ]
        let settings = scheduler.settings
        if !settings.syncEnabled {
            return lines.joined(separator: "\n")
        }
        if settings.syncToken.isEmpty {
            lines.append("还没设同步口令：defaults write com.lawzhang.breakcup syncToken <口令>，两台填同一个")
        } else if let failure = sync.lastFailure {
            lines.append(failure)
        } else if sync.isLocalNetworkDenied {
            lines.append("本地网络权限没开，Windows 连不进来：系统设置 › 隐私与安全性 › 本地网络，打开「歇一杯」")
        } else if link.isConnected(now: now), let peer = link.peer {
            lines.append("已连上 \(peer.host)（\(peerAddress)）")
            if peer.workMinutes != settings.workMinutes || peer.restMinutes != settings.restMinutes {
                lines.append("两台的时长不一样：\(peer.host) 是 \(BreakFormat.minutes(peer.workMinutes)) / \(BreakFormat.minutes(peer.restMinutes))")
            }
        } else {
            if let address = SyncServer.lanAddress() {
                let name = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local:\(PeerWire.defaultPort)（\(address)）" }
                lines.append("等另一台电脑连过来，本机地址 \(name ?? "\(address):\(PeerWire.defaultPort)")")
            } else {
                lines.append("没连上局域网，本机独立计时")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func reconcile() {
        switch scheduler.phase {
        case let .warning(_, restAt):
            if !warningToast.isShowing {
                Log.write("预告开始，\(Int(restAt.timeIntervalSinceNow.rounded())) 秒后休息")
            }
            restOverlay.prepare()
            warningToast.show(restAt: restAt, restMinutes: scheduler.settings.restMinutes)
        case let .resting(startedAt, until):
            warningToast.hide()
            if !overlayShownForRest {
                overlayShownForRest = true
                statusBar?.closePopover()
                restLog.record()
                model.todayRestCount = restLog.todayCount()
                Log.write("休息开始，至 \(until)")
            }
            restOverlay.present(startedAt: startedAt, until: until, settings: scheduler.settings)
        case .working, .deferred:
            warningToast.hide()
            if overlayShownForRest {
                overlayShownForRest = false
                Log.write("休息结束")
            }
            restOverlay.dismiss()
            restOverlay.sweepOrphans()
        }
    }

    private func apply(settings: BreakSettings) {
        var clean = settings.sanitized()
        // 同步地址和口令只从 defaults 写入，面板改不了：以存储里的为准，运行中写进去的口令不会被面板上的旧值覆盖
        let stored = store.load()
        clean.syncPeer = stored.syncPeer
        clean.syncToken = stored.syncToken
        store.save(clean)
        scheduler.settings = clean
        updateSync(clean)
        if model.settings != clean {
            model.settings = clean
        }
        tick()
    }

    private func restNow() {
        scheduler.startRestNow(now: Date())
        tick()
    }

    private func restartWork() {
        scheduler.restartWork(now: Date())
        tick()
    }

    private func terminateIfAlreadyRunning() -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0 != NSRunningApplication.current }
        guard !others.isEmpty else { return false }
        Log.write("已有实例在运行，本实例退出")
        NSApp.terminate(nil)
        return true
    }
}

/// 今日休息次数，只保留当天
struct RestLog {
    private let defaults = UserDefaults.standard

    func todayCount() -> Int {
        defaults.string(forKey: "restLogDay") == today ? defaults.integer(forKey: "restLogCount") : 0
    }

    func record() {
        let count = todayCount() + 1
        defaults.set(today, forKey: "restLogDay")
        defaults.set(count, forKey: "restLogCount")
    }

    private var today: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
}

/// 运行日志写到 ~/Library/Logs/BreakCup/breakcup.log，超过 512 KB 轮换一次；同时打到标准输出，
/// 从终端直接运行可执行文件时便于观察。与 Windows 版 Log 对应。
enum Log {
    private static let lock = NSLock()
    private static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/BreakCup", isDirectory: true)
    static let fileURL = folder.appendingPathComponent("breakcup.log")

    static func write(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[歇一杯 \(formatter.string(from: Date()))] \(message)\n"
        lock.withLock {
            print(line, terminator: "")
            fflush(stdout)
            let manager = FileManager.default
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
            if let size = (try? manager.attributesOfItem(atPath: fileURL.path))?[.size] as? Int, size > 512 * 1024 {
                let old = fileURL.appendingPathExtension("1")
                try? manager.removeItem(at: old)
                try? manager.moveItem(at: fileURL, to: old)
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: fileURL)
            }
        }
    }
}

extension PeerLink.Follow {
    /// 日志里「跟着 xxx」后面那半句
    var logText: String {
        switch self {
        case .warning: return "进入预告"
        case .rest: return "开始休息"
        case .restart: return "重新计时"
        }
    }
}
