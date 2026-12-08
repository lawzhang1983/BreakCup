using System;
using System.Windows;
using System.Windows.Threading;
using BreakCup.Core;
using BreakCup.Platform;
using BreakCup.UI;
using Microsoft.Win32;

namespace BreakCup
{
    /// <summary>应用总控：每秒采集一次系统状态，推进调度状态机，再把界面对齐到当前阶段。与 Mac 版 AppController 对应。</summary>
    internal sealed class AppController
    {
        private readonly SettingsStore store = new SettingsStore();
        private readonly BreakScheduler scheduler;
        private readonly AppModel model;
        private readonly MediaUsageMonitor media = new MediaUsageMonitor();
        private readonly SystemActivity activity;
        private readonly RestOverlay restOverlay = new RestOverlay();
        private readonly WarningToast warningToast = new WarningToast();
        private readonly DispatcherTimer timer;
        private readonly SyncClient sync = new SyncClient();
        private PeerLink link = new PeerLink();
        private bool peerConnected;
        private TrayController? tray;
        private bool overlayShownForRest;
        private MediaState? lastMediaState;

        public AppController()
        {
            var settings = store.Load();
            scheduler = new BreakScheduler(settings, DateTime.Now);
            model = new AppModel(settings);
            activity = new SystemActivity(Application.Current.Dispatcher);
            timer = new DispatcherTimer(DispatcherPriority.Normal) { Interval = TimeSpan.FromSeconds(1) };
            timer.Tick += (_, _) => Tick();
        }

        public void Start(bool firstRun)
        {
            model.TodayRestCount = RestLog.TodayCount();
            model.OnSettingsChange = Apply;
            UpdateSync(scheduler.Settings);
            model.OnRestNow = RestNow;
            model.OnRestartWork = RestartWork;
            model.OnQuit = Quit;
            tray = new TrayController(model);

            activity.Start(Tick);
            SystemEvents.UserPreferenceChanged += OnUserPreferenceChanged;
            // 休息中拒绝注销和关机（系统会提示「歇一杯正在阻止关机」，用户仍可强制）
            Application.Current.SessionEnding += (_, e) =>
            {
                if (scheduler.IsResting || restOverlay.IsPresented)
                {
                    Log.Write("休息中，拒绝注销或关机");
                    e.Cancel = true;
                }
            };
            Application.Current.Exit += (_, _) => tray?.Dispose();

            timer.Start();
            Tick();
            Log.Write($"歇一杯已启动：可使用 {BreakFormat.Minutes(scheduler.Settings.WorkMinutes)}，休息 {BreakFormat.Minutes(scheduler.Settings.RestMinutes)}");
            if (firstRun) tray.ShowWelcome();
        }

        /// <summary>再次启动时由已在运行的实例弹出设置面板</summary>
        public void ShowPanel()
        {
            if (!scheduler.IsResting) tray?.Panel.ShowPanel();
        }

        private void Tick()
        {
            var now = DateTime.Now;
            var mediaState = media.CurrentState();
            if (!mediaState.Equals(lastMediaState))
            {
                Log.Write($"设备占用：{mediaState.Summary}");
                lastMediaState = mediaState;
            }
            var local = new ActivityEnvironment(
                idleSeconds: activity.IdleSeconds(),
                mediaInUse: mediaState.InUse,
                screenLocked: activity.IsScreenLocked);
            var environment = local;
            if (sync.IsRunning)
            {
                // 先按另一台的状态跟随（休息、重新计时、预告），再用两台合起来的环境推进本机
                if (sync.LatestPeer() is { } latest) link.Receive(latest.State, latest.ReceivedAt);
                if (link.Follow(scheduler, now) is PeerFollow follow && link.Peer is PeerState peer)
                {
                    Log.Write($"跟着 {peer.Host} {FollowText(follow)}");
                }
                environment = link.Merge(local, now);
                NoteConnection(now);
            }
            scheduler.Tick(now, environment);
            Reconcile();
            if (sync.IsRunning)
            {
                sync.Send(PeerWire.Encode(PeerState.Snapshot(scheduler, local, Environment.MachineName, now)));
            }
            model.Refresh(scheduler, mediaState, now);
            model.SyncHint = SyncHint(now);
            tray?.Refresh();
        }

        // 两台电脑同步：Windows 每秒把本机状态发给 Mac，取回 Mac 的状态

        private void UpdateSync(BreakSettings settings)
        {
            var on = settings.SyncEnabled && settings.SyncPeer.Length > 0 && settings.SyncToken.Length > 0;
            var wasRunning = sync.IsRunning;
            var previousPeer = sync.Peer;
            if (on)
            {
                sync.Configure(settings.SyncPeer, settings.SyncToken);
                if (!wasRunning || previousPeer != sync.Peer)
                {
                    link = new PeerLink();
                    peerConnected = false;
                    Log.Write($"同步：每秒连 {sync.Peer}");
                }
            }
            else if (wasRunning)
            {
                sync.Stop();
                link = new PeerLink();
                peerConnected = false;
                Log.Write("同步已关闭，本机独立计时");
            }
        }

