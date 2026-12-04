using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;

namespace BreakCup.Core
{
    /// <summary>两台电脑之间每秒交换一次的状态快照，与 Mac 版 PeerState 逐字段一致</summary>
    public sealed record PeerState
    {
        public enum PhaseKind
        {
            Working,
            Warning,
            Deferred,
            Resting
        }

        /// <summary>机器名，面板上显示「已连上 xxx」</summary>
        public string Host { get; init; } = "";
        public DateTime SentAt { get; init; }
        public PhaseKind Phase { get; init; }
        /// <summary>当前阶段从何时开始：计时清零、进入预告或开始休息的时刻</summary>
        public DateTime PhaseStartedAt { get; init; }
        /// <summary>预告中：几点进休息</summary>
        public DateTime? RestAt { get; init; }
        /// <summary>休息中：几点结束</summary>
        public DateTime? Until { get; init; }
        /// <summary>最近一次在这台上手动「重新计时」的时刻</summary>
        public DateTime? ManualRestartAt { get; init; }
        /// <summary>这台自己的键鼠空闲秒数、麦克风摄像头、锁屏，不含合并进来的另一台</summary>
        public double IdleSeconds { get; init; }
        public bool MediaInUse { get; init; }
        public bool ScreenLocked { get; init; }
        public double WorkMinutes { get; init; } = BreakSettings.Default.WorkMinutes;
        public double RestMinutes { get; init; } = BreakSettings.Default.RestMinutes;

        /// <summary>本机当前状态的快照；环境用本机自己的，不含另一台的</summary>
        public static PeerState Snapshot(BreakScheduler scheduler, ActivityEnvironment environment, string host, DateTime now)
        {
            var state = new PeerState
            {
                Host = host,
                SentAt = now,
                Phase = PhaseKind.Working,
                PhaseStartedAt = scheduler.PhaseChangedAt,
                ManualRestartAt = scheduler.ManualRestartAt,
                IdleSeconds = environment.IdleSeconds,
                MediaInUse = environment.MediaInUse,
                ScreenLocked = environment.ScreenLocked,
                WorkMinutes = scheduler.Settings.WorkMinutes,
                RestMinutes = scheduler.Settings.RestMinutes
            };
            return scheduler.Phase switch
            {
                BreakPhase.Warning w => state with { Phase = PhaseKind.Warning, RestAt = w.RestAt },
                BreakPhase.Deferred => state with { Phase = PhaseKind.Deferred },
                BreakPhase.Resting r => state with { Phase = PhaseKind.Resting, PhaseStartedAt = r.StartedAt, Until = r.Until },
                _ => state
            };
        }
    }

    /// <summary>
    /// 线上格式：一个扁平的 JSON 对象，时间一律是 Unix 秒（小数），缺的字段不写。
    /// .NET Framework 没有内置 JSON，这里手写编解码，只认这一种扁平对象。
    /// </summary>
    public static class PeerWire
    {
        public const int Version = 1;
        public const string Path = "/v1/sync";
        public const string TokenHeader = "X-BreakCup-Token";
        public const int DefaultPort = 47631;

        private static readonly string[] PhaseNames = { "working", "warning", "deferred", "resting" };

        public static string Encode(PeerState state)
        {
            var parts = new List<string>
            {
                Pair("v", Version.ToString(CultureInfo.InvariantCulture)),
                Pair("host", Quote(state.Host)),
                Pair("sentAt", Number(ToUnix(state.SentAt))),
                Pair("phase", Quote(PhaseNames[(int)state.Phase])),
                Pair("phaseStartedAt", Number(ToUnix(state.PhaseStartedAt))),
                Pair("idleSeconds", Number(state.IdleSeconds)),
                Pair("mediaInUse", state.MediaInUse ? "true" : "false"),
                Pair("screenLocked", state.ScreenLocked ? "true" : "false"),
                Pair("workMinutes", Number(state.WorkMinutes)),
                Pair("restMinutes", Number(state.RestMinutes))
            };
            if (state.RestAt is DateTime restAt) parts.Add(Pair("restAt", Number(ToUnix(restAt))));
            if (state.Until is DateTime until) parts.Add(Pair("until", Number(ToUnix(until))));
            if (state.ManualRestartAt is DateTime restart) parts.Add(Pair("manualRestartAt", Number(ToUnix(restart))));
            return "{" + string.Join(",", parts) + "}";
        }

