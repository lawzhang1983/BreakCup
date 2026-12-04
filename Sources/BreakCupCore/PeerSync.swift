import Foundation

/// 两台电脑之间每秒交换一次的状态快照。线上格式见 `PeerWire`，与 Windows 版 PeerState 逐字段一致。
public struct PeerState: Equatable, Sendable {
    public enum Phase: String, Sendable {
        case working, warning, deferred, resting
    }

    /// 机器名，面板上显示「已连上 xxx」
    public var host: String
    public var sentAt: Date
    public var phase: Phase
    /// 当前阶段从何时开始：计时清零、进入预告或开始休息的时刻
    public var phaseStartedAt: Date
    /// 预告中：几点进休息
    public var restAt: Date?
    /// 休息中：几点结束
    public var until: Date?
    /// 最近一次在这台上手动「重新计时」的时刻
    public var manualRestartAt: Date?
    /// 这台自己的键鼠空闲秒数、麦克风摄像头、锁屏，不含合并进来的另一台
    public var idleSeconds: TimeInterval
    public var mediaInUse: Bool
    public var screenLocked: Bool
    public var workMinutes: Double
    public var restMinutes: Double

    public init(
        host: String, sentAt: Date, phase: Phase, phaseStartedAt: Date,
        restAt: Date? = nil, until: Date? = nil, manualRestartAt: Date? = nil,
        idleSeconds: TimeInterval = 0, mediaInUse: Bool = false, screenLocked: Bool = false,
        workMinutes: Double = BreakSettings.default.workMinutes, restMinutes: Double = BreakSettings.default.restMinutes
    ) {
        self.host = host
        self.sentAt = sentAt
        self.phase = phase
        self.phaseStartedAt = phaseStartedAt
        self.restAt = restAt
        self.until = until
        self.manualRestartAt = manualRestartAt
        self.idleSeconds = idleSeconds
        self.mediaInUse = mediaInUse
        self.screenLocked = screenLocked
        self.workMinutes = workMinutes
        self.restMinutes = restMinutes
    }

    /// 本机当前状态的快照；环境用本机自己的，不含另一台的
    public static func snapshot(of scheduler: BreakScheduler, environment: ActivityEnvironment, host: String, now: Date) -> PeerState {
        var state = PeerState(
            host: host, sentAt: now, phase: .working, phaseStartedAt: scheduler.phaseChangedAt,
            manualRestartAt: scheduler.manualRestartAt,
            idleSeconds: environment.idleSeconds, mediaInUse: environment.mediaInUse, screenLocked: environment.screenLocked,
            workMinutes: scheduler.settings.workMinutes, restMinutes: scheduler.settings.restMinutes
        )
        switch scheduler.phase {
        case .working:
            state.phase = .working
        case let .warning(_, restAt):
            state.phase = .warning
            state.restAt = restAt
        case .deferred:
            state.phase = .deferred
        case let .resting(startedAt, until):
            state.phase = .resting
            state.phaseStartedAt = startedAt
            state.until = until
        }
        return state
    }
}

/// 线上格式：一个扁平的 JSON 对象，时间一律是 Unix 秒（小数），缺的字段不写
public enum PeerWire {
    public static let version = 1
    public static let path = "/v1/sync"
    public static let tokenHeader = "X-BreakCup-Token"
    public static let defaultPort: UInt16 = 47631

