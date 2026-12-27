// Program.cs — see README.md
using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new Main(args.Contains("--auto")));
    }
}

/// What happens, beside the program. Only the site's name, never which video.
static class Log
{
    static readonly string file = Path.Combine(Here, "keepnear-web-test.txt");
    public static string Here => AppDomain.CurrentDomain.BaseDirectory;
    public static void Say(string s)
    {
        try { File.AppendAllText(file, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {s}\r\n", new UTF8Encoding(true)); } catch { }
    }
}

class Main : Form
{
    readonly WebView2 web = new WebView2 { Dock = DockStyle.Fill };
    readonly FlowLayoutPanel bar = new FlowLayoutPanel { Dock = DockStyle.Top, AutoSize = true, Padding = new Padding(6), WrapContents = false };
    readonly TextBox address = new TextBox { Width = 330, Margin = new Padding(6, 6, 6, 0) };
    readonly CheckBox block = new CheckBox { Text = "屏蔽广告", Checked = true, AutoSize = true, Enabled = false, Margin = new Padding(12, 8, 6, 0) };
    readonly Label state = new Label { Dock = DockStyle.Bottom, AutoSize = false, Height = 28, TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(8, 0, 0, 0), Text = "正在准备…" };
    readonly Timer watch = new Timer { Interval = 1000 };
    readonly bool auto;
    /// To pick from: the big video sites with free videos.
    static readonly (string, string)[] sites =
    {
        ("YouTube", "https://www.youtube.com/"),
        ("哔哩哔哩", "https://www.bilibili.com/"),
        ("腾讯视频", "https://v.qq.com/"),
        ("爱奇艺", "https://www.iqiyi.com/"),
        ("优酷", "https://www.youku.com/"),
        ("芒果TV", "https://www.mgtv.com/"),
        ("抖音", "https://www.douyin.com/"),
        ("央视网", "https://tv.cctv.com/"),
        ("Dailymotion", "https://www.dailymotion.com/"),
        ("Twitch", "https://www.twitch.tv/"),
        ("Vimeo", "https://vimeo.com/watch"),
    };
    CoreWebView2BrowserExtension blocker;
    string last = "";
    int adSeconds;
    FormWindowState before;

    public Main(bool auto)
    {
        this.auto = auto;
        Text = "Keepnear 网上视频测试";
        Font = new Font("Microsoft YaHei UI", 9.5f);
        ClientSize = new Size(1280, 800);
        StartPosition = FormStartPosition.CenterScreen;
        Controls.Add(web);
        Controls.Add(state);
        Controls.Add(bar);
        void B(string t, Action a) { var b = new Button { Text = t, AutoSize = true }; b.Click += (_, __) => { if (web.CoreWebView2 != null) a(); }; bar.Controls.Add(b); }
        B("←", () => web.GoBack());
        B("→", () => web.GoForward());
        B("刷新", () => web.Reload());
        var pick = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 130, Margin = new Padding(6, 6, 0, 0), MaxDropDownItems = 20 };
        pick.Items.Add("选网站…");
        foreach (var x in sites) pick.Items.Add(x.Item1);
        pick.SelectedIndex = 0;
        pick.SelectionChangeCommitted += (_, __) => { if (pick.SelectedIndex > 0) { Go(sites[pick.SelectedIndex - 1].Item2); web.Focus(); } };
        bar.Controls.Add(pick);
        bar.Controls.Add(address);
        bar.Controls.Add(block);
        // What the program cannot see by itself on every site.
        void Mark(string t, string note) => B(t, () => { Log.Say($"MARK {Site()}: {note}, blocker {(block.Checked ? "on" : "off")}"); state.Text = "已记下：" + Site() + " " + t; });
        Mark("没广告", "no ads");
        Mark("有广告", "ads seen");
        Mark("放不了", "does not play");
        B("记录", () => System.Diagnostics.Process.Start("notepad.exe", "\"" + Path.Combine(Log.Here, "keepnear-web-test.txt") + "\""));
        address.KeyDown += (_, e) => { if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; Go(address.Text); } };
        Shown += async (_, __) => await Start();
    }

    void Go(string u)
    {
        u = u.Trim();
        if (u == "" || web.CoreWebView2 == null) return;
        if (!u.StartsWith("http://") && !u.StartsWith("https://"))
            u = u.Contains(".") && !u.Contains(" ") ? "https://" + u : "https://www.youtube.com/results?search_query=" + Uri.EscapeDataString(u);
        try { web.CoreWebView2.Navigate(u); } catch (Exception e) { state.Text = "打不开这个地址：" + e.Message; }
    }

