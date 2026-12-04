import Foundation
import Testing
import BreakCupCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// 工作 10 分钟、休息 5 分钟、预告 60 秒
private func tenMinutes() -> BreakSettings {
    var s = BreakSettings.default
    s.workMinutes = 10
    s.restMinutes = 5
    s.warningSeconds = 60
    return s
}

/// 两台电脑每秒互换一次上一秒结束时的状态，再各自先跟随、后 tick。与 Windows 版测试里的 Pair 一致。
private struct Pair {
    var a: BreakScheduler
    var b: BreakScheduler
    var linkA = PeerLink()
    var linkB = PeerLink()
    var followsB: [(TimeInterval, PeerLink.Follow)] = []

    mutating func run(from: TimeInterval, to: TimeInterval,
                      envA: (TimeInterval) -> ActivityEnvironment, envB: (TimeInterval) -> ActivityEnvironment) {
        var t = from
        while t <= to {
            let now = at(t)
            let snapshotA = PeerState.snapshot(of: a, environment: envA(t), host: "A", now: now)
            let snapshotB = PeerState.snapshot(of: b, environment: envB(t), host: "B", now: now)
            linkA.receive(snapshotB, at: now)
            linkB.receive(snapshotA, at: now)
            _ = linkA.follow(into: &a, now: now)
            a.tick(now: now, environment: linkA.merge(envA(t), now: now))
            if let follow = linkB.follow(into: &b, now: now) { followsB.append((t, follow)) }
            b.tick(now: now, environment: linkB.merge(envB(t), now: now))
            t += 1
        }
    }
}

/// A 从 0 秒开始用，B 晚两分钟才打开；之后人只在 A 上干活，B 一直没人碰
private func onlyUsingA() -> Pair {
    var a = BreakScheduler(settings: tenMinutes(), now: t0)
    for t in stride(from: 1.0, through: 120, by: 1) {
        a.tick(now: at(t), environment: ActivityEnvironment())
    }
    let b = BreakScheduler(settings: tenMinutes(), now: at(120))
    return Pair(a: a, b: b)
}

private let busy: (TimeInterval) -> ActivityEnvironment = { _ in ActivityEnvironment() }
private let untouched: (TimeInterval) -> ActivityEnvironment = { t in ActivityEnvironment(idleSeconds: t - 120) }

struct PeerSyncTests {
    @Test func usingOneMachineKeepsTheOtherCountingAndRestsTogether() {
        var pair = onlyUsingA()
        pair.run(from: 121, to: 450, envA: busy, envB: untouched)
        // B 已经 330 秒没人碰，但人在 A 上干活，B 不能当成离开
        #expect(pair.b.phase == .working(since: at(120)))
        #expect(pair.b.lastResetReason == .launched)

        pair.run(from: 451, to: 545, envA: busy, envB: untouched)
        // A 540 秒预告，B 下一秒跟上，休息时刻相同
        #expect(pair.a.phase == .warning(since: t0, restAt: at(600)))
        #expect(pair.b.phase == .warning(since: at(120), restAt: at(600)))
        #expect(pair.followsB.first.map { $0.0 } == 541)
        #expect(pair.followsB.first.map { $0.1 } == .warning)

        pair.run(from: 546, to: 650, envA: busy, envB: untouched)
        #expect(pair.a.phase == .resting(startedAt: at(600), until: at(900)))
        #expect(pair.b.phase == .resting(startedAt: at(600), until: at(900)))

        pair.run(from: 651, to: 905, envA: busy, envB: untouched)
        #expect(pair.a.phase == .working(since: at(900)))
        #expect(pair.b.phase == .working(since: at(900)))
        #expect(pair.b.lastResetReason == .restFinished)
        // 休息结束后没有再被对方拉回休息屏
        #expect(!pair.followsB.contains { $0.1 == .rest })
    }

    @Test func restartDuringWarningRestartsBothWithoutEcho() {
        var pair = onlyUsingA()
        pair.run(from: 121, to: 545, envA: busy, envB: untouched)
        #expect(pair.b.secondsUntilRest(now: at(545)) == 55)

        // 在 A 上点「重新计时」
        pair.a.restartWork(now: at(546))
        pair.run(from: 546, to: 550, envA: busy, envB: untouched)
        #expect(pair.a.phase == .working(since: at(546)))
        #expect(pair.a.manualRestartAt == at(546))
        #expect(pair.b.phase == .working(since: at(546)))
        #expect(pair.b.lastResetReason == .manual)
        // 跟着重新计时的一方不回传，A 不会被自己的点击再清零一次
        #expect(pair.b.manualRestartAt == nil)

        pair.run(from: 551, to: 1080, envA: busy, envB: untouched)
        #expect(pair.a.phase == .working(since: at(546)))
        #expect(!pair.b.isResting)
    }