    public static func encode(_ state: PeerState) -> Data {
        var object: [String: Any] = [
            "v": version,
            "host": state.host,
            "sentAt": state.sentAt.timeIntervalSince1970,
            "phase": state.phase.rawValue,
            "phaseStartedAt": state.phaseStartedAt.timeIntervalSince1970,
            "idleSeconds": state.idleSeconds,
            "mediaInUse": state.mediaInUse,
            "screenLocked": state.screenLocked,
            "workMinutes": state.workMinutes,
            "restMinutes": state.restMinutes
        ]
        if let restAt = state.restAt { object["restAt"] = restAt.timeIntervalSince1970 }
        if let until = state.until { object["until"] = until.timeIntervalSince1970 }
        if let restart = state.manualRestartAt { object["manualRestartAt"] = restart.timeIntervalSince1970 }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    public static func decode(_ data: Data) -> PeerState? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (object["v"] as? NSNumber)?.intValue ?? 0 >= 1,
              let phase = (object["phase"] as? String).flatMap(PeerState.Phase.init(rawValue:)),
              let sentAt = date(object["sentAt"]),
              let phaseStartedAt = date(object["phaseStartedAt"])
        else { return nil }
        return PeerState(
            host: object["host"] as? String ?? "",
            sentAt: sentAt,
            phase: phase,
            phaseStartedAt: phaseStartedAt,
            restAt: date(object["restAt"]),
            until: date(object["until"]),
            manualRestartAt: date(object["manualRestartAt"]),
            idleSeconds: number(object["idleSeconds"]) ?? 0,
            mediaInUse: bool(object["mediaInUse"]),
            screenLocked: bool(object["screenLocked"]),
            workMinutes: number(object["workMinutes"]) ?? BreakSettings.default.workMinutes,
            restMinutes: number(object["restMinutes"]) ?? BreakSettings.default.restMinutes
        )
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func date(_ value: Any?) -> Date? {
        number(value).map(Date.init(timeIntervalSince1970:))
    }

    private static func bool(_ value: Any?) -> Bool {
        (value as? NSNumber)?.boolValue ?? false
    }
}

/// 与另一台电脑的同步规则。两台各自保留计时器，每秒交换一次状态：
/// - 离开、开会、锁屏按两台合起来判断（人只有一个）；
/// - 另一台在休息，本机跟着休息到同一时刻；
/// - 另一台刚手动「重新计时」，本机也重新计时；
/// - 另一台进入预告，本机跟着预告，同一时刻进休息。
/// 与 Windows 版 PeerLink 逐行对应。
public struct PeerLink: Sendable {
    /// 超过这么久没收到对方的状态就算断开，各自独立计时
    public static let freshness: TimeInterval = 10

    public enum Follow: Equatable, Sendable {
        case warning, rest, restart
    }

    public private(set) var peer: PeerState?
    public private(set) var receivedAt: Date?
    private var appliedRestartAt: Date?

    public init() {}

    public mutating func receive(_ state: PeerState, at now: Date) {
        peer = state
        receivedAt = now
    }

    public func isConnected(now: Date) -> Bool {
        guard let receivedAt else { return false }
        return now.timeIntervalSince(receivedAt) <= Self.freshness
    }

    /// 两台合起来的环境：任一台有人用就不算离开，任一台在开会就推迟，两台都锁了才算锁屏
    public func merge(_ local: ActivityEnvironment, now: Date) -> ActivityEnvironment {
        guard let peer, let receivedAt, isConnected(now: now) else { return local }
        let peerIdle = peer.idleSeconds + max(0, now.timeIntervalSince(receivedAt))
        return ActivityEnvironment(
            idleSeconds: min(local.idleSeconds, peerIdle),
            mediaInUse: local.mediaInUse || peer.mediaInUse,
            screenLocked: local.screenLocked && peer.screenLocked
        )
    }

    /// 按另一台的状态调整本机，在本机 tick 之前调用。返回跟着做了什么，供日志记录。
    public mutating func follow(into scheduler: inout BreakScheduler, now: Date) -> Follow? {
        guard let peer, isConnected(now: now) else { return nil }

        // 休息优先：对方在休息，本机跟着休息到同一时刻。
        // 本机刚结束的那次休息若与对方这次重叠（两台各自到点、结束时刻差零点几秒），不再跟，免得休息屏收起又弹出
        if peer.phase == .resting, let until = peer.until {
            let alreadyRested = scheduler.lastResetReason == .restFinished && scheduler.phaseChangedAt >= peer.phaseStartedAt
            if !alreadyRested, scheduler.followRest(startedAt: peer.phaseStartedAt, until: until, now: now) {
                return .rest
            }
        }
        if scheduler.isResting { return nil }

        // 只认对方刚点的「重新计时」（刚连上时不翻旧账），且要晚于本机当前阶段的开始
        if let restart = peer.manualRestartAt, restart != appliedRestartAt {
            appliedRestartAt = restart
            if now.timeIntervalSince(restart) <= Self.freshness, restart > scheduler.phaseChangedAt {
                scheduler.restartWork(now: now, fromPeer: true)
                return .restart
            }
        }

        if peer.phase == .warning, let restAt = peer.restAt {
            if case .warning = scheduler.phase {
                // 两台都在预告：休息时刻取较早的那个
                scheduler.followWarning(restAt: restAt, now: now)
            } else if peer.phaseStartedAt > scheduler.phaseChangedAt,
                      scheduler.followWarning(restAt: restAt, now: now) {
                // 对方的预告晚于本机最近一次变化才跟；本机在那之后点过重新计时就不跟
                return .warning
            }
        }
        return nil
    }
}