    async Task Start()
    {
        try
        {
            var o = new CoreWebView2EnvironmentOptions(auto ? "--autoplay-policy=no-user-gesture-required" : null, "zh-CN") { AreBrowserExtensionsEnabled = true };
            var env = await CoreWebView2Environment.CreateAsync(null, Path.Combine(Log.Here, "data"), o);
            await web.EnsureCoreWebView2Async(env);
            Log.Say($"---- start, WebView2 {env.BrowserVersionString}, {Environment.OSVersion.Version}");
        }
        catch (WebView2RuntimeNotFoundException)
        {
            state.Text = "这台电脑没有 WebView2 组件，请先安装：https://go.microsoft.com/fwlink/p/?LinkId=2124703";
            return;
        }
        catch (Exception e) { Log.Say("start failed: " + e); state.Text = "启动失败：" + e.Message; return; }
        var c = web.CoreWebView2;
        c.NewWindowRequested += (_, e) => { e.Handled = true; c.Navigate(e.Uri); };
        c.SourceChanged += (_, __) => { if (!address.Focused) address.Text = c.Source; };
        c.NavigationCompleted += (_, e) => Log.Say($"page {Site()} {(e.IsSuccess ? "ok" : e.WebErrorStatus.ToString())}");
        c.ContainsFullScreenElementChanged += (_, __) => Full(c.ContainsFullScreenElement);
        c.ProcessFailed += (_, e) => Log.Say("process failed: " + e.ProcessFailedKind);
        block.CheckedChanged += async (_, __) =>
        {
            if (blocker == null) return;
            await blocker.EnableAsync(block.Checked);
            Log.Say("blocker " + (block.Checked ? "on" : "off"));
            web.Reload();
        };
        await Blocker(c);
        watch.Tick += async (_, __) => await Look();
        watch.Start();
        if (auto) await Auto(); else Go("https://www.youtube.com/");
    }

    /// The official release, fetched once, its checksum compared.
    async Task Blocker(CoreWebView2 c)
    {
        var dir = Path.Combine(Log.Here, "ublock-lite");
        try
        {
            if (!File.Exists(Path.Combine(dir, "manifest.json")))
            {
                state.Text = "正在从官方下载屏蔽广告的组件（uBlock Origin Lite）…";
                using (var http = new HttpClient { Timeout = TimeSpan.FromMinutes(5) })
                {
                    http.DefaultRequestHeaders.UserAgent.ParseAdd("Keepnear-Web-Test");
                    var js = await http.GetStringAsync("https://api.github.com/repos/uBlockOrigin/uBOL-home/releases/latest");
                    var j = (Dictionary<string, object>)new JavaScriptSerializer { MaxJsonLength = int.MaxValue }.DeserializeObject(js);
                    var a = ((object[])j["assets"]).Cast<Dictionary<string, object>>().First(x => ((string)x["name"]).Contains("chromium") && ((string)x["name"]).EndsWith(".zip"));
                    var data = await http.GetByteArrayAsync((string)a["browser_download_url"]);
                    var sum = "sha256:" + BitConverter.ToString(SHA256.Create().ComputeHash(data)).Replace("-", "").ToLowerInvariant();
                    if (!a.TryGetValue("digest", out var want) || (string)want != sum) throw new Exception("checksum differs");
                    var tmp = dir + ".new";
                    if (Directory.Exists(tmp)) Directory.Delete(tmp, true);
                    using (var z = new ZipArchive(new MemoryStream(data))) z.ExtractToDirectory(tmp);
                    var root = Path.GetDirectoryName(Directory.GetFiles(tmp, "manifest.json", SearchOption.AllDirectories).OrderBy(x => x.Length).First());
                    if (Directory.Exists(dir)) Directory.Delete(dir, true);
                    Directory.Move(root, dir);
                    if (Directory.Exists(tmp)) Directory.Delete(tmp, true);
                    Log.Say($"blocker fetched: {a["name"]}, {data.Length} bytes, checksum ok");
                }
            }
            var have = await c.Profile.GetBrowserExtensionsAsync();
            blocker = have.FirstOrDefault(x => x.Name.IndexOf("uBlock", StringComparison.OrdinalIgnoreCase) >= 0);
            if (blocker == null)
            {
                blocker = await c.Profile.AddBrowserExtensionAsync(dir);
                state.Text = "正在准备屏蔽规则…";
                await Task.Delay(8000); // it sets up its rules the first time
            }
            if (!blocker.IsEnabled) await blocker.EnableAsync(true);
            Log.Say($"blocker ready: {blocker.Name}, on {blocker.IsEnabled}");
            block.Enabled = true;
        }
        catch (Exception e)
        {
            Log.Say("blocker failed: " + e);
            block.Checked = false;
            state.Text = "屏蔽组件没装上：" + e.Message;
            await Task.Delay(auto ? 0 : 3000);
        }
    }