    @Test func restWinsAndOverlappingRestIsNotRepeated() {
        var link = PeerLink()
        var local = BreakScheduler(settings: tenMinutes(), now: t0)
        link.receive(PeerState(host: "B", sentAt: at(150), phase: .resting, phaseStartedAt: at(100), until: at(400)), at: at(150))
        #expect(link.follow(into: &local, now: at(150)) == .rest)
        #expect(local.phase == .resting(startedAt: at(100), until: at(400)))

        // 两台各自到点休息，结束时刻差零点几秒：本机先结束，对方还在休息，不再跟进去
        var mine = BreakScheduler(settings: tenMinutes(), now: t0)
        mine.startRestNow(now: at(100))
        mine.tick(now: at(400), environment: ActivityEnvironment())
        #expect(mine.phase == .working(since: at(400)))
        var link2 = PeerLink()
        link2.receive(PeerState(host: "B", sentAt: at(400.25), phase: .resting, phaseStartedAt: at(100.5), until: at(400.5)), at: at(400.25))
        #expect(link2.follow(into: &mine, now: at(400.25)) == nil)
        #expect(!mine.isResting)
    }

    @Test func staleRestartIsIgnoredWhenConnecting() {
        var link = PeerLink()
        var local = BreakScheduler(settings: tenMinutes(), now: at(3000))
        link.receive(PeerState(host: "B", sentAt: at(3100), phase: .working, phaseStartedAt: at(2500), manualRestartAt: at(2500)), at: at(3100))
        #expect(link.follow(into: &local, now: at(3100)) == nil)
        link.receive(PeerState(host: "B", sentAt: at(3101), phase: .working, phaseStartedAt: at(3050), manualRestartAt: at(3050)), at: at(3101))
        #expect(link.follow(into: &local, now: at(3101)) == nil)
        #expect(local.phase == .working(since: at(3000)))
    }

    @Test func warningFollowsEarlierRestAtButNotAfterLocalRestart() {
        var local = BreakScheduler(settings: tenMinutes(), now: t0)
        for t in stride(from: 1.0, through: 541, by: 1) { local.tick(now: at(t), environment: ActivityEnvironment()) }
        #expect(local.phase == .warning(since: t0, restAt: at(600)))
        var link = PeerLink()
        link.receive(PeerState(host: "B", sentAt: at(541), phase: .warning, phaseStartedAt: at(530), restAt: at(590)), at: at(541))
        #expect(link.follow(into: &local, now: at(541)) == nil)
        #expect(local.phase == .warning(since: t0, restAt: at(590)))

        // 对方 540 秒开始预告，本机 560 秒点过重新计时：不跟这次预告
        var restarted = BreakScheduler(settings: tenMinutes(), now: t0)
        restarted.restartWork(now: at(560))
        var link2 = PeerLink()
        link2.receive(PeerState(host: "B", sentAt: at(561), phase: .warning, phaseStartedAt: at(540), restAt: at(600)), at: at(561))
        #expect(link2.follow(into: &restarted, now: at(561)) == nil)
        #expect(restarted.phase == .working(since: at(560)))
    }

    @Test func mergeCombinesBothMachinesWhileConnected() {
        var link = PeerLink()
        let local = ActivityEnvironment(idleSeconds: 400, mediaInUse: false, screenLocked: true)
        link.receive(PeerState(host: "B", sentAt: at(100), phase: .working, phaseStartedAt: t0,
                               idleSeconds: 10, mediaInUse: true, screenLocked: false), at: at(100))
        #expect(link.merge(local, now: at(102)) == ActivityEnvironment(idleSeconds: 12, mediaInUse: true, screenLocked: false))
        // 10 秒没收到就当断开，按本机自己的算
        #expect(!link.isConnected(now: at(111)))
        #expect(link.merge(local, now: at(111)) == local)

        link.receive(PeerState(host: "B", sentAt: at(200), phase: .working, phaseStartedAt: t0, screenLocked: true), at: at(200))
        #expect(link.merge(local, now: at(200)).screenLocked)
    }

    @Test func wireFormatMatchesWindowsFixture() throws {
        // 与 Windows 版测试用同一段 JSON
        let fixture = #"{"v":1,"host":"WIN-DESK","sentAt":1800000100.5,"phase":"warning","phaseStartedAt":1800000040,"restAt":1800000100,"manualRestartAt":1799999000,"idleSeconds":12.5,"mediaInUse":true,"screenLocked":false,"workMinutes":45,"restMinutes":5,"extra":"ignored"}"#
        let state = try #require(PeerWire.decode(Data(fixture.utf8)))
        #expect(state == PeerState(
            host: "WIN-DESK", sentAt: at(100.5), phase: .warning, phaseStartedAt: at(40), restAt: at(100),
            until: nil, manualRestartAt: at(-1000), idleSeconds: 12.5, mediaInUse: true, screenLocked: false,
            workMinutes: 45, restMinutes: 5))

        let resting = PeerState(host: "Mac", sentAt: at(700.5), phase: .resting, phaseStartedAt: at(600), until: at(900),
                                idleSeconds: 3, screenLocked: true, workMinutes: 50, restMinutes: 8)
        #expect(PeerWire.decode(PeerWire.encode(resting)) == resting)

        #expect(PeerWire.decode(Data(#"{"v":1,"phase":"napping","sentAt":1,"phaseStartedAt":1}"#.utf8)) == nil)
        #expect(PeerWire.decode(Data(#"{"v":1,"phase":"working","sentAt":1}"#.utf8)) == nil)
        #expect(PeerWire.decode(Data("not json".utf8)) == nil)
    }
}