        public static PeerState? Decode(string json)
        {
            Dictionary<string, object?> o;
            try
            {
                o = new FlatJson(json).ReadObject();
            }
            catch (FormatException)
            {
                return null;
            }
            if (!(Num(o, "v") is double v) || v < 1) return null;
            var phase = Array.IndexOf(PhaseNames, o.TryGetValue("phase", out var p) ? p as string : null);
            if (phase < 0 || !(Time(o, "sentAt") is DateTime sentAt) || !(Time(o, "phaseStartedAt") is DateTime started)) return null;
            return new PeerState
            {
                Host = o.TryGetValue("host", out var h) && h is string host ? host : "",
                SentAt = sentAt,
                Phase = (PeerState.PhaseKind)phase,
                PhaseStartedAt = started,
                RestAt = Time(o, "restAt"),
                Until = Time(o, "until"),
                ManualRestartAt = Time(o, "manualRestartAt"),
                IdleSeconds = Num(o, "idleSeconds") ?? 0,
                MediaInUse = o.TryGetValue("mediaInUse", out var m) && m is bool media && media,
                ScreenLocked = o.TryGetValue("screenLocked", out var l) && l is bool locked && locked,
                WorkMinutes = Num(o, "workMinutes") ?? BreakSettings.Default.WorkMinutes,
                RestMinutes = Num(o, "restMinutes") ?? BreakSettings.Default.RestMinutes
            };
        }

        /// <summary>本机时间（与 DateTime.Now 同口径）换成 Unix 秒；UTC 时间原样换</summary>
        public static double ToUnix(DateTime time) =>
            (time.Kind == DateTimeKind.Utc ? new DateTimeOffset(time) : new DateTimeOffset(time.ToUniversalTime())).ToUnixTimeMilliseconds() / 1000.0;

        /// <summary>Unix 秒换回本机时间，与 DateTime.Now 同口径</summary>
        public static DateTime FromUnix(double seconds) =>
            DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(seconds * 1000)).LocalDateTime;

        private static string Pair(string key, string value) => Quote(key) + ":" + value;

        private static string Number(double value) =>
            double.IsNaN(value) || double.IsInfinity(value) ? "0" : value.ToString("R", CultureInfo.InvariantCulture);

