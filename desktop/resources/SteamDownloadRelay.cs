// SteamDownloadRelay.cs
// 下载通道：CDN 选优探测（SdProbe） + 回环 TCP 端到端透传中继（SteamDownloadRelay）
//
// 不变量（spec §11）：
//   I-1  不终结 TLS：中继只做 socket -> socket 的字节搬运，不读 SNI、不记 Host、不改载荷。
//   I-2  只绑 127.0.0.10+（由调用方传入的 map 决定），不绑 0.0.0.0 / 127.0.0.1。
//   I-6  IPv4-only。
//   I-9  绝不使用系统 DNS：目标 IP 只来自状态文件，按 map 查表。
//
// 本文件由 steam-download.ps1 用 Add-Type 编译加载，必须保持 C# 5（.NET Framework 4.x CodeDom）兼容：
// 不用字符串插值、不用 out var、不用 ?. / 表达式体成员 / 自动属性初始化器。

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;

// ==================== 数据对象（PowerShell 侧 New-Object 构造） ====================

public class SdIface
{
    public string Name = "";
    public string Ip = "";
    public int IfIndex = 0;
}

public class SdTarget
{
    public string Host = "";
    public string Ip = "";
    public int Port = 443;
    public string Map = "";
}

public class SdProbeItem
{
    public int Index = -1;
    public string Host = "";
    public string Ip = "";
    public int Port = 443;
    public string Url = "";   // 完整 URL（https://host/path）；空 => 握手模式
}

public class SdProbeOutcome
{
    public int Index = -1;
    public string Host = "";
    public string Ip = "";
    public bool Ok = false;
    public int RttMs = 0;
    public double Mbps = 0;
    public string Err = "";
    public int Status = 0;
}

// ==================== 探测（Range 吞吐 + 握手 RTT） ====================

public static class SdProbe
{
    // 并行探测：同一批 items 内，最多 maxParallel 个并发。
    // 单位：probeBytes 字节；rounds 个并行 Range 分片（每片 probeBytes/rounds）；timeoutMs 单次超时。
    public static SdProbeOutcome[] Batch(SdProbeItem[] items, int probeBytes, int rounds, int timeoutMs, int maxParallel)
    {
        if (items == null) return new SdProbeOutcome[0];
        SdProbeOutcome[] results = new SdProbeOutcome[items.Length];
        if (items.Length == 0) return results;
        if (probeBytes < 65536) probeBytes = 65536;
        if (timeoutMs < 1000) timeoutMs = 1000;
        if (maxParallel < 1) maxParallel = 1;
        if (maxParallel > 32) maxParallel = 32;

        Semaphore gate = new Semaphore(maxParallel, maxParallel);
        Thread[] threads = new Thread[items.Length];
        for (int i = 0; i < items.Length; i++)
        {
            int captured = i;
            items[captured].Index = captured;
            Thread th = new Thread(delegate()
            {
                gate.WaitOne();
                try
                {
                    results[captured] = One(items[captured], probeBytes, rounds, timeoutMs);
                }
                catch (Exception e)
                {
                    results[captured] = Fail(items[captured], ShortErr(e));
                }
                finally
                {
                    try { gate.Release(); } catch { }
                }
            });
            th.IsBackground = true;
            threads[i] = th;
            th.Start();
        }

        int joinMs = timeoutMs + 5000;
        for (int i = 0; i < threads.Length; i++)
        {
            try { threads[i].Join(joinMs); } catch { }
            if (results[i] == null) results[i] = Fail(items[i], "timeout");
        }
        return results;
    }

