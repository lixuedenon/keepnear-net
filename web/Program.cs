// web/Program.cs — keepnear-web.exe: a window for watching video sites, with
// ads left out. Opened by Keepnear (player → 网上视频). Only the basics:
// no downloads, no permissions, nothing sent anywhere.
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
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;
using Timer = System.Windows.Forms.Timer;

static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
        // One window: opened again, the one there comes to the front.
        using (var one = new Mutex(true, "KeepnearWeb", out var first))
        using (var show = new EventWaitHandle(false, EventResetMode.AutoReset, "KeepnearWebShow"))
        {
            if (!first) { show.Set(); return; }
            // A fault is noted down, the window stays.
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += (_, e) => Log.Say("fault: " + e.Exception);
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            string After(string name) { var i = Array.IndexOf(args, name); return i >= 0 && i + 1 < args.Length ? args[i + 1] : null; }
            T.Load(After("--ui"));
            var w = new Window(args.Contains("--try") || args.Contains("--try-again"), args.Contains("--try-again"));
            var t = new Thread(() => { while (true) { show.WaitOne(); try { w.BeginInvoke((Action)w.ToFront); } catch { } } }) { IsBackground = true };
            t.Start();
            Application.Run(w);
        }
    }
}

/// Words, in Keepnear's language (it writes them to a file for us).
static class T
{
    static readonly Dictionary<string, string> words = new Dictionary<string, string>
    {
        ["title"] = "Keepnear 网上视频", ["address"] = "网址，或者要找的视频",
        ["on"] = "屏蔽广告：开", ["off"] = "屏蔽广告：关", ["again"] = "又有广告了", ["lang"] = "zh-CN",
        ["preparing"] = "正在准备屏蔽广告…", ["first"] = "第一次用，正在下载屏蔽广告的组件（uBlock Origin Lite，约 10 MB）…",
        ["notworking"] = "屏蔽广告没有生效：{0}", ["looking"] = "正在取最新的屏蔽规则…", ["checking"] = "正在检查屏蔽有没有生效…",
        ["renewed"] = "已换成最新的规则，网页重新打开了。请看看还有没有广告。",
        ["stronger"] = "规则已经是最新的，改用了更强的屏蔽，网页重新打开了。请看看还有没有广告。",
        ["cannot"] = "已经是最新的规则，这个网站的新广告暂时还去不掉。", ["report"] = "打开记录",
        ["reporthint"] = "记录里只有网站名和广告来自哪里，没有你看了什么。把它发给我们，修好后会自动更新。",
        ["nonet"] = "没能取到最新的规则，请检查网络后再试。", ["nodownload"] = "这个窗口只用来看，没有下载「{0}」。",
        ["cannotopen"] = "打不开：{0}", ["needwebview"] = "这台电脑缺少微软的 WebView2 组件，装上以后才能用。现在打开微软的下载页面吗？",
        ["pick"] = "选一个网站", ["ok"] = "知道了",
    };

    /// Words newer than Keepnear may know (it passes its own when it has
    /// them): keep signed in, sign out everywhere, the question, done.
    static readonly Dictionary<string, string[]> own = new Dictionary<string, string[]>
    {
        ["zh-CN"] = new[] { "保持登录", "退出所有网站的登录", "所有网站都会退出登录，下次要重新登录。要继续吗？", "已经退出所有网站的登录。", "已关闭「保持登录」：关掉这个窗口时，所有网站都会退出登录。" },
        ["zh-TW"] = new[] { "保持登入", "登出所有網站", "所有網站都會登出，下次要重新登入。要繼續嗎？", "已經登出所有網站。", "已關閉「保持登入」：關掉這個視窗時，所有網站都會登出。" },
        ["en"] = new[] { "Keep me signed in", "Sign out of all sites", "You will be signed out of all sites and have to sign in again. Continue?", "Signed out of all sites.", "“Keep me signed in” is off: closing this window signs you out of all sites." },
        ["ja"] = new[] { "ログイン状態を保つ", "すべてのサイトからログアウト", "すべてのサイトからログアウトし、次回は再ログインが必要です。続けますか？", "すべてのサイトからログアウトしました。", "「ログイン状態を保つ」はオフです。このウィンドウを閉じると、すべてのサイトからログアウトします。" },
        ["ko"] = new[] { "로그인 상태 유지", "모든 사이트에서 로그아웃", "모든 사이트에서 로그아웃되며 다시 로그인해야 합니다. 계속할까요?", "모든 사이트에서 로그아웃했습니다.", "‘로그인 상태 유지’가 꺼졌습니다. 이 창을 닫으면 모든 사이트에서 로그아웃됩니다." },
        ["de"] = new[] { "Angemeldet bleiben", "Von allen Seiten abmelden", "Du wirst von allen Seiten abgemeldet und musst dich neu anmelden. Fortfahren?", "Von allen Seiten abgemeldet.", "„Angemeldet bleiben“ ist aus: Beim Schließen dieses Fensters wirst du von allen Seiten abgemeldet." },
        ["fr"] = new[] { "Rester connecté", "Se déconnecter de tous les sites", "Vous serez déconnecté de tous les sites et devrez vous reconnecter. Continuer ?", "Déconnecté de tous les sites.", "« Rester connecté » est désactivé : fermer cette fenêtre vous déconnecte de tous les sites." },
        ["es"] = new[] { "Mantener la sesión iniciada", "Cerrar sesión en todos los sitios", "Se cerrará la sesión en todos los sitios y tendrás que iniciarla de nuevo. ¿Continuar?", "Sesión cerrada en todos los sitios.", "«Mantener la sesión iniciada» está desactivado: al cerrar esta ventana se cierra la sesión en todos los sitios." },
        ["pt"] = new[] { "Manter conectado", "Sair de todos os sites", "Você sairá de todos os sites e terá de entrar de novo. Continuar?", "Você saiu de todos os sites.", "“Manter conectado” está desligado: ao fechar esta janela, você sai de todos os sites." },
        ["it"] = new[] { "Resta connesso", "Esci da tutti i siti", "Uscirai da tutti i siti e dovrai accedere di nuovo. Continuare?", "Uscito da tutti i siti.", "«Resta connesso» è disattivato: chiudendo questa finestra esci da tutti i siti." },
        ["ru"] = new[] { "Оставаться в системе", "Выйти со всех сайтов", "Вы выйдете со всех сайтов, и придётся войти снова. Продолжить?", "Вы вышли со всех сайтов.", "«Оставаться в системе» выключено: при закрытии окна вы выйдете со всех сайтов." },
        ["ar"] = new[] { "البقاء مسجّل الدخول", "تسجيل الخروج من كل المواقع", "سيُسجَّل خروجك من كل المواقع وعليك الدخول من جديد. هل تتابع؟", "سُجّل خروجك من كل المواقع.", "«البقاء مسجّل الدخول» متوقف: إغلاق هذه النافذة يسجّل خروجك من كل المواقع." },
        ["hi"] = new[] { "साइन इन रखें", "सभी साइटों से साइन आउट करें", "आप सभी साइटों से साइन आउट हो जाएँगे और फिर साइन इन करना होगा। जारी रखें?", "सभी साइटों से साइन आउट हो गया।", "“साइन इन रखें” बंद है: यह विंडो बंद करने पर सभी साइटों से साइन आउट हो जाएगा।" },
        ["id"] = new[] { "Tetap masuk", "Keluar dari semua situs", "Anda akan keluar dari semua situs dan harus masuk lagi. Lanjutkan?", "Sudah keluar dari semua situs.", "“Tetap masuk” dimatikan: menutup jendela ini akan mengeluarkan Anda dari semua situs." },
        ["th"] = new[] { "คงการเข้าสู่ระบบไว้", "ออกจากระบบทุกเว็บไซต์", "คุณจะออกจากระบบทุกเว็บไซต์และต้องเข้าสู่ระบบใหม่ ดำเนินการต่อไหม", "ออกจากระบบทุกเว็บไซต์แล้ว", "ปิด “คงการเข้าสู่ระบบไว้” แล้ว: เมื่อปิดหน้าต่างนี้จะออกจากระบบทุกเว็บไซต์" },
        ["tr"] = new[] { "Oturumum açık kalsın", "Tüm sitelerden çıkış yap", "Tüm sitelerden çıkış yapılacak ve yeniden giriş yapmanız gerekecek. Devam edilsin mi?", "Tüm sitelerden çıkış yapıldı.", "“Oturumum açık kalsın” kapalı: bu pencere kapanınca tüm sitelerden çıkış yapılır." },
        ["vi"] = new[] { "Giữ đăng nhập", "Đăng xuất khỏi mọi trang", "Bạn sẽ bị đăng xuất khỏi mọi trang và phải đăng nhập lại. Tiếp tục?", "Đã đăng xuất khỏi mọi trang.", "Đã tắt “Giữ đăng nhập”: đóng cửa sổ này sẽ đăng xuất khỏi mọi trang." },
    };