        private static string Quote(string text)
        {
            var sb = new StringBuilder("\"");
            foreach (var c in text)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
                        else sb.Append(c);
                        break;
                }
            }
            return sb.Append('"').ToString();
        }

        private static double? Num(Dictionary<string, object?> o, string key) =>
            o.TryGetValue(key, out var value) && value is double d && !double.IsNaN(d) && !double.IsInfinity(d) ? d : (double?)null;

        private static DateTime? Time(Dictionary<string, object?> o, string key) =>
            Num(o, key) is double seconds ? FromUnix(seconds) : (DateTime?)null;

        /// <summary>最小 JSON 读取器：对象、字符串、数字、true/false/null；数组和嵌套对象读过去但不保留</summary>
        private sealed class FlatJson
        {
            private readonly string s;
            private int i;

            public FlatJson(string text)
            {
                s = text ?? "";
            }

            public Dictionary<string, object?> ReadObject()
            {
                Skip();
                if (Peek() != '{') throw new FormatException();
                var result = (Dictionary<string, object?>)ReadValue()!;
                Skip();
                if (i != s.Length) throw new FormatException();
                return result;
            }

            private object? ReadValue()
            {
                Skip();
                switch (Peek())
                {
                    case '{':
                        i++;
                        var obj = new Dictionary<string, object?>();
                        Skip();
                        if (Peek() == '}') { i++; return obj; }
                        while (true)
                        {
                            Skip();
                            var key = ReadString();
                            Skip();
                            Expect(':');
                            obj[key] = ReadValue();
                            Skip();
                            if (Peek() == ',') { i++; continue; }
                            Expect('}');
                            return obj;
                        }
                    case '[':
                        i++;
                        Skip();
                        if (Peek() == ']') { i++; return null; }
                        while (true)
                        {
                            ReadValue();
                            Skip();
                            if (Peek() == ',') { i++; continue; }
                            Expect(']');
                            return null;
                        }
                    case '"':
                        return ReadString();
                    case 't':
                        Word("true");
                        return true;
                    case 'f':
                        Word("false");
                        return false;
                    case 'n':
                        Word("null");
                        return null;
                    default:
                        var start = i;
                        while (i < s.Length && "+-0123456789.eE".IndexOf(s[i]) >= 0) i++;
                        if (start == i || !double.TryParse(s.Substring(start, i - start), NumberStyles.Float, CultureInfo.InvariantCulture, out var d))
                        {
                            throw new FormatException();
                        }
                        return d;
                }
            }

            private string ReadString()
            {
                Expect('"');
                var sb = new StringBuilder();
                while (true)
                {
                    if (i >= s.Length) throw new FormatException();
                    var c = s[i++];
                    if (c == '"') return sb.ToString();
                    if (c != '\\')
                    {
                        sb.Append(c);
                        continue;
                    }
                    if (i >= s.Length) throw new FormatException();
                    var e = s[i++];
                    switch (e)
                    {
                        case '"': sb.Append('"'); break;
                        case '\\': sb.Append('\\'); break;
                        case '/': sb.Append('/'); break;
                        case 'b': sb.Append('\b'); break;
                        case 'f': sb.Append('\f'); break;
                        case 'n': sb.Append('\n'); break;
                        case 'r': sb.Append('\r'); break;
                        case 't': sb.Append('\t'); break;
                        case 'u':
                            if (i + 4 > s.Length || !int.TryParse(s.Substring(i, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var code))
                            {
                                throw new FormatException();
                            }
                            sb.Append((char)code);
                            i += 4;
                            break;
                        default:
                            throw new FormatException();
                    }
                }
            }

            private void Word(string word)
            {
                if (string.CompareOrdinal(s, i, word, 0, word.Length) != 0) throw new FormatException();
                i += word.Length;
            }

            private void Expect(char c)
            {
                if (Peek() != c) throw new FormatException();
                i++;
            }

            private char Peek() => i < s.Length ? s[i] : '\0';

            private void Skip()
            {
                while (i < s.Length && char.IsWhiteSpace(s[i])) i++;
            }
        }
    }

    /// <summary>跟着另一台做了什么，供日志记录</summary>
    public enum PeerFollow
    {
        Warning,
        Rest,
        Restart
    }

    /// <summary>
    /// 与另一台电脑的同步规则。两台各自保留计时器，每秒交换一次状态：
    /// 离开、开会、锁屏按两台合起来判断（人只有一个）；另一台在休息，本机跟着休息到同一时刻；
    /// 另一台刚手动「重新计时」，本机也重新计时；另一台进入预告，本机跟着预告，同一时刻进休息。
    /// 与 Mac 版 PeerLink 逐行对应。
    /// </summary>
    public sealed class PeerLink
    {
        /// <summary>超过这么久没收到对方的状态就算断开，各自独立计时</summary>
        public const double Freshness = 10;

        private DateTime? appliedRestartAt;

        public PeerState? Peer { get; private set; }
        public DateTime? ReceivedAt { get; private set; }

        public void Receive(PeerState state, DateTime now)
        {
            Peer = state;
            ReceivedAt = now;
        }

        public bool IsConnected(DateTime now) => ReceivedAt is DateTime received && (now - received).TotalSeconds <= Freshness;

        /// <summary>两台合起来的环境：任一台有人用就不算离开，任一台在开会就推迟，两台都锁了才算锁屏</summary>
        public ActivityEnvironment Merge(ActivityEnvironment local, DateTime now)
        {
            if (Peer == null || !(ReceivedAt is DateTime received) || !IsConnected(now)) return local;
            var peerIdle = Peer.IdleSeconds + Math.Max(0, (now - received).TotalSeconds);
            return new ActivityEnvironment(
                idleSeconds: Math.Min(local.IdleSeconds, peerIdle),
                mediaInUse: local.MediaInUse || Peer.MediaInUse,
                screenLocked: local.ScreenLocked && Peer.ScreenLocked);
        }

        /// <summary>按另一台的状态调整本机，在本机 Tick 之前调用。返回跟着做了什么，供日志记录。</summary>
        public PeerFollow? Follow(BreakScheduler scheduler, DateTime now)
        {
            var peer = Peer;
            if (peer == null || !IsConnected(now)) return null;

            // 休息优先：对方在休息，本机跟着休息到同一时刻。
            // 本机刚结束的那次休息若与对方这次重叠（两台各自到点、结束时刻差零点几秒），不再跟，免得休息屏收起又弹出
            if (peer.Phase == PeerState.PhaseKind.Resting && peer.Until is DateTime until)
            {
                var alreadyRested = scheduler.LastResetReason == WorkResetReason.RestFinished && scheduler.PhaseChangedAt >= peer.PhaseStartedAt;
                if (!alreadyRested && scheduler.FollowRest(peer.PhaseStartedAt, until, now)) return PeerFollow.Rest;
            }
            if (scheduler.IsResting) return null;

            // 只认对方刚点的「重新计时」（刚连上时不翻旧账），且要晚于本机当前阶段的开始
            if (peer.ManualRestartAt is DateTime restart && restart != appliedRestartAt)
            {
                appliedRestartAt = restart;
                if ((now - restart).TotalSeconds <= Freshness && restart > scheduler.PhaseChangedAt)
                {
                    scheduler.RestartWork(now, fromPeer: true);
                    return PeerFollow.Restart;
                }
            }

            if (peer.Phase == PeerState.PhaseKind.Warning && peer.RestAt is DateTime restAt)
            {
                if (scheduler.Phase is BreakPhase.Warning)
                {
                    // 两台都在预告：休息时刻取较早的那个
                    scheduler.FollowWarning(restAt, now);
                }
                else if (peer.PhaseStartedAt > scheduler.PhaseChangedAt && scheduler.FollowWarning(restAt, now))
                {
                    // 对方的预告晚于本机最近一次变化才跟；本机在那之后点过重新计时就不跟
                    return PeerFollow.Warning;
                }
            }
            return null;
        }
    }
}