    string Site() { try { return new Uri(web.CoreWebView2.Source).Host; } catch { return "?"; } }

    const string See = @"(() => { const v = [...document.querySelectorAll('video')].sort((a,b)=>b.clientWidth-a.clientWidth)[0];
      const p = document.querySelector('#movie_player'), q = s => { const e = document.querySelector(s); return !!e && e.offsetHeight > 0; };
      return { ad: !!p && p.classList.contains('ad-showing') || q('.bpx-player-ad-wrap, .bilibili-player-ad'),
        wall: q('ytd-enforcement-message-view-model'), err: (document.querySelector('.ytp-error')||{innerText:''}).innerText.slice(0,120),
        t: v ? Math.floor(v.currentTime) : -1, h: v ? v.videoHeight : 0, on: !!v && !v.paused && v.readyState > 2 }; })()";

    async Task Look()
    {
        try
        {
            var s = await web.CoreWebView2.ExecuteScriptAsync(See);
            if (!(new JavaScriptSerializer().DeserializeObject(s) is Dictionary<string, object> r)) return;
            bool ad = (bool)r["ad"], wall = (bool)r["wall"], on = (bool)r["on"];
            if (ad) adSeconds++;
            var err = ((string)r["err"]).Replace("\n", " ");
            var now = $"{Site()} {(ad ? "AD" : on ? "playing" : "-")} {r["h"]}p{(wall ? " ADBLOCK-WARNING" : "")}{(err != "" ? " error: " + err : "")}";
            state.Text = (block.Checked ? "屏蔽：开" : "屏蔽：关") + "　" + (wall ? "网站提示不允许屏蔽广告" : err != "" ? "网站报错：" + err : ad ? "正在放广告" : on ? $"正在播放，{r["h"]}p" : "") + $"　共看到广告 {adSeconds} 秒";
            if (now != last) { last = now; Log.Say(now + $" at {r["t"]}s"); }
        }
        catch { }
    }

    void Full(bool on)
    {
        Log.Say("full screen " + on);
        bar.Visible = state.Visible = !on;
        if (on) { before = WindowState; WindowState = FormWindowState.Normal; FormBorderStyle = FormBorderStyle.None; WindowState = FormWindowState.Maximized; }
        else { FormBorderStyle = FormBorderStyle.Sizable; WindowState = before; }
    }

    /// For the build machine: opens some pages by itself and takes pictures.
    async Task Auto()
    {
        int n = 0;
        async Task Try(string u, int secs)
        {
            Go(u);
            await Task.Delay(secs * 1000);
            try { using (var f = File.Create(Path.Combine(Log.Here, $"shot{++n}.png"))) await web.CoreWebView2.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, f); }
            catch (Exception e) { Log.Say("picture: " + e.Message); }
        }
        // (Some ad scripts are answered with an empty stand-in, not refused:
        // several, by their size where it can be read.)
        var ad = "Promise.all(['https://cdn.taboola.com/libtrc/unknown/loader.js','https://ads.pubmatic.com/AdServer/js/pwt.js','https://widgets.outbrain.com/outbrain.js','https://static.criteo.net/js/ld/ld.js','https://www.google-analytics.com/analytics.js','https://www.youtube.com/pagead/adview?ai=1'].map(u=>fetch(u,{mode:'no-cors'}).then(()=>'loaded').catch(()=>'blocked')))";
        async Task Net(string when)
        {
            await web.CoreWebView2.ExecuteScriptAsync("window.__r='';" + ad + ".then(r=>window.__r=r.join(' '))");
            await Task.Delay(4000);
            Log.Say($"ad server {when}: " + await web.CoreWebView2.ExecuteScriptAsync("window.__r"));
        }
        await Try("https://example.com/", 5);
        await Net("with blocker");
        if (blocker != null) { await blocker.EnableAsync(false); await Try("https://example.com/", 4); await Net("without"); await blocker.EnableAsync(true); }
        foreach (var x in sites) await Try(x.Item2, 9);
        Close();
    }
}
