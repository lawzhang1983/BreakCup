using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Text;
using System.Threading.Tasks;
using BreakCup.Core;

namespace BreakCup.Platform
{
    /// <summary>
    /// 两台电脑同步时 Windows 这一侧：每秒把本机状态 POST 给 Mac，顺手取回 Mac 的状态。
    /// 只有出站连接，Windows 不开任何入站端口，也就不用动防火墙。
    /// 只在同一局域网里连 Mac：地址填 Mac 的局域网名（xxx.local，Windows 自带解析）或局域网 IP。
    /// 不走系统代理：局域网地址经代理转一圈会超时；代理软件的 TUN 模式一般不接管局域网网段，直接走网卡。
    /// </summary>
    internal sealed class SyncClient
    {
        private const int TimeoutMilliseconds = 3000;

        private readonly object gate = new object();
        private string peer = "";
        private string token = "";
        private bool inFlight;
        private int generation;
        private PeerState? latest;
        private DateTime receivedAt;
        private double? roundTripMilliseconds;
        private string? lastError;

        static SyncClient()
        {
            // 默认 POST 会先发 Expect: 100-continue 再等 350 毫秒，Mac 那边不回 100，每次白等
            ServicePointManager.Expect100Continue = false;
        }

        public bool IsRunning
        {
            get
            {
                lock (gate) return peer.Length > 0 && token.Length > 0;
            }
        }

        /// <summary>Mac 的地址，不带端口时补 47631</summary>
        public string Peer
        {
            get
            {
                lock (gate) return peer;
            }
        }

        public double? RoundTripMilliseconds
        {
            get
            {
                lock (gate) return roundTripMilliseconds;
            }
        }

        /// <summary>最近一次请求失败的原因，成功后清空</summary>
        public string? LastError
        {
            get
            {
                lock (gate) return lastError;
            }
        }

        public void Configure(string address, string secret)
        {
            var normalized = Normalize(address);
            lock (gate)
            {
                if (normalized == peer && secret == token) return;
                peer = normalized;
                token = secret;
                generation++;
                latest = null;
                roundTripMilliseconds = null;
                lastError = null;
            }
        }

        public void Stop() => Configure("", "");

        /// <summary>最近一次收到的 Mac 状态和收到的时刻</summary>
        public (PeerState State, DateTime ReceivedAt)? LatestPeer()
        {
            lock (gate) return latest == null ? null : (latest, receivedAt);
        }

        /// <summary>每次 tick 后调用；上一个请求还没回来就跳过这一秒</summary>
        public void Send(string json)
        {
            string address, secret;
            int current;
            lock (gate)
            {
                if (inFlight || peer.Length == 0 || token.Length == 0) return;
                inFlight = true;
                address = peer;
                secret = token;
                current = generation;
            }
            Task.Run(() => Post(address, secret, json, current));
        }

        private void Post(string address, string secret, string json, int current)
        {
            PeerState? state = null;
            string? error = null;
            var watch = Stopwatch.StartNew();
            try
            {
                var request = (HttpWebRequest)WebRequest.Create($"http://{address}{PeerWire.Path}");
                request.Method = "POST";
                request.ContentType = "application/json";
                request.Proxy = null;
                request.KeepAlive = false;
                request.Timeout = TimeoutMilliseconds;
                request.ReadWriteTimeout = TimeoutMilliseconds;
                request.Headers[PeerWire.TokenHeader] = secret;
                var body = Encoding.UTF8.GetBytes(json);
                request.ContentLength = body.Length;
                using (var stream = request.GetRequestStream()) stream.Write(body, 0, body.Length);
                using var response = (HttpWebResponse)request.GetResponse();
                using var reader = new StreamReader(response.GetResponseStream(), Encoding.UTF8);
                state = PeerWire.Decode(reader.ReadToEnd());
                if (state == null) error = "Mac 回的状态看不懂，两台版本可能不一致";
            }
            catch (WebException e) when (e.Response is HttpWebResponse response)
            {
                error = response.StatusCode switch
                {
                    HttpStatusCode.Unauthorized => "同步口令和 Mac 上的不一致",
                    HttpStatusCode.NotFound => "对方不是歇一杯的同步端口",
                    _ => $"Mac 拒绝了同步请求（{(int)response.StatusCode}）"
                };
                response.Dispose();
            }
            catch (WebException e)
            {
                error = e.Status == WebExceptionStatus.Timeout ? "连接超时" : e.Message;
            }
            catch (Exception e) when (e is IOException || e is InvalidOperationException || e is NotSupportedException || e is UriFormatException)
            {
                error = e.Message;
            }
            watch.Stop();

            lock (gate)
            {
                inFlight = false;
                if (current != generation) return;
                if (state != null)
                {
                    latest = state;
                    receivedAt = DateTime.Now;
                    roundTripMilliseconds = watch.Elapsed.TotalMilliseconds;
                    lastError = null;
                }
                else
                {
                    lastError = error;
                }
            }
        }

        private static string Normalize(string address)
        {
            var trimmed = (address ?? "").Trim();
            if (trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) trimmed = trimmed.Substring(7);
            trimmed = trimmed.TrimEnd('/');
            if (trimmed.Length == 0) return "";
            return trimmed.IndexOf(':') >= 0 ? trimmed : $"{trimmed}:{PeerWire.DefaultPort}";
        }
    }
}