    public static void Load(string file)
    {
        Read(file);
        var lang = words["lang"];
        if (!own.TryGetValue(lang, out var w) && !own.TryGetValue(lang.Split('-')[0], out w)) w = own["en"];
        var keys = new[] { "keep", "signout", "signoutask", "signedout", "keepoff" };
        for (int i = 0; i < keys.Length; i++) words[keys[i]] = w[i];
    }

    static void Read(string file)
    {
        try
        {
            if (file == null || !File.Exists(file)) return;
            foreach (var w in new JavaScriptSerializer().Deserialize<Dictionary<string, string>>(File.ReadAllText(file, Encoding.UTF8)))
                if (words.ContainsKey(w.Key) && !string.IsNullOrEmpty(w.Value)) words[w.Key] = w.Value;
        }
        catch { }
    }

    public static string R(string key, string with = null) => with == null ? words[key] : words[key].Replace("{0}", with);
}

/// What happens, for finding faults. Never which site or video.
static class Log
{
    static readonly string file = Path.Combine(Here, "web-log.txt");
    public static string Here => AppDomain.CurrentDomain.BaseDirectory;
    public static void Say(string s)
    {
        try
        {
            if (File.Exists(file) && new FileInfo(file).Length > 300000) File.Delete(file);
            File.AppendAllText(file, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {s}\r\n", new UTF8Encoding(true));
        }
        catch { }
    }

    /// The list of times something went online, shown in Keepnear.
    public static void Online(string what)
    {
        try
        {
            var ms = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalMilliseconds;
            File.AppendAllText(Path.Combine(Here, "net-log.jsonl"), new JavaScriptSerializer().Serialize(new Dictionary<string, object> { ["t"] = ms, ["k"] = "update", ["s"] = "github.com", ["w"] = what }) + "\n", new UTF8Encoding(false));
        }
        catch { }
    }
}

/// Our own few rules: a fixed answer to a request. Data only.
class Answer
{
    public string match, type, body, origin;
    Regex r;
    public bool Good() =>
        match != null && match.Length > 14 && match.Length < 300 && Regex.IsMatch(match, @"^\*://[\w*.-]*[\w-]+\.[a-z]{2,}/") &&
        (type == "application/json" || type == "text/plain" || type == "text/xml") && body != null && body.Length < 4000 &&
        (origin == null || Regex.IsMatch(origin, @"^https://[\w.-]+$"));
    public bool Fits(string uri) => (r = r ?? new Regex("^" + Regex.Escape(match).Replace("\\*", ".*") + "$", RegexOptions.IgnoreCase)).IsMatch(uri);
}

class Window : Form
{
    static readonly (string, string)[] sites =
    {
        ("YouTube", "https://www.youtube.com/"), ("哔哩哔哩", "https://www.bilibili.com/"), ("腾讯视频", "https://v.qq.com/"),
        ("爱奇艺", "https://www.iqiyi.com/"), ("优酷", "https://www.youku.com/"), ("芒果TV", "https://www.mgtv.com/"),
        ("抖音", "https://www.douyin.com/"), ("央视网", "https://tv.cctv.com/"), ("Dailymotion", "https://www.dailymotion.com/"),
        ("Twitch", "https://www.twitch.tv/"), ("Vimeo", "https://vimeo.com/watch"),
    };
    const string HomeAt = "https://keepnear-home.example/index.html";
    static bool Out(string uri) => uri.StartsWith("http") && !uri.StartsWith("https://keepnear-home.example/");
    const string RulesAt = "https://raw.githubusercontent.com/lixuedenon/keepnear-net/main/web/rules.json";
    const string BlockerAt = "https://api.github.com/repos/uBlockOrigin/uBOL-home/releases/latest";