    private static SdProbeOutcome One(SdProbeItem it, int probeBytes, int rounds, int timeoutMs)
    {
        SdProbeOutcome r = NewOutcome(it);
        int port = it.Port > 0 ? it.Port : 443;
        bool tls = true;
        string path = "/";

        if (!string.IsNullOrEmpty(it.Url))
        {
            Uri u = null;
            if (!Uri.TryCreate(it.Url, UriKind.Absolute, out u)) return Fail(it, "bad-url");
            tls = string.Equals(u.Scheme, "https", StringComparison.OrdinalIgnoreCase);
            if (u.IsDefaultPort) port = tls ? 443 : 80; else port = u.Port;
            path = u.PathAndQuery;
            if (string.IsNullOrEmpty(path)) path = "/";
        }
        else
        {
            return Handshake(it, port, timeoutMs);
        }

        int n = rounds < 1 ? 1 : (rounds > 8 ? 8 : rounds);
        int chunk = probeBytes / n;
        if (chunk < 65536) chunk = 65536;

        long[] got = new long[n];
        int[] rtt = new int[n];
        string[] errs = new string[n];
        Thread[] ths = new Thread[n];
        Stopwatch total = Stopwatch.StartNew();

        for (int i = 0; i < n; i++)
        {
            int idx = i;
            Thread th = new Thread(delegate()
            {
                try
                {
                    int rms = 0;
                    int status = 0;
                    long b = Fetch(it.Host, it.Ip, port, tls, path, 0, chunk - 1, timeoutMs, out rms, out status);
                    got[idx] = b;
                    rtt[idx] = rms;
                    errs[idx] = b > 0 ? "" : ("http-" + status);
                }
                catch (Exception e)
                {
                    errs[idx] = ShortErr(e);
                }
            });
            th.IsBackground = true;
            ths[i] = th;
            th.Start();
        }

        int waitMs = timeoutMs + 2000;
        for (int i = 0; i < n; i++)
        {
            try { ths[i].Join(waitMs); } catch { }
        }
        total.Stop();

        long sum = 0;
        int bestRtt = 0;
        string err = "";
        for (int i = 0; i < n; i++)
        {
            sum += got[i];
            if (rtt[i] > 0 && (bestRtt == 0 || rtt[i] < bestRtt)) bestRtt = rtt[i];
            if (string.IsNullOrEmpty(err) && !string.IsNullOrEmpty(errs[i])) err = errs[i];
        }

        r.RttMs = bestRtt;
        if (sum <= 0)
        {
            r.Ok = false;
            r.Err = string.IsNullOrEmpty(err) ? "no-bytes" : err;
            return r;
        }
        double sec = total.Elapsed.TotalSeconds;
        if (sec < 0.001) sec = 0.001;
        r.Ok = true;
        r.Err = "";
        r.Status = 206;
        r.Mbps = Math.Round(((double)sum / 1048576.0) / sec, 2);
        return r;
    }

    private static SdProbeOutcome Handshake(SdProbeItem it, int port, int timeoutMs)
    {
        SdProbeOutcome r = NewOutcome(it);
        int[] rtts = new int[3];
        int okCount = 0;
        string lastErr = "";
        for (int i = 0; i < 3; i++)
        {
            try
            {
                int ms = 0;
                Socket s = Dial(it.Ip, port, timeoutMs);
                try
                {
                    using (NetworkStream ns = new NetworkStream(s, false))
                    using (SslStream ssl = new SslStream(ns, false, TrustAll))
                    {
                        ssl.ReadTimeout = timeoutMs;
                        ssl.WriteTimeout = timeoutMs;
                        Stopwatch sw = Stopwatch.StartNew();
                        ssl.AuthenticateAsClient(it.Host);
                        sw.Stop();
                        ms = (int)sw.ElapsedMilliseconds;
                    }
                }
                finally
                {
                    try { s.Close(); } catch { }
                }
                rtts[okCount] = ms;
                okCount++;
            }
            catch (Exception e)
            {
                lastErr = ShortErr(e);
            }
        }

        if (okCount == 0)
        {
            r.Ok = false;
            r.Err = string.IsNullOrEmpty(lastErr) ? "handshake-failed" : lastErr;
            return r;
        }

        int[] vals = new int[okCount];
        Array.Copy(rtts, vals, okCount);
        Array.Sort(vals);
        r.Ok = true;
        r.Err = "";
        r.RttMs = vals[okCount / 2];
        r.Status = 0;
        return r;
    }