        private void NoteConnection(DateTime now)
        {
            var connected = link.IsConnected(now);
            if (connected == peerConnected) return;
            peerConnected = connected;
            var name = link.Peer?.Host is string host && host.Length > 0 ? host : "另一台电脑";
            var rtt = sync.RoundTripMilliseconds is double ms ? $"，往返 {Math.Round(ms)} 毫秒" : "";
            Log.Write(connected ? $"已与 {name} 同步（{sync.Peer}{rtt}）" : $"与 {name} 断开，本机独立计时（{sync.LastError ?? "没有回应"}）");
        }

        private string SyncHint(DateTime now)
        {
            var lines = new System.Collections.Generic.List<string>
            {
                "两台电脑同时预告、同时休息，在任一台点「重新计时」两台一起生效",
                "两台都没人碰才算离开，任一台在开会都先不休息",
                "只在同一个局域网里同步，带出门就各自计时"
            };
            var settings = scheduler.Settings;
            if (!settings.SyncEnabled) return string.Join("\n", lines);
            if (settings.SyncPeer.Length == 0 || settings.SyncToken.Length == 0)
            {
                lines.Add(@"还没设 Mac 地址或同步口令：注册表 HKCU\Software\BreakCup 的 syncPeer（Mac 面板上显示的局域网地址，如 MacBook.local:47631）、syncToken");
            }
            else if (link.IsConnected(now) && link.Peer is PeerState peer)
            {
                var rtt = sync.RoundTripMilliseconds is double ms ? $" · 往返 {Math.Round(ms)} 毫秒" : "";
                lines.Add($"已连上 {peer.Host}{rtt}");
                if (peer.WorkMinutes != settings.WorkMinutes || peer.RestMinutes != settings.RestMinutes)
                {
                    lines.Add($"两台的时长不一样：{peer.Host} 是 {BreakFormat.Minutes(peer.WorkMinutes)} / {BreakFormat.Minutes(peer.RestMinutes)}");
                }
            }
            else
            {
                var reason = sync.LastError is string error ? $"（{error}）" : "";
                lines.Add($"连不上 {sync.Peer}{reason}，本机独立计时；两台要在同一个局域网，Mac 要开着本地网络权限");
            }
            return string.Join("\n", lines);
        }

        private static string FollowText(PeerFollow follow) => follow switch
        {
            PeerFollow.Warning => "进入预告",
            PeerFollow.Rest => "开始休息",
            _ => "重新计时"
        };

        private void Reconcile()
        {
            switch (scheduler.Phase)
            {
                case BreakPhase.Warning warning:
                    if (!warningToast.IsShowing)
                    {
                        Log.Write($"预告开始，{Math.Round((warning.RestAt - DateTime.Now).TotalSeconds)} 秒后休息");
                    }
                    restOverlay.Prepare();
                    warningToast.Show(warning.RestAt, scheduler.Settings.RestMinutes);
                    break;
                case BreakPhase.Resting resting:
                    warningToast.Hide(immediate: true);
                    if (!overlayShownForRest)
                    {
                        overlayShownForRest = true;
                        tray?.Panel.HidePanel();
                        RestLog.Record();
                        model.TodayRestCount = RestLog.TodayCount();
                        Log.Write($"休息开始，至 {resting.Until:HH:mm:ss}");
                    }
                    restOverlay.Present(resting.StartedAt, resting.Until, scheduler.Settings);
                    break;
                default:
                    warningToast.Hide();
                    if (overlayShownForRest)
                    {
                        overlayShownForRest = false;
                        Log.Write("休息结束");
                    }
                    restOverlay.Dismiss();
                    break;
            }
        }

        private void Apply(BreakSettings settings)
        {
            var clean = settings.Sanitized();
            // 同步地址和口令只从注册表写入，面板改不了：以注册表里的为准，运行中写进去的口令不会被面板上的旧值覆盖
            var stored = store.Load();
            clean.SyncPeer = stored.SyncPeer;
            clean.SyncToken = stored.SyncToken;
            store.Save(clean);
            scheduler.Settings = clean;
            model.ReplaceSettings(clean);
            UpdateSync(clean);
            Tick();
        }

        private void RestNow()
        {
            scheduler.StartRestNow(DateTime.Now);
            Tick();
        }

        private void RestartWork()
        {
            scheduler.RestartWork(DateTime.Now);
            Tick();
        }

        private void Quit()
        {
            if (scheduler.IsResting || restOverlay.IsPresented) return;
            Log.Write("退出歇一杯");
            tray?.Dispose();
            tray = null;
            Application.Current.Shutdown();
        }

        /// <summary>系统切换深浅色、任务栏颜色或缩放比例后，面板配色和托盘图标跟着刷新</summary>
        private void OnUserPreferenceChanged(object sender, UserPreferenceChangedEventArgs e)
        {
            Application.Current.Dispatcher.BeginInvoke(new Action(() =>
            {
                var dark = Theme.AppsUseDark;
                if (dark != Theme.IsDark) Theme.Apply(Application.Current.Resources, dark);
                tray?.Refresh(force: true);
            }));
        }
    }
}