    readonly WebView2 web = new WebView2 { Dock = DockStyle.Fill };
    /// For the blocker's settings page and the check: never seen.
    readonly WebView2 back = new WebView2 { Size = new Size(1, 1), Location = new Point(0, 0) };
    readonly TableLayoutPanel bar = new TableLayoutPanel { Dock = DockStyle.Top, Height = 48, BackColor = Color.White, Padding = new Padding(8, 6, 8, 6), RowCount = 1 };
    readonly TextBox address = new TextBox { Dock = DockStyle.Fill, BorderStyle = BorderStyle.FixedSingle, Margin = new Padding(8, 5, 8, 0) };
    readonly Button block = new Button(), again = new Button();
    readonly Panel note = new Panel { Dock = DockStyle.Top, Height = 0, BackColor = Color.FromArgb(255, 247, 224), Visible = false };
    readonly Label noteText = new Label { Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(14, 0, 0, 0) };
    readonly Button noteOk = new Button(), noteMore = new Button();
    readonly ToolStripMenuItem keep = new ToolStripMenuItem(T.R("keep")) { CheckOnClick = true };
    ContextMenuStrip menu;
    Button dots;
    readonly bool trying, tryAgain;
    /// Sign-in windows of sites that are open.
    readonly List<Form> popups = new List<Form>();

    CoreWebView2Environment env;
    CoreWebView2BrowserExtension blocker;
    List<Answer> answers = new List<Answer>();
    int rulesVersion;
    bool blocking = true, works, strong, busy;
    readonly TaskCompletionSource<bool> ready = new TaskCompletionSource<bool>();
    FormWindowState before;
    /// Where pictures and ad answers of this page came from (for the report).
    readonly Dictionary<string, int> from = new Dictionary<string, int>();

    static string Dir(string n) => Path.Combine(Log.Here, n);
    static string BlockerDir => Dir("ublock-lite");