    // 从 ip:port 拉一个 Range 分片；返回 body 字节数。rttMs = TCP 连接 +（可选）TLS 握手耗时。
    private static long Fetch(string sni, string ip, int port, bool tls, string path, int start, int end, int timeoutMs, out int rttMs, out int status)
    {
        rttMs = 0;
        status = 0;
        long body = 0;
        Socket sock = Dial(ip, port, timeoutMs);
        NetworkStream ns = null;
        SslStream ssl = null;
        try
        {
            ns = new NetworkStream(sock, false);
            Stream st = ns;
            if (tls)
            {
                ssl = new SslStream(ns, false, TrustAll);
                ssl.ReadTimeout = timeoutMs;
                ssl.WriteTimeout = timeoutMs;
                Stopwatch sw = Stopwatch.StartNew();
                ssl.AuthenticateAsClient(sni);
                sw.Stop();
                rttMs = (int)sw.ElapsedMilliseconds;
                st = ssl;
            }

            string req = "GET " + path + " HTTP/1.1\r\n"
                       + "Host: " + sni + "\r\n"
                       + "User-Agent: SteamDownloadProbe/1.0\r\n"
                       + "Accept: */*\r\n"
                       + "Range: bytes=" + start.ToString(CultureInfo.InvariantCulture) + "-" + end.ToString(CultureInfo.InvariantCulture) + "\r\n"
                       + "Connection: close\r\n\r\n";
            byte[] rb = Encoding.ASCII.GetBytes(req);
            st.Write(rb, 0, rb.Length);
            try { st.Flush(); } catch { }

            byte[] buf = new byte[65536];
            int want = end - start + 1;
            bool headerDone = false;
            MemoryStream head = new MemoryStream();
            while (body < want)
            {
                int n;
                try { n = st.Read(buf, 0, buf.Length); }
                catch (IOException) { break; }
                catch (SocketException) { break; }
                if (n <= 0) break;

                if (!headerDone)
                {
                    head.Write(buf, 0, n);
                    if (head.Length > 65536)
                    {
                        break; // 响应头异常，放弃
                    }
                    byte[] hb = head.ToArray();
                    int pos = HeaderEnd(hb);
                    if (pos >= 0)
                    {
                        string headText = Encoding.ASCII.GetString(hb, 0, pos);
                        status = ParseStatus(headText);
                        headerDone = true;
                        int consumed = pos + 4;
                        body += hb.Length - consumed;
                    }
                }
                else
                {
                    body += n;
                }
            }
        }
        finally
        {
            try { if (ssl != null) ssl.Dispose(); } catch { }
            try { if (ns != null) ns.Dispose(); } catch { }
            try { sock.Close(); } catch { }
        }
        if (body < 0) body = 0;
        return body;
    }

    private static Socket Dial(string ip, int port, int timeoutMs)
    {
        IPAddress addr = null;
        if (!IPAddress.TryParse(ip, out addr) || addr.AddressFamily != AddressFamily.InterNetwork)
        {
            throw new ArgumentException("bad-ip:" + ip);
        }
        Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            s.NoDelay = true;
            IAsyncResult ar = s.BeginConnect(new IPEndPoint(addr, port), null, null);
            if (!ar.AsyncWaitHandle.WaitOne(timeoutMs))
            {
                throw new TimeoutException("connect-timeout");
            }
            s.EndConnect(ar);
            s.ReceiveTimeout = timeoutMs;
            s.SendTimeout = timeoutMs;
            return s;
        }
        catch
        {
            try { s.Close(); } catch { }
            throw;
        }
    }

    private static int HeaderEnd(byte[] b)
    {
        for (int i = 0; i + 3 < b.Length; i++)
        {
            if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10) return i;
        }
        return -1;
    }

    private static int ParseStatus(string head)
    {
        if (string.IsNullOrEmpty(head)) return 0;
        int i = head.IndexOf("HTTP/", StringComparison.OrdinalIgnoreCase);
        if (i < 0) return 0;
        int sp = head.IndexOf(' ', i);
        if (sp < 0) return 0;
        int j = sp + 1;
        while (j < head.Length && head[j] == ' ') j++;
        int k = j;
        while (k < head.Length && char.IsDigit(head[k])) k++;
        if (k <= j) return 0;
        int code = 0;
        if (int.TryParse(head.Substring(j, k - j), out code)) return code;
        return 0;
    }

    private static bool TrustAll(object sender, X509Certificate cert, X509Chain chain, SslPolicyErrors errors)
    {
        // 探测只测吞吐/可达性，不做证书校验（SNI 仍按真实主机名发送）。
        return true;
    }

    private static SdProbeOutcome NewOutcome(SdProbeItem it)
    {
        SdProbeOutcome r = new SdProbeOutcome();
        r.Index = it.Index;
        r.Host = it.Host;
        r.Ip = it.Ip;
        return r;
    }

    private static SdProbeOutcome Fail(SdProbeItem it, string why)
    {
        SdProbeOutcome r = NewOutcome(it);
        r.Ok = false;
        r.Err = string.IsNullOrEmpty(why) ? "error" : why;
        return r;
    }

    internal static string ShortErr(Exception e)
    {
        if (e == null) return "error";
        string m = e.Message;
        if (string.IsNullOrEmpty(m)) m = e.GetType().Name;
        else m = e.GetType().Name + ":" + m;
        m = m.Replace("\r", " ").Replace("\n", " ");
        if (m.Length > 160) m = m.Substring(0, 160) + "...";
        return m;
    }
}

