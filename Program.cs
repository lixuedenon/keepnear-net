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
        Application.Run(new Main(args.Contains("--auto") || args.Contains("--again"), args.Contains("--again")));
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
    /// Own rules: 0 none, 1 no ad films, 2 an empty answer about ads, 3 no
    /// addresses of ad films.
    int own = 1, stopped;
    CoreWebView2Environment env_;
    FormWindowState before;

    readonly bool again;

    public Main(bool auto, bool again)
    {
        this.auto = auto;
        this.again = again;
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
            var env = env_ = await CoreWebView2Environment.CreateAsync(null, Path.Combine(Log.Here, "data"), o);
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
        // iQIYI: the lists leave its film ads alone. They come from another
        // place (videos/other) than the film (videos/vts).
        c.AddWebResourceRequestedFilter("*.iqiyi.com/videos/other/*", CoreWebView2WebResourceContext.All);
        c.AddWebResourceRequestedFilter("*.71edge.com/videos/other/*", CoreWebView2WebResourceContext.All);
        c.AddWebResourceRequestedFilter("*cupid.iqiyi.com/mixer*", CoreWebView2WebResourceContext.All);
        c.WebResourceRequested += (_, e) =>
        {
            if (!block.Checked || own == 0) return;
            var u = e.Request.Uri;
            var head = "Access-Control-Allow-Origin: https://www.iqiyi.com\r\nAccess-Control-Allow-Credentials: true\r\n";
            if (u.Contains("/mixer"))
            {
                if (own == 2) e.Response = env_.CreateWebResourceResponse(new MemoryStream(Encoding.UTF8.GetBytes("{}")), 200, "OK", head + "Content-Type: application/json");
                return;
            }
            if (own == 1 || own == 3 && u.Contains("pcw-data")) { e.Response = env_.CreateWebResourceResponse(null, 404, "Not Found", head); stopped++; }
        };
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
            await Rules(c);
            await Works(c);
            if (!works)
            {
                // Installed but idle: taken out and put in once more.
                Log.Say("blocker put in again");
                await blocker.RemoveAsync();
                blocker = await c.Profile.AddBrowserExtensionAsync(dir);
                state.Text = "屏蔽没有生效，正在重装一次…";
                await Task.Delay(10000);
                await Rules(c);
                await Works(c);
            }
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

    /// Which rule lists are on. The one for Chinese sites is off unless the
    /// blocker takes the browser for a Chinese one: made sure of here, on
    /// the blocker's own settings page.
    async Task Rules(CoreWebView2 c)
    {
        try
        {
            var there = new TaskCompletionSource<bool>();
            void Done(object _, CoreWebView2NavigationCompletedEventArgs e) => there.TrySetResult(e.IsSuccess);
            c.NavigationCompleted += Done;
            c.Navigate($"chrome-extension://{blocker.Id}/dashboard.html");
            await Task.WhenAny(there.Task, Task.Delay(10000));
            c.NavigationCompleted -= Done;
            async Task<string> Ask(string js)
            {
                await c.ExecuteScriptAsync("window.__k=null;(async()=>{const S=m=>chrome.runtime.sendMessage(m);" + js + "})().then(x=>window.__k=JSON.stringify(x??'ok')).catch(e=>window.__k='error '+e)");
                for (int i = 0; i < 80; i++)
                {
                    await Task.Delay(250);
                    var x = await c.ExecuteScriptAsync("window.__k");
                    if (x != "null") return x;
                }
                return "no answer";
            }
            Log.Say("languages " + await c.ExecuteScriptAsync("navigator.languages.join()"));
            Log.Say("rules before: " + await Ask("return [await S({what:'getEnabledRulesets'}), await S({what:'getDefaultFilteringMode'})]"));
            Log.Say("set: " + await Ask("const on=await S({what:'getEnabledRulesets'}); if(!on.includes('chn-0')) await S({what:'applyRulesets',enabledRulesets:[...on,'chn-0']}); if((await S({what:'getDefaultFilteringMode'}))<2) await S({what:'setDefaultFilteringMode',level:2}); return 'done'"));
            Log.Say("rules now: " + await Ask("return [await S({what:'getEnabledRulesets'}), await S({what:'getDefaultFilteringMode'})]"));
        }
        catch (Exception e) { Log.Say("rules: " + e.Message); }
    }

    /// Does it really block? Known ad addresses are asked for from an empty
    /// page; said below the page and in the notes.
    bool works;
    async Task Works(CoreWebView2 c)
    {
        try
        {
            state.Text = "正在检查屏蔽有没有生效…";
            var there = new TaskCompletionSource<bool>();
            void Done(object _, CoreWebView2NavigationCompletedEventArgs e) => there.TrySetResult(e.IsSuccess);
            c.NavigationCompleted += Done;
            c.Navigate("https://example.com/");
            await Task.WhenAny(there.Task, Task.Delay(10000));
            c.NavigationCompleted -= Done;
            await c.ExecuteScriptAsync("window.__r=null;Promise.all(['https://ads.pubmatic.com/AdServer/js/pwt.js','https://static.criteo.net/js/ld/ld.js','https://ad.youku.com/vp?x=1','https://cupid.iqiyi.com/show2?x=1'].map(u=>Promise.race([fetch(u,{mode:'no-cors'}).then(()=>'loaded').catch(()=>'blocked'),new Promise(k=>setTimeout(()=>k('slow'),5000))]))).then(x=>window.__r=x.join(' '))");
            string x = "null";
            for (int i = 0; i < 30 && x == "null"; i++) { await Task.Delay(250); x = await c.ExecuteScriptAsync("window.__r"); }
            works = x.Split(new[] { "blocked" }, StringSplitOptions.None).Length - 1 >= 3;
            Log.Say($"blocker check: {x} -> {(works ? "works" : "DOES NOT WORK")}");
        }
        catch (Exception e) { Log.Say("check: " + e.Message); }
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
            state.Text = (!block.Checked ? "屏蔽：关" : works ? "屏蔽：已生效" : "屏蔽：没有生效！请把「记录」发给我") + "　" + (wall ? "网站提示不允许屏蔽广告" : err != "" ? "网站报错：" + err : ad ? "正在放广告" : on ? $"正在播放，{r["h"]}p" : "") + $"　共看到广告 {adSeconds} 秒";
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

    /// For the build machine: opens the sites by itself, a free video on
    /// each, with and without the blocker, and notes where the pictures
    /// come from.
    async Task Auto()
    {
        int n = 0;
        var c = web.CoreWebView2;
        var media = new Dictionary<string, int>();
        c.WebResourceResponseReceived += (_, e) =>
        {
            try
            {
                var u = new Uri(e.Request.Uri);
                string t = ""; try { t = e.Response.Headers.GetHeader("Content-Type"); } catch { }
                var ads = System.Text.RegularExpressions.Regex.IsMatch(e.Request.Uri, @"cupid|atm\.|/ad[/?._]|[?&]ad|da\.mgtv|\.gdt\.|iusmob|admaster|miaozhen|yk-ssp|adx", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
                if (!ads && !t.StartsWith("video") && !t.Contains("mpegurl") && !System.Text.RegularExpressions.Regex.IsMatch(u.AbsolutePath, @"\.(ts|mp4|m3u8|f4v|m4s|265ts)$")) return;
                var key = $"{(ads ? "AD? " : "")}{u.Host}{string.Concat(u.AbsolutePath.Split('/').Take(4).Select(x => x == "" ? "" : "/" + (x.Length > 24 ? x.Substring(0, 24) + "~" : x)))} [{t.Split(';')[0]}] {e.Response.StatusCode}";
                media[key] = media.TryGetValue(key, out var k) ? k + 1 : 1;
            }
            catch { }
        };
        async Task Shot(string what)
        {
            try { using (var f = File.Create(Path.Combine(Log.Here, $"shot{++n:00}-{what}.png"))) await c.CapturePreviewAsync(CoreWebView2CapturePreviewImageFormat.Png, f); }
            catch (Exception e) { Log.Say("picture: " + e.Message); }
        }
        const string look = @"(() => { const vs=[...document.querySelectorAll('video')].map(v=>`${v.clientWidth}x${v.clientHeight} ${v.paused?'paused':'on'} ${v.currentTime.toFixed(0)}/${(v.duration||0).toFixed(0)}s ${(v.currentSrc||'').slice(0,60)}`);
          const ad=[...document.querySelectorAll('body *')].filter(e=>e.children.length<4&&e.offsetHeight>0&&e.offsetHeight<80&&/广告/.test(e.innerText||'')&&(e.innerText||'').length<40).map(e=>e.innerText.replace(/\s+/g,' ')).slice(0,4);
          return vs.join(' | ')+' ## '+ad.join(' / ')+' ## '+document.title.slice(0,40); })()";
        string Str(string json) => new JavaScriptSerializer().DeserializeObject(json) as string ?? "";
        async Task Level(int level)
        {
            c.Navigate($"chrome-extension://{blocker.Id}/dashboard.html");
            await Task.Delay(2500);
            await c.ExecuteScriptAsync($"window.__k=null;chrome.runtime.sendMessage({{what:'setDefaultFilteringMode',level:{level}}}).then(x=>window.__k=x)");
            await Task.Delay(2500);
            Log.Say($"blocker level {level}: " + await c.ExecuteScriptAsync("window.__k"));
        }
        /// Seconds of an ad before the film, as the page itself counts them.
        const string ads = @"(() => { const t=[...document.querySelectorAll('body *')].filter(e=>e.children.length<5&&e.offsetHeight>0&&e.offsetHeight<90&&e.offsetWidth<420).map(e=>(e.innerText||'').replace(/\s+/g,' ')).filter(x=>x.length<40&&/(\d+ ?秒?.{0,6}(广告|关闭|VIP可|会员可|会员免)|(广告|剩余).{0,4}\d+)/.test(x)); return t.slice(0,2).join(' / ').slice(0,80); })()";
        async Task<int> Watch(string link, string name, string run, int rounds)
        {
            media.Clear();
            Go(link);
            int seen = 0;
            for (int i = 1; i <= rounds; i++)
            {
                await Task.Delay(4000);
                if (i == 2) await c.ExecuteScriptAsync("document.querySelectorAll('video').forEach(v=>{v.muted=true;v.play().catch(()=>{})})");
                var a = Str(await c.ExecuteScriptAsync(ads));
                if (a != "") seen++;
                if (i % 2 == 0 || a != "") Log.Say($"   {i * 4}s ad[{a}] {Str(await c.ExecuteScriptAsync(look))}");
                if (i == 4) await Shot(name + "-" + run);
            }
            return seen;
        }
        var found = new Dictionary<string, string>();
        await blocker.EnableAsync(false);
        var must = new[] { ("youku", "https://v.youku.com/video?vid="), ("mgtv", "https://www.mgtv.com/b/893964/24905936.html"), ("qq", "https://v.qq.com/x/cover/mzc00200t43uluk/f4103lfec4k.html") };
        if (again)
        {
            // Opened a second time, nothing touched: does it still work?
            await blocker.EnableAsync(true);
            foreach (var x in must.Skip(1)) Log.Say($"   RESULT second start {x.Item1}: ad seen {await Watch(x.Item2, x.Item1, "again", 5)} of 5 times");
            Close();
            return;
        }
        c.WebResourceResponseReceived += async (_, e) =>
        {
            if (own != 0 || !e.Request.Uri.Contains("/mixer")) return;
            try { using (var r = new StreamReader(await e.Response.GetContentAsync())) { var t = await r.ReadToEndAsync(); Log.Say($"   mixer {t.Length}: {System.Text.RegularExpressions.Regex.Replace(t, "https?:[^\"]*", "URL").Substring(0, Math.Min(1500, t.Length)).Replace("\n", " ")}"); } } catch { }
        };
        await blocker.EnableAsync(true);
        var links = new List<string>();
        foreach (var home in new[] { "https://www.iqiyi.com/dianshiju/", "https://so.iqiyi.com/so/q_" + Uri.EscapeDataString("电视剧 免费") })
        {
            Go(home);
            await Task.Delay(9000);
            links.AddRange(Str(await c.ExecuteScriptAsync("(()=>{const r=/iqiyi\\.com\\/v_\\w+\\.html/;return [...new Set([...document.querySelectorAll('a[href]')].filter(x=>r.test(x.href)).map(x=>x.href.split('?')[0]))].slice(0,4).join('|')})()")).Split('|').Where(x => x != ""));
        }
        links.Add("https://www.iqiyi.com/v_1xt0ks9yync.html");
        links = links.Distinct().ToList();
        own = 0;
        string one = null;
        foreach (var l in links) { int ad = await Watch(l, "iqiyi", "lists", 3); Log.Say($"   {l}: ad seen {ad} of 3 times"); if (ad > 0) { one = l; break; } }
        if (one != null)
            foreach (var way in new[] { 1, 2, 3 })
            {
                own = way; stopped = 0;
                Log.Say($"   RESULT iqiyi own {way}: ad seen {await Watch(one, "iqiyi", "own" + way, 9)} of 9 times, stopped {stopped}");
                foreach (var m in media.OrderByDescending(x => x.Value).Take(14)) Log.Say($"   {m.Value}x {m.Key}");
            }
        Close();
    }
}