    public Window(bool trying, bool tryAgain)
    {
        this.trying = trying; this.tryAgain = tryAgain;
        Text = T.R("title");
        Font = new Font("Microsoft YaHei UI", 9.5f);
        BackColor = Color.White;
        ClientSize = new Size(1280, 800);
        MinimumSize = new Size(640, 420);
        StartPosition = FormStartPosition.CenterScreen;
        try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

        Button Icon_(string glyph, string name, Action a)
        {
            var b = new Button { Text = glyph, Font = new Font("Segoe MDL2 Assets", 11f), AccessibleName = name, Width = 38, Height = 34, Margin = new Padding(1), FlatStyle = FlatStyle.Flat, TabStop = false };
            b.FlatAppearance.BorderSize = 0;
            b.FlatAppearance.MouseOverBackColor = Color.FromArgb(238, 243, 252);
            b.Click += (_, __) => { if (web.CoreWebView2 != null) a(); };
            return b;
        }
        void Plain(Button b, Color fore)
        {
            b.AutoSize = true; b.Height = 34; b.FlatStyle = FlatStyle.Flat; b.ForeColor = fore; b.Margin = new Padding(3, 1, 3, 1); b.Padding = new Padding(6, 0, 6, 0); b.TabStop = false;
            b.FlatAppearance.BorderColor = Color.FromArgb(214, 222, 236);
        }
        // "⋯": staying signed in.
        var menu = new ContextMenuStrip { Font = Font };
        var signOut = new ToolStripMenuItem(T.R("signout"));
        menu.Items.Add(keep);
        menu.Items.Add(signOut);
        keep.Checked = !File.Exists(Forget);
        keep.Click += (_, __) =>
        {
            try { if (keep.Checked) File.Delete(Forget); else File.WriteAllText(Forget, ""); } catch (Exception e) { Log.Say("keep: " + e.Message); }
            Note(keep.Checked ? null : T.R("keepoff"));
        };
        signOut.Click += async (_, __) =>
        {
            if (MessageBox.Show(this, T.R("signoutask"), T.R("signout"), MessageBoxButtons.OKCancel) != DialogResult.OK) return;
            try { await SignOut(); Home(); Note(T.R("signedout")); } catch (Exception e) { Log.Say("sign out: " + e); Note(T.R("cannotopen", e.Message)); }
        };
        this.menu = menu;
        dots = Icon_("\uE712", "more", () => menu.Show(dots, new Point(dots.Width - menu.PreferredSize.Width, dots.Height)));
        var items = new Control[]
        {
            Icon_("\uE80F", "home", Home), Icon_("\uE72B", "back", () => web.GoBack()), Icon_("\uE72A", "forward", () => web.GoForward()), Icon_("\uE72C", "refresh", () => web.Reload()),
            address, block, again, dots,
        };
        bar.ColumnCount = items.Length;
        foreach (var x in items)
        {
            bar.ColumnStyles.Add(x == address ? new ColumnStyle(SizeType.Percent, 100) : new ColumnStyle(SizeType.AutoSize));
            bar.Controls.Add(x);
        }
        Plain(block, Color.FromArgb(22, 128, 61));
        Plain(again, Color.FromArgb(45, 55, 72));
        again.Text = T.R("again");
        block.Click += async (_, __) => await Switch();
        again.Click += async (_, __) => await Again();
        Plain(noteOk, Color.FromArgb(45, 55, 72)); noteOk.Text = T.R("ok"); noteOk.Dock = DockStyle.Right; noteOk.FlatAppearance.BorderSize = 0;
        Plain(noteMore, Color.FromArgb(37, 99, 235)); noteMore.Text = T.R("report"); noteMore.Dock = DockStyle.Right; noteMore.FlatAppearance.BorderSize = 0;
        noteOk.Click += (_, __) => Note(null);
        noteMore.Click += (_, __) => { try { System.Diagnostics.Process.Start("notepad.exe", "\"" + Dir("web-ads.txt") + "\""); } catch { } };
        note.Controls.Add(noteText); note.Controls.Add(noteMore); note.Controls.Add(noteOk);
        address.KeyDown += (_, e) => { if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; Go(address.Text); } };
        address.HandleCreated += (_, __) => SendMessage(address.Handle, 0x1501, (IntPtr)1, T.R("address")); // the grey hint
        Controls.Add(web);
        Controls.Add(note);
        Controls.Add(bar);
        Controls.Add(back);
        back.SendToBack();
        Shown += async (_, __) => await Start();
        Face();
    }

    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, string l);

    public void ToFront()
    {
        if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
        TopMost = true; TopMost = false;
        Activate();
    }

    void Face()
    {
        block.Text = T.R(blocking ? "on" : "off");
        block.BackColor = blocking ? Color.FromArgb(232, 246, 237) : Color.FromArgb(243, 244, 246);
        block.ForeColor = blocking ? Color.FromArgb(22, 128, 61) : Color.FromArgb(75, 85, 99);
        again.Enabled = !busy && blocking;
    }

    void Note(string text, bool more = false)
    {
        note.Visible = text != null;
        note.Height = text == null ? 0 : 44 * DeviceDpi / 96;
        noteText.Text = text ?? "";
        noteMore.Visible = more;
        noteOk.Visible = !busy;
        note.Refresh();
    }

    void Home()
    {
        from.Clear();
        var tiles = string.Concat(sites.Select(s => $"<a href='{s.Item2}'>{WebUtility.HtmlEncode(s.Item1)}</a>"));
        // A page of its own, so that "back" finds it again.
        File.WriteAllText(Dir("web-home\\index.html"), "<!doctype html><meta charset=utf-8><title>.</title><style>body{font:16px 'Microsoft YaHei UI',system-ui;background:#f4f7fd;color:#1c2433;margin:0;padding:48px 8%}h1{font-size:22px;font-weight:600;margin:0 0 20px}"
            + "div{display:grid;grid-template-columns:repeat(auto-fill,minmax(180px,1fr));gap:16px}a{background:#fff;border:1px solid #e3e8f2;border-radius:14px;padding:30px 12px;text-align:center;text-decoration:none;color:#1c2433;font-size:17px}a:hover,a:focus{border-color:#2f6bff;color:#2f6bff;outline:0}</style>"
            + $"<h1>{WebUtility.HtmlEncode(T.R("pick"))}</h1><div>{tiles}</div>", new UTF8Encoding(false));
        web.CoreWebView2.Navigate(HomeAt);
    }

    void Go(string u)
    {
        u = u.Trim();
        if (u == "" || web.CoreWebView2 == null) return;
        if (!u.StartsWith("http://") && !u.StartsWith("https://"))
            u = u.Contains(".") && !u.Contains(" ") ? "https://" + u : "https://www.youtube.com/results?search_query=" + Uri.EscapeDataString(u);
        try { web.CoreWebView2.Navigate(u); web.Focus(); } catch (Exception e) { Note(T.R("cannotopen", e.Message)); }
    }

    async Task Start()
    {
        try
        {
            var o = new CoreWebView2EnvironmentOptions(
                // Some WebView2 versions (152–155) try to sign in to Windows at
                // every start and fail, which can lock the account
                // (WebView2Feedback #5722); this keeps them from it.
                "--disable-features=AutofillAiWalletPrivatePasses" + (trying ? " --autoplay-policy=no-user-gesture-required" : ""), T.R("lang")) { AreBrowserExtensionsEnabled = true };
            env = await CoreWebView2Environment.CreateAsync(null, Dir("web-data"), o);
            await web.EnsureCoreWebView2Async(env);
            await back.EnsureCoreWebView2Async(env);
            Log.Say($"---- start, WebView2 {env.BrowserVersionString}, Windows {Environment.OSVersion.Version}");
        }
        catch (WebView2RuntimeNotFoundException)
        {
            Log.Say("no WebView2 on this PC");
            if (!trying && MessageBox.Show(this, T.R("needwebview"), Text, MessageBoxButtons.OKCancel) == DialogResult.OK)
                System.Diagnostics.Process.Start("https://go.microsoft.com/fwlink/p/?LinkId=2124703");
            Close();
            return;
        }
        catch (Exception e) { Log.Say("start failed: " + e); Note(T.R("cannotopen", e.Message)); return; }
        var c = web.CoreWebView2;
        await Rules_(c);
        c.NewWindowRequested += async (_, e) => await NewWindow(e, true);
        c.SourceChanged += (_, __) => { if (!address.Focused) address.Text = Out(c.Source) ? c.Source : ""; };
        c.DocumentTitleChanged += (_, __) => Text = Out(c.Source) && c.DocumentTitle != "" ? c.DocumentTitle + " - " + T.R("title") : T.R("title");
        c.ContainsFullScreenElementChanged += (_, __) => Full(c.ContainsFullScreenElement);
        c.ProcessFailed += (_, e) => Log.Say("process failed: " + e.ProcessFailedKind);
        // A site opened while the blocker is still being got ready waits for it.
        c.NavigationStarting += async (_, e) =>
        {
            if (!Out(e.Uri)) return;
            from.Clear();
            if (ready.Task.IsCompleted) return;
            e.Cancel = true;
            await Task.WhenAny(ready.Task, Task.Delay(60000));
            ready.TrySetResult(false);
            c.Navigate(e.Uri);
        };
        c.WebResourceRequested += (_, e) =>
        {
            if (!blocking) return;
            var a = answers.FirstOrDefault(x => x.Fits(e.Request.Uri));
            if (a == null) return;
            e.Response = env.CreateWebResourceResponse(new MemoryStream(Encoding.UTF8.GetBytes(a.body)), 200, "OK",
                (a.origin == null ? "" : $"Access-Control-Allow-Origin: {a.origin}\r\nAccess-Control-Allow-Credentials: true\r\n") + "Content-Type: " + a.type);
        };
        c.WebResourceResponseReceived += (_, e) => Seen(e);
        try { strong = File.Exists(Dir("web-strong")); } catch { }
        Directory.CreateDirectory(Dir("web-home"));
        c.SetVirtualHostNameToFolderMapping("keepnear-home.example", Dir("web-home"), CoreWebView2HostResourceAccessKind.DenyCors);
        Use(Read());
        // Not to stay signed in, and the last closing could not see to it.
        if (!keep.Checked) { try { await SignOut(); } catch (Exception e) { Log.Say("sign out: " + e.Message); } }
        Home();
        var often = new Timer { Interval = 5 * 60 * 1000 };
        often.Tick += async (_, __) => { try { await Stay(); } catch { } };
        often.Start();
        await Prepare();
        ready.TrySetResult(true);
        if (tryAgain) { await TryAgain(); return; }
        if (trying) { await Try(); return; }
        // Once a day, quietly: newer rules.
        if (Due("web-checked", 24)) { try { await Newer(true); } catch (Exception e) { Log.Say("daily: " + e.Message); } }
    }

    // ---------------------------------------------------------- signing in

    /// On Google's sign-in pages: no passkeys. Windows would ask for this
    /// PC's PIN, and that way in often fails in a window like this one; so
    /// Google asks for address and password. Nothing typed is looked at.
    const string NoPasskeys = "if(/^accounts\\.(google\\.[a-z.]+|youtube\\.com)$/.test(location.hostname)){try{Object.defineProperty(window,'PublicKeyCredential',{value:undefined,configurable:true});"
        + "if(navigator.credentials){const no=()=>Promise.reject(new DOMException('','NotAllowedError'));navigator.credentials.get=no;navigator.credentials.create=no}}catch(e){}}";

    /// What holds for every page shown here, also in sign-in windows.
    async Task Rules_(CoreWebView2 c)
    {
        var s = c.Settings;
        s.AreDevToolsEnabled = trying; s.IsPasswordAutosaveEnabled = false; s.IsGeneralAutofillEnabled = false; s.IsStatusBarEnabled = false;
        // Apps of the sites: not started from here. No camera, place, notices.
        c.LaunchingExternalUriScheme += (_, e) => e.Cancel = true;
        c.PermissionRequested += (_, e) => { if (e.PermissionKind != CoreWebView2PermissionKind.Autoplay) e.State = CoreWebView2PermissionState.Deny; };
        c.DownloadStarting += (_, e) => { e.Cancel = true; Note(T.R("nodownload", Path.GetFileName(e.ResultFilePath))); };
        await c.AddScriptToExecuteOnDocumentCreatedAsync(NoPasskeys);
    }

    /// A page wants another window. A small one of its own (signing in with
    /// another account): really opened, as it reports back to its page.
    /// Anything else goes on here. One nobody clicked for: not at all.
    async Task NewWindow(CoreWebView2NewWindowRequestedEventArgs e, bool main)
    {
        e.Handled = true;
        if (!e.IsUserInitiated) { Log.Say("a window nobody asked for: not opened"); return; }
        var f = e.WindowFeatures;
        if (!main || !f.HasSize || popups.Count >= 3)
        {
            if (e.Uri.StartsWith("http")) web.CoreWebView2.Navigate(e.Uri);
            return;
        }
        var wait = e.GetDeferral();
        try
        {
            var k = DeviceDpi / 96.0;
            var view = new WebView2 { Dock = DockStyle.Fill };
            var w = new Form
            {
                Text = T.R("title"), Icon = Icon, ShowInTaskbar = false, MinimizeBox = false, StartPosition = FormStartPosition.Manual,
                ClientSize = new Size((int)(k * Math.Max(420, Math.Min(1000, (int)f.Width))), (int)(k * Math.Max(480, Math.Min(760, (int)f.Height)))),
            };
            w.Location = new Point(Math.Max(0, Left + (Width - w.Width) / 2), Math.Max(0, Top + (Height - w.Height) / 2));
            w.Controls.Add(view);
            popups.Add(w);
            w.FormClosed += (_, __) => { popups.Remove(w); view.Dispose(); w.Dispose(); };
            w.Show(this);
            await view.EnsureCoreWebView2Async(env);
            var p = view.CoreWebView2;
            await Rules_(p);
            // Whose page it is stands in the title: a password may be asked for.
            void Name() { try { w.Text = new Uri(p.Source).Host + " — " + p.DocumentTitle; } catch { } }
            p.SourceChanged += (_, __) => Name();
            p.DocumentTitleChanged += (_, __) => Name();
            p.WindowCloseRequested += (_, __) => BeginInvoke((Action)w.Close);
            p.NewWindowRequested += async (_, x) => await NewWindow(x, false);
            e.NewWindow = p;
        }
        catch (Exception x) { Log.Say("sign-in window: " + x); }
        finally { wait.Complete(); }
    }

    static string Forget => Dir("web-forget");

    /// Sites whose sign-in ends with the browser: kept for 30 days instead.
    async Task<int> Stay()
    {
        if (!keep.Checked || web.CoreWebView2 == null) return 0;
        var m = web.CoreWebView2.CookieManager;
        var n = 0;
        foreach (var x in await m.GetCookiesAsync(null))
        {
            if (!x.IsSession) continue;
            try { x.Expires = DateTime.Now.AddDays(30); m.AddOrUpdateCookie(x); n++; } catch { }
        }
        return n;
    }

    async Task SignOut()
    {
        await web.CoreWebView2.Profile.ClearBrowsingDataAsync(CoreWebView2BrowsingDataKinds.Cookies | CoreWebView2BrowsingDataKinds.AllDomStorage);
        Log.Say("signed out of all sites");
    }

    bool leaving;
    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        base.OnFormClosing(e);
        if (leaving || e.Cancel || web.CoreWebView2 == null || e.CloseReason == CloseReason.WindowsShutDown || e.CloseReason == CloseReason.TaskManagerClosing) return;
        // First the sign-ins (a moment at most), then really closed.
        leaving = true;
        e.Cancel = true;
        Hide();
        Leave();
    }

    async void Leave()
    {
        try
        {
            web.CoreWebView2.Stop();
            var t = keep.Checked ? (Task)Stay() : SignOut();
            if (await Task.WhenAny(t, Task.Delay(2000)) == t) await t;
            await Task.Delay(100);
        }
        catch (Exception e) { Log.Say("leaving: " + e.Message); }
        Close();
    }

    static bool Due(string mark, int hours)
    {
        try { return DateTime.UtcNow - File.GetLastWriteTimeUtc(Dir(mark)) > TimeSpan.FromHours(hours); } catch { return true; }
    }

    // ------------------------------------------------------------- rules

    /// The newest of what was fetched and what came with this program.
    static string Read()
    {
        string own;
        using (var r = new StreamReader(typeof(Window).Assembly.GetManifestResourceStream("rules.json"), Encoding.UTF8)) own = r.ReadToEnd();
        try { var got = File.ReadAllText(Dir("web-rules.json"), Encoding.UTF8); if (Version(got) > Version(own)) return got; } catch { }
        return own;
    }

    static int Version(string json) { try { return Convert.ToInt32(new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(json)["version"]); } catch { return 0; } }

    void Use(string json)
    {
        var c = web.CoreWebView2;
        foreach (var a in answers) c.RemoveWebResourceRequestedFilter(a.match, CoreWebView2WebResourceContext.All);
        try
        {
            var j = new JavaScriptSerializer().Deserialize<Dictionary<string, object>>(json);
            answers = new JavaScriptSerializer().ConvertToType<List<Answer>>(j["answers"]).Where(a => a.Good()).Take(60).ToList();
        }
        catch (Exception e) { Log.Say("rules: " + e.Message); answers = new List<Answer>(); }
        foreach (var a in answers) c.AddWebResourceRequestedFilter(a.match, CoreWebView2WebResourceContext.All);
        rulesVersion = Version(json);
        Log.Say($"own rules {rulesVersion}: {answers.Count}");
    }

    static HttpClient Http()
    {
        var h = new HttpClient { Timeout = TimeSpan.FromMinutes(3) };
        h.DefaultRequestHeaders.UserAgent.ParseAdd("keepnear-web");
        return h;
    }

    string BlockerVersion()
    {
        try { return (string)new JavaScriptSerializer { MaxJsonLength = int.MaxValue }.Deserialize<Dictionary<string, object>>(File.ReadAllText(Path.Combine(BlockerDir, "manifest.json")))["version"]; } catch { return null; }
    }

    /// The blocker's official release, its checksum compared. True: a newer
    /// one is there now (in "ublock-lite.new" until it can be put in).
    async Task<bool> FetchBlocker(HttpClient http)
    {
        var j = (Dictionary<string, object>)new JavaScriptSerializer { MaxJsonLength = int.MaxValue }.DeserializeObject(await http.GetStringAsync(BlockerAt));
        var a = ((object[])j["assets"]).Cast<Dictionary<string, object>>().First(x => ((string)x["name"]).Contains("chromium") && ((string)x["name"]).EndsWith(".zip"));
        var have = BlockerVersion();
        if (have != null && ((string)a["name"]).Contains(have)) return false;
        var data = await http.GetByteArrayAsync((string)a["browser_download_url"]);
        var sum = "sha256:" + BitConverter.ToString(SHA256.Create().ComputeHash(data)).Replace("-", "").ToLowerInvariant();
        if (!a.TryGetValue("digest", out var want) || (string)want != sum) throw new Exception("checksum differs");
        var tmp = BlockerDir + ".tmp";
        if (Directory.Exists(tmp)) Directory.Delete(tmp, true);
        using (var z = new ZipArchive(new MemoryStream(data))) z.ExtractToDirectory(tmp);
        var root = Path.GetDirectoryName(Directory.GetFiles(tmp, "manifest.json", SearchOption.AllDirectories).OrderBy(x => x.Length).First());
        var next = BlockerDir + ".new";
        if (Directory.Exists(next)) Directory.Delete(next, true);
        Directory.Move(root, next);
        if (Directory.Exists(tmp)) Directory.Delete(tmp, true);
        Log.Say($"blocker fetched: {a["name"]}, {data.Length} bytes, checksum ok");
        Log.Online((string)a["name"]);
        return true;
    }

    /// Installs what is in "ublock-lite.new" (or the one there, again).
    async Task PutIn()
    {
        foreach (var x in await web.CoreWebView2.Profile.GetBrowserExtensionsAsync())
            if (x.Name.IndexOf("uBlock", StringComparison.OrdinalIgnoreCase) >= 0) await x.RemoveAsync();
        var next = BlockerDir + ".new";
        if (Directory.Exists(next))
        {
            for (int i = 0; ; i++)
            {
                try { if (Directory.Exists(BlockerDir)) Directory.Delete(BlockerDir, true); Directory.Move(next, BlockerDir); break; }
                catch when (i < 10) { await Task.Delay(300); }
            }
        }
        blocker = await web.CoreWebView2.Profile.AddBrowserExtensionAsync(BlockerDir);
        await Task.Delay(8000); // it sets up its rules
        await Lists();
    }

    async Task Prepare()
    {
        busy = true; Face();
        try
        {
            if (Directory.Exists(BlockerDir + ".new") || BlockerVersion() == null)
            {
                if (!Directory.Exists(BlockerDir + ".new")) { Note(T.R("first")); using (var h = Http()) await FetchBlocker(h); }
                Note(T.R("preparing"));
                await PutIn();
            }
            else
            {
                blocker = (await web.CoreWebView2.Profile.GetBrowserExtensionsAsync()).FirstOrDefault(x => x.Name.IndexOf("uBlock", StringComparison.OrdinalIgnoreCase) >= 0);
                if (blocker == null) { Note(T.R("preparing")); await PutIn(); }
                else { if (!blocker.IsEnabled) await blocker.EnableAsync(true); await Lists(); }
            }
            await Check();
            if (!works) { Log.Say("blocker put in again"); Note(T.R("preparing")); await PutIn(); await Check(); }
            busy = false;
            Note(works ? null : T.R("notworking", "check"));
        }
        catch (Exception e)
        {
            busy = false;
            Log.Say("blocker failed: " + e);
            Note(T.R("notworking", e.Message));
        }
        Face();
    }

    async Task Behind(string url)
    {
        var there = new TaskCompletionSource<bool>();
        void Done(object _, CoreWebView2NavigationCompletedEventArgs e) => there.TrySetResult(e.IsSuccess);
        back.CoreWebView2.NavigationCompleted += Done;
        back.CoreWebView2.Navigate(url);
        await Task.WhenAny(there.Task, Task.Delay(10000));
        back.CoreWebView2.NavigationCompleted -= Done;
    }

    async Task<string> Ask(string js)
    {
        await back.CoreWebView2.ExecuteScriptAsync("window.__k=null;(async()=>{const S=m=>chrome.runtime.sendMessage(m);" + js + "})().then(x=>window.__k=JSON.stringify(x??'ok')).catch(e=>window.__k='error '+e)");
        for (int i = 0; i < 80; i++)
        {
            await Task.Delay(250);
            var x = await back.CoreWebView2.ExecuteScriptAsync("window.__k");
            if (x != "null") return x;
        }
        return "no answer";
    }

    /// The list for Chinese sites on, whatever this PC's language; the
    /// stronger way when it was asked for.
    async Task Lists()
    {
        await Behind($"chrome-extension://{blocker.Id}/dashboard.html");
        var level = strong ? 3 : 2;
        Log.Say($"lists: " + await Ask("const on=await S({what:'getEnabledRulesets'}); if(!on.includes('chn-0')) await S({what:'applyRulesets',enabledRulesets:[...on,'chn-0']}); if((await S({what:'getDefaultFilteringMode'}))!==" + level + ") await S({what:'setDefaultFilteringMode',level:" + level + "}); return [(await S({what:'getEnabledRulesets'})).join(' '), await S({what:'getDefaultFilteringMode'})]"));
        await Behind("about:blank");
    }

    /// Does it really block? Known ad addresses, asked for from an empty page.
    async Task Check()
    {
        await Behind("https://example.com/");
        await back.CoreWebView2.ExecuteScriptAsync("window.__r=null;Promise.all(['https://ads.pubmatic.com/AdServer/js/pwt.js','https://static.criteo.net/js/ld/ld.js','https://ad.youku.com/vp?x=1','https://cupid.iqiyi.com/show2?x=1'].map(u=>Promise.race([fetch(u,{mode:'no-cors'}).then(()=>'loaded').catch(()=>'blocked'),new Promise(k=>setTimeout(()=>k('slow'),5000))]))).then(x=>window.__r=x.join(' '))");
        string x = "null";
        for (int i = 0; i < 30 && x == "null"; i++) { await Task.Delay(250); x = await back.CoreWebView2.ExecuteScriptAsync("window.__r"); }
        works = x.Split(new[] { "blocked" }, StringSplitOptions.None).Length - 1 >= 3;
        Log.Say($"blocker {BlockerVersion()} check: {x} -> {(works ? "works" : "DOES NOT WORK")}");
        await Behind("about:blank");
    }

    async Task Switch()
    {
        if (busy || blocker == null) return;
        blocking = !blocking;
        Face();
        await blocker.EnableAsync(blocking);
        Log.Say("blocking " + (blocking ? "on" : "off"));
        if (Out(web.CoreWebView2.Source)) web.Reload();
    }

    /// Newer rules, ours and the blocker's. [quiet]: put in at the next start.
    /// True: something newer is in use now.
    async Task<bool> Newer(bool quiet)
    {
        var any = false;
        using (var h = Http())
        {
            var got = await h.GetStringAsync(RulesAt + "?" + DateTime.UtcNow.Ticks);
            if (Version(got) > rulesVersion && got.Length < 200000)
            {
                File.WriteAllText(Dir("web-rules.json"), got, new UTF8Encoding(false));
                Use(got);
                Log.Online("web rules " + rulesVersion);
                any = true;
            }
            if (!quiet || Due("ublock-lite.checked", 72))
            {
                if (await FetchBlocker(h) && !quiet) { await PutIn(); any = true; }
                File.WriteAllText(Dir("ublock-lite.checked"), "");
            }
        }
        File.WriteAllText(Dir("web-checked"), "");
        Log.Say($"looked for newer rules: {(any ? "yes" : "none")}");
        return any;
    }

    // ----------------------------------------------- "there are ads again"

    /// Everything that can be done here, step by step: newest rules; does it
    /// work at all; the stronger way. Then the page anew. Still ads on the
    /// same site after that: a note of where they come from, to be sent.
    async Task Again()
    {
        if (busy || web.CoreWebView2 == null) return;
        busy = true; Face();
        var page = web.CoreWebView2.Source;
        var site = Site();
        string say; var more = false;
        try
        {
            WriteReport(site);
            Note(T.R("looking"));
            var net = true; var newer = false;
            try { newer = await Newer(false); } catch (Exception e) { net = false; Log.Say("newer: " + e.Message); }
            Note(T.R("checking"));
            await Check();
            var repaired = false;
            if (!works) { await PutIn(); await Check(); repaired = works; }
            if (newer || repaired) { say = T.R("renewed"); }
            else if (!net) say = T.R("nonet");
            else if (!strong)
            {
                strong = true;
                File.WriteAllText(Dir("web-strong"), "");
                await Lists();
                say = T.R("stronger");
            }
            else { say = T.R("cannot") + " " + T.R("reporthint"); more = true; }
            if (!works) say = T.R("notworking", "check");
            Log.Say($"ads again: newer {newer}, repaired {repaired}, net {net}, strong {strong}, works {works}");
            if (!more && Out(page))
            {
                await web.CoreWebView2.Profile.ClearBrowsingDataAsync(CoreWebView2BrowsingDataKinds.DiskCache);
                web.CoreWebView2.Navigate(page);
            }
        }
        catch (Exception e) { say = T.R("notworking", e.Message); Log.Say("again: " + e); }
        busy = false;
        Face();
        Note(say, more);
    }

    string Site() { try { return new Uri(web.CoreWebView2.Source).Host; } catch { return "?"; } }

    void Seen(CoreWebView2WebResourceResponseReceivedEventArgs e)
    {
        try
        {
            if (!Out(e.Request.Uri)) return;
            var u = new Uri(e.Request.Uri);
            string t = ""; try { t = e.Response.Headers.GetHeader("Content-Type"); } catch { }
            var ad = Regex.IsMatch(u.Host + u.AbsolutePath, @"cupid|atm\.|/ads?[/._]|(^|\.)ads?\.|da\.mgtv|\.gdt\.|iusmob|admaster|miaozhen|adx|pagead|doubleclick", RegexOptions.IgnoreCase);
            if (!ad && !t.StartsWith("video") && !t.Contains("mpegurl") && !Regex.IsMatch(u.AbsolutePath, @"\.(ts|mp4|m3u8|f4v|m4s)$")) return;
            // Where from, not what: the first parts of the address, long
            // names (which video) cut.
            var key = $"{(ad ? "ad? " : "")}{u.Host}{string.Concat(u.AbsolutePath.Split('/').Skip(1).Take(3).Select(x => "/" + (x.Length > 14 ? x.Substring(0, 6) + "~" : x)))} [{t.Split(';')[0]}] {e.Response.StatusCode}";
            if (from.Count < 200 || from.ContainsKey(key)) from[key] = from.TryGetValue(key, out var k) ? k + 1 : 1;
        }
        catch { }
    }

    void WriteReport(string site)
    {
        try
        {
            var s = new StringBuilder();
            s.AppendLine("Keepnear 网上视频 / web video: ads").AppendLine($"{DateTime.Now:yyyy-MM-dd HH:mm}  {site}");
            s.AppendLine($"rules {rulesVersion}, uBlock Origin Lite {BlockerVersion()}, works {works}, stronger {strong}, WebView2 {env.BrowserVersionString}").AppendLine();
            foreach (var x in from.OrderByDescending(x => x.Key.StartsWith("ad?")).ThenByDescending(x => x.Value).Take(80)) s.AppendLine($"{x.Value,4}  {x.Key}");
            File.WriteAllText(Dir("web-ads.txt"), s.ToString(), new UTF8Encoding(true));
        }
        catch (Exception e) { Log.Say("report: " + e.Message); }
    }

    protected override bool ProcessCmdKey(ref Message m, Keys k)
    {
        if (k == Keys.F5 && web.CoreWebView2 != null) { web.Reload(); return true; }
        if (k == (Keys.Control | Keys.L)) { address.Focus(); address.SelectAll(); return true; }
        return base.ProcessCmdKey(ref m, k);
    }

    void Full(bool on)
    {
        SuspendLayout();
        bar.Visible = !on;
        note.Visible = !on && noteText.Text != "";
        if (on) { before = WindowState; WindowState = FormWindowState.Normal; FormBorderStyle = FormBorderStyle.None; WindowState = FormWindowState.Maximized; }
        else { FormBorderStyle = FormBorderStyle.Sizable; WindowState = before; }
        ResumeLayout();
    }

    // ------------------------------------------------ the build machine

    int shots;
    void Shot(string name)
    {
        try { using (var b = new Bitmap(Width, Height)) { using (var g = Graphics.FromImage(b)) g.CopyFromScreen(Location, Point.Empty, Size); b.Save(Dir($"shot{++shots:00}-{name}.png")); } }
        catch (Exception e) { Log.Say("picture: " + e.Message); }
    }

    async Task<string> Js(string js)
    {
        var r = await web.CoreWebView2.CallDevToolsProtocolMethodAsync("Runtime.evaluate", new JavaScriptSerializer().Serialize(new Dictionary<string, object> { ["expression"] = js, ["userGesture"] = true, ["returnByValue"] = true }));
        var m = Regex.Match(r, "\"value\":(\"(?:[^\"\\\\]|\\\\.)*\"|[\\w.]+)");
        return m.Success ? m.Groups[1].Value.Trim('"') : r;
    }

    /// Signing in: no passkeys at Google's only; sign-in windows; staying.
    async Task TrySignIn()
    {
        Log.Say("TRY passkeys here: " + await Js("typeof PublicKeyCredential"));
        Go("https://accounts.google.com/ServiceLogin?service=youtube");
        await Task.Delay(6000);
        Log.Say("TRY passkeys at Google: " + await Js("location.hostname+' '+typeof PublicKeyCredential+' '+!!document.querySelector('input[type=email]')")); Shot("google");
        Home(); await Task.Delay(2000);
        await Js("window.w=window.open('https://example.com/','x','width=500,height=500');1");
        await Task.Delay(4000);
        Log.Say($"TRY sign-in window: {popups.Count} open, known to its page: {await Js("!!window.w&&!window.w.closed")}, title {popups.FirstOrDefault()?.Text}"); Shot("popup");
        await Js("window.w.close();1"); await Task.Delay(1500);
        Log.Say("TRY sign-in window closed by its page: " + (popups.Count == 0));
        // (A click counts for some seconds.)
        await Task.Delay(8000);
        await web.CoreWebView2.ExecuteScriptAsync("window.open('https://example.com/','y','width=500,height=500')"); await Task.Delay(1500);
        Log.Say("TRY windows nobody clicked for: " + popups.Count);
        await Js("document.cookie='a=1;secure;path=/';document.cookie='__Host-b=2;secure;path=/';1");
        Log.Say($"TRY made to last: {await Stay()}, then {await Stay()}; now {await Js("document.cookie")}");
        // Left as a site would: made anew just before closing.
        await Js("document.cookie='c=3;secure;path=/';1");
    }

    /// --try-again: after --try, a second start.
    async Task TryAgain()
    {
        dots.PerformClick(); await Task.Delay(1000); Shot("again-menu"); menu.Close();
        Log.Say("TRY still signed in: " + await Js("document.cookie"));
        await SignOut();
        Log.Say("TRY signed out: [" + await Js("document.cookie") + "]");
        await Check();
        Log.Say("TRY blocking after signing out: " + works);
        Close();
    }

    /// --try: opens a few sites by itself, presses the button, takes pictures.
    async Task Try()
    {
        ToFront();
        await Task.Delay(1500); Shot("home");
        const string ads = @"(() => { const t=[...document.querySelectorAll('body *')].filter(e=>e.children.length<5&&e.offsetHeight>0&&e.offsetHeight<90&&e.offsetWidth<420).map(e=>(e.innerText||'').replace(/\s+/g,' ')).filter(x=>x.length<40&&/(\d+ ?秒?.{0,6}(广告|关闭|VIP可|会员可|会员免)|(广告|剩余).{0,4}\d+|跳过广告)/.test(x)); return t.slice(0,1).join('')+' | '+[...document.querySelectorAll('video')].map(v=>v.currentTime.toFixed(0)+'/'+(v.duration||0).toFixed(0)).join(' '); })()";
        foreach (var (n, u) in new[] { ("iqiyi", "https://www.iqiyi.com/v_1f4nyu05vso.html"), ("mgtv", "https://www.mgtv.com/b/893964/24905936.html"), ("qq", "https://v.qq.com/x/cover/mzc00200t43uluk/f4103lfec4k.html") })
        {
            Go(u);
            for (int i = 0; i < 4; i++) { await Task.Delay(4000); Log.Say($"TRY {n}: {await web.CoreWebView2.ExecuteScriptAsync(ads)}"); }
            Shot(n);
        }
        await Again(); Log.Say("TRY again 1: " + noteText.Text); await Task.Delay(1500); Shot("again1");
        await Task.Delay(9000);
        await Again(); Log.Say("TRY again 2: " + noteText.Text); await Task.Delay(1500); Shot("again2");
        while (web.CanGoBack && Out(web.CoreWebView2.Source)) { web.GoBack(); await Task.Delay(2500); }
        Log.Say("TRY back at the start page: " + !Out(web.CoreWebView2.Source)); Shot("back");
        foreach (var l in File.ReadAllLines(Dir("web-ads.txt")).Take(14)) Log.Say("   " + l);
        await TrySignIn();
        Close();
    }
}