// ==================== 回环透传中继 ====================

public class SteamDownloadRelay
{
    private readonly SdTarget[] _targets;
    private readonly SdIface[] _ifaces;
    private readonly int[] _ports;
    private readonly int _maxConns;
    private readonly int _idleMs;
    private readonly string _logPath;
    private readonly string _counterPath;

    private readonly object _stateLock = new object();
    private readonly object _logLock = new object();
    private readonly List<TcpListener> _listeners = new List<TcpListener>();
    private readonly List<string> _listenerMaps = new List<string>();
    private readonly List<int> _listenerPorts = new List<int>();
    private readonly List<string> _started = new List<string>();
    private readonly List<string> _failed = new List<string>();
    private readonly Dictionary<string, int> _egressHits = new Dictionary<string, int>();

    private int _rr = 0;
    private int _active = 0;
    private long _bytesIn = 0;
    private long _bytesOut = 0;
    private long _totalConns = 0;
    private volatile bool _running = true;

    public static SteamDownloadRelay Create(SdTarget[] targets, SdIface[] ifaces, int[] ports, int maxConns, int idleSec, string logPath, string counterPath)
    {
        return new SteamDownloadRelay(targets, ifaces, ports, maxConns, idleSec, logPath, counterPath);
    }

    private SteamDownloadRelay(SdTarget[] targets, SdIface[] ifaces, int[] ports, int maxConns, int idleSec, string logPath, string counterPath)
    {
        _targets = targets == null ? new SdTarget[0] : targets;
        _ifaces = ifaces == null ? new SdIface[0] : ifaces;
        if (ports == null || ports.Length == 0) ports = new int[] { 443 };
        List<int> clean = new List<int>();
        for (int i = 0; i < ports.Length; i++)
        {
            int p = ports[i];
            if (p > 0 && p < 65536 && !clean.Contains(p)) clean.Add(p);
        }
        _ports = clean.ToArray();
        if (_ports.Length == 0) _ports = new int[] { 443 };
        _maxConns = maxConns < 1 ? 1 : (maxConns > 1024 ? 1024 : maxConns);
        if (idleSec < 1) idleSec = 1;
        if (idleSec > 600) idleSec = 600;
        _idleMs = idleSec * 1000;
        _logPath = logPath == null ? "" : logPath;
        _counterPath = counterPath == null ? "" : counterPath;
    }

    public int ListenerCount
    {
        get { lock (_stateLock) { return _listeners.Count; } }
    }

    public string[] StartedListeners
    {
        get { lock (_stateLock) { return _started.ToArray(); } }
    }

    public string[] FailedListeners
    {
        get { lock (_stateLock) { return _failed.ToArray(); } }
    }

    public int ActiveConnections
    {
        get { return Volatile.Read(ref _active); }
    }

    // 绑定所有 map 的 listen_ports；单个端口失败只记入 failed，不抛出（R5.5-5）。
    public void StartAll()
    {
        for (int i = 0; i < _targets.Length; i++)
        {
            SdTarget t = _targets[i];
            if (t == null || string.IsNullOrEmpty(t.Map)) continue;
            IPAddress mapAddr = null;
            if (!IPAddress.TryParse(t.Map, out mapAddr) || mapAddr.AddressFamily != AddressFamily.InterNetwork)
            {
                AddFailed(t.Map + ":* bad-map");
                continue;
            }
            for (int p = 0; p < _ports.Length; p++)
            {
                int port = _ports[p];
                TcpListener l = null;
                try
                {
                    l = new TcpListener(mapAddr, port);
                    try { l.ExclusiveAddressUse = true; } catch { }
                    try { l.Server.DualMode = false; } catch { }
                    l.Start(128);
                    lock (_stateLock)
                    {
                        _listeners.Add(l);
                        _listenerMaps.Add(t.Map);
                        _listenerPorts.Add(port);
                        _started.Add(t.Map + ":" + port.ToString(CultureInfo.InvariantCulture));
                    }
                    Log("listen " + t.Map + ":" + port + " -> " + t.Ip + ":" + t.Port);
                    Thread th = new Thread(delegate() { AcceptLoop(l, t); });
                    th.IsBackground = true;
                    th.Start();
                }
                catch (Exception e)
                {
                    string why = t.Map + ":" + port.ToString(CultureInfo.InvariantCulture) + " " + SdProbe.ShortErr(e);
                    AddFailed(why);
                    Log("listen-fail " + why);
                    try { if (l != null) l.Stop(); } catch { }
                }
            }
        }

        WriteCounters();
        Thread ct = new Thread(CounterLoop);
        ct.IsBackground = true;
        ct.Start();
    }

    public void Stop()
    {
        _running = false;
        lock (_stateLock)
        {
            for (int i = 0; i < _listeners.Count; i++)
            {
                try { _listeners[i].Stop(); } catch { }
            }
            _listeners.Clear();
            _listenerMaps.Clear();
            _listenerPorts.Clear();
        }
        WriteCounters();
    }

    private void AddFailed(string why)
    {
        lock (_stateLock) { _failed.Add(why); }
    }

    private void AcceptLoop(TcpListener l, SdTarget t)
    {
        while (_running)
        {
            TcpClient c = null;
            try { c = l.AcceptTcpClient(); }
            catch { break; }
            try { c.NoDelay = true; } catch { }
            Thread th = new Thread(delegate() { Handle(c, t); });
            th.IsBackground = true;
            th.Start();
        }
    }

    private SdIface PickEgress()
    {
        if (_ifaces.Length == 0) return null;
        int k = Interlocked.Increment(ref _rr);
        int idx = (k & 0x7FFFFFFF) % _ifaces.Length;
        return _ifaces[idx];
    }

    // 首选 Bind 源地址 -> 失败退 IP_UNICAST_IF(31) -> 再退默认路由。
    // usedDefault=true 表示最终没有绑定成功（计入 egressHits["default"]）。
    private Socket DialTarget(string ip, int port, SdIface eg, out string err, out bool usedDefault)
    {
        err = "";
        usedDefault = true;
        Socket s = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            s.NoDelay = true;
            if (eg != null && !string.IsNullOrEmpty(eg.Ip))
            {
                try
                {
                    s.Bind(new IPEndPoint(IPAddress.Parse(eg.Ip), 0));
                    usedDefault = false;
                }
                catch (Exception be)
                {
                    try
                    {
                        int idx = eg.IfIndex;
                        byte[] ifb = new byte[]
                        {
                            (byte)((idx >> 24) & 0xFF),
                            (byte)((idx >> 16) & 0xFF),
                            (byte)((idx >> 8) & 0xFF),
                            (byte)(idx & 0xFF)
                        };
                        s.SetSocketOption(SocketOptionLevel.IP, (SocketOptionName)31, ifb);
                        usedDefault = false;
                    }
                    catch (Exception se)
                    {
                        err = "bind:" + SdProbe.ShortErr(be) + ";unicast:" + SdProbe.ShortErr(se);
                    }
                }
            }

            try
            {
                IPAddress addr = null;
                if (!IPAddress.TryParse(ip, out addr) || addr.AddressFamily != AddressFamily.InterNetwork)
                {
                    throw new ArgumentException("bad-target-ip:" + ip);
                }
                IAsyncResult ar = s.BeginConnect(new IPEndPoint(addr, port), null, null);
                if (!ar.AsyncWaitHandle.WaitOne(10000))
                {
                    throw new TimeoutException("connect-timeout");
                }
                s.EndConnect(ar);
                s.ReceiveTimeout = _idleMs;
                s.SendTimeout = _idleMs;
                return s;
            }
            catch (Exception ce)
            {
                err = (err.Length > 0 ? err + ";" : "") + SdProbe.ShortErr(ce);
                try { s.Close(); } catch { }
                return null;
            }
        }
        catch (Exception e)
        {
            err = SdProbe.ShortErr(e);
            try { s.Close(); } catch { }
            return null;
        }
    }

    private void Handle(TcpClient client, SdTarget t)
    {
        int active = Interlocked.Increment(ref _active);
        if (active > _maxConns)
        {
            Interlocked.Decrement(ref _active);
            try { client.Close(); } catch { }
            Log("deny map=" + t.Map + " active=" + active + " max=" + _maxConns);
            return;
        }

        Stopwatch sw = Stopwatch.StartNew();
        Socket up = null;
        string egress = "default";
        long[] bytes = new long[2];
        try
        {
            // R5.5-1: 先连上游，再碰客户端。
            for (int attempt = 0; attempt < 2 && up == null; attempt++)
            {
                SdIface eg = PickEgress();
                string err = "";
                bool def = true;
                up = DialTarget(t.Ip, t.Port, eg, out err, out def);
                if (up != null)
                {
                    egress = (def || eg == null || string.IsNullOrEmpty(eg.Name)) ? "default" : eg.Name;
                }
                else
                {
                    Log("dial-fail map=" + t.Map + " target=" + t.Ip + ":" + t.Port
                        + " egress=" + (eg == null ? "default" : eg.Name) + " err=" + err);
                }
            }
            if (up == null)
            {
                // 所有绑定出口都失败时再退默认路由（不绑定任何源地址）。
                string derr = "";
                bool ddef = true;
                up = DialTarget(t.Ip, t.Port, null, out derr, out ddef);
                if (up != null) egress = "default";
                else Log("dial-fail map=" + t.Map + " target=" + t.Ip + ":" + t.Port
                    + " egress=default err=" + derr);
            }
            if (up == null) return;

            Interlocked.Increment(ref _totalConns);
            lock (_stateLock)
            {
                int v = 0;
                if (_egressHits.TryGetValue(egress, out v)) _egressHits[egress] = v + 1;
                else _egressHits[egress] = 1;
            }
            Log("open map=" + t.Map + " -> " + t.Ip + ":" + t.Port + " egress=" + egress + " active=" + active);

            NetworkStream cs = client.GetStream();
            NetworkStream us = new NetworkStream(up, true);
            try { client.ReceiveTimeout = _idleMs; client.SendTimeout = _idleMs; } catch { }
            try { up.ReceiveTimeout = _idleMs; up.SendTimeout = _idleMs; } catch { }

            Thread p1 = new Thread(delegate() { bytes[0] = Pump(cs, us, true); });
            p1.IsBackground = true;
            p1.Start();
            bytes[1] = Pump(us, cs, false);
            int joinMs = _idleMs + 5000;
            if (joinMs > 20000) joinMs = 20000;
            try { p1.Join(joinMs); } catch { }
            sw.Stop();
            Log("close map=" + t.Map + " egress=" + egress
                + " in=" + bytes[0].ToString(CultureInfo.InvariantCulture)
                + " out=" + bytes[1].ToString(CultureInfo.InvariantCulture)
                + " ms=" + sw.ElapsedMilliseconds.ToString(CultureInfo.InvariantCulture));
        }
        catch (Exception e)
        {
            Log("error map=" + t.Map + " " + SdProbe.ShortErr(e));
        }
        finally
        {
            try { if (up != null) up.Close(); } catch { }
            try { client.Close(); } catch { }
            Interlocked.Decrement(ref _active);
            WriteCounters();
        }
    }

    // 64KB 缓冲，任一方向 EOF/异常即关两端。
    private long Pump(NetworkStream from, NetworkStream to, bool inbound)
    {
        byte[] buf = new byte[65536];
        long total = 0;
        try
        {
            while (true)
            {
                int n = from.Read(buf, 0, buf.Length);
                if (n <= 0) break;
                to.Write(buf, 0, n);
                total += n;
                if (inbound) Interlocked.Add(ref _bytesIn, n);
                else Interlocked.Add(ref _bytesOut, n);
            }
        }
        catch { }
        finally
        {
            try { to.Close(); } catch { }
            try { from.Close(); } catch { }
        }
        return total;
    }

    private void CounterLoop()
    {
        while (_running)
        {
            try { WriteCounters(); } catch { }
            Thread.Sleep(10000);
        }
    }

    // <StateDir>\steam-download.counters.json —— status 读它取计数，避免为取计数再起进程。
    public void WriteCounters()
    {
        if (string.IsNullOrEmpty(_counterPath)) return;
        StringBuilder sb = new StringBuilder();
        sb.Append("{\"pid\":").Append(Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture));
        sb.Append(",\"generated\":\"").Append(DateTime.Now.ToString("o", CultureInfo.InvariantCulture)).Append("\"");
        sb.Append(",\"running\":").Append(_running ? "1" : "0");

        sb.Append(",\"listeners\":[");
        List<string> maps = new List<string>();
        List<int> ports = new List<int>();
        lock (_stateLock)
        {
            maps.AddRange(_listenerMaps);
            ports.AddRange(_listenerPorts);
        }
        for (int i = 0; i < maps.Count; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append("{\"map\":\"").Append(J(maps[i])).Append("\",\"port\":")
              .Append(ports[i].ToString(CultureInfo.InvariantCulture)).Append('}');
        }
        sb.Append(']');

        sb.Append(",\"failed\":[");
        string[] failed;
        lock (_stateLock) { failed = _failed.ToArray(); }
        for (int i = 0; i < failed.Length; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append('"').Append(J(failed[i])).Append('"');
        }
        sb.Append(']');

        sb.Append(",\"conns\":").Append(Volatile.Read(ref _active).ToString(CultureInfo.InvariantCulture));
        sb.Append(",\"total_conns\":").Append(Interlocked.Read(ref _totalConns).ToString(CultureInfo.InvariantCulture));
        sb.Append(",\"bytes_in\":").Append(Interlocked.Read(ref _bytesIn).ToString(CultureInfo.InvariantCulture));
        sb.Append(",\"bytes_out\":").Append(Interlocked.Read(ref _bytesOut).ToString(CultureInfo.InvariantCulture));

        sb.Append(",\"egress_hits\":[");
        List<KeyValuePair<string, int>> hits = new List<KeyValuePair<string, int>>();
        lock (_stateLock)
        {
            foreach (KeyValuePair<string, int> kv in _egressHits) hits.Add(kv);
        }
        for (int i = 0; i < hits.Count; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append("{\"name\":\"").Append(J(hits[i].Key)).Append("\",\"count\":")
              .Append(hits[i].Value.ToString(CultureInfo.InvariantCulture)).Append('}');
        }
        sb.Append(']');

        sb.Append(",\"ifaces\":[");
        for (int i = 0; i < _ifaces.Length; i++)
        {
            if (i > 0) sb.Append(',');
            sb.Append("{\"name\":\"").Append(J(_ifaces[i].Name)).Append("\",\"ip\":\"")
              .Append(J(_ifaces[i].Ip)).Append("\",\"ifindex\":")
              .Append(_ifaces[i].IfIndex.ToString(CultureInfo.InvariantCulture)).Append('}');
        }
        sb.Append("]}");

        string tmp = _counterPath + ".tmp";
        try { File.WriteAllText(tmp, sb.ToString(), new UTF8Encoding(false)); }
        catch { return; }
        for (int i = 0; i < 3; i++)
        {
            try
            {
                File.Copy(tmp, _counterPath, true);
                try { File.Delete(tmp); } catch { }
                return;
            }
            catch
            {
                Thread.Sleep(120);
            }
        }
    }

    private void Log(string msg)
    {
        if (string.IsNullOrEmpty(_logPath)) return;
        string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture)
                    + " [relay] " + msg + "\r\n";
        lock (_logLock)
        {
            try { File.AppendAllText(_logPath, line, new UTF8Encoding(false)); } catch { }
        }
    }

    private static string J(string s)
    {
        if (s == null) return "";
        StringBuilder b = new StringBuilder(s.Length + 8);
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (c == '"') b.Append("\\\"");
            else if (c == '\\') b.Append("\\\\");
            else if (c < ' ') b.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
            else b.Append(c);
        }
        return b.ToString();
    }
}
