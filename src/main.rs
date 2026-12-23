// src/main.rs
//! Keepnear 打洞测试: can two PCs in different homes reach each other
//! directly, with no port open in either router? A trial, not part of
//! Keepnear. Iroh's public servers only introduce the two; test data is sent
//! only while the connection is direct.
use std::{
    fs::OpenOptions,
    io::{BufRead, Write},
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::PathBuf,
    str::FromStr,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{Context, Result, anyhow, bail};
use iroh::{
    Endpoint, EndpointAddr, TransportAddr,
    endpoint::{Connection, PortmapperConfig, RecvStream, RelayMode, SendStream, presets},
};
use iroh_tickets::endpoint::EndpointTicket;
use n0_watcher::Watcher;
use tokio::{sync::mpsc, time::timeout};

const ALPN: &[u8] = b"keepnear-p2p-test/1";
const PREFIX: &str = "KNTEST-";
const CHUNK: usize = 64 * 1024;
/// Each way.
const DATA: usize = 20 * 1024 * 1024;
const WAIT_DIRECT: Duration = Duration::from_secs(40);

static REPORT: OnceLock<Mutex<Option<std::fs::File>>> = OnceLock::new();

/// On the screen and into the report file.
fn say(text: impl AsRef<str>) {
    let t = text.as_ref();
    println!("{t}");
    if let Some(f) = REPORT.get().and_then(|m| m.lock().ok()).as_mut().and_then(|g| g.as_mut()) {
        let _ = writeln!(f, "{t}\r");
        let _ = f.flush();
    }
}

fn open_report() -> Option<PathBuf> {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let name = format!("keepnear-p2p-test-{secs}.txt");
    let beside = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.to_path_buf()));
    for dir in [beside, Some(std::env::temp_dir())].into_iter().flatten() {
        let path = dir.join(&name);
        if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&path) {
            let _ = f.write_all("\u{feff}".as_bytes());
            let _ = REPORT.set(Mutex::new(Some(f)));
            return Some(path);
        }
    }
    None
}

async fn endpoint(v4_only: bool) -> Result<Endpoint> {
    // No address is published anywhere (Minimal): the code carries it all.
    // No UPnP: the question is whether it works without any open port.
    let mut b = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Default)
        .portmapper_config(PortmapperConfig::Disabled)
        .alpns(vec![ALPN.to_vec()]);
    #[cfg(feature = "sim")]
    if let Ok(url) = std::env::var("P2P_RELAY") {
        let url = iroh::RelayUrl::from_str(&url)?;
        let quic = iroh_relay::RelayQuicConfig::new(7842);
        let map = iroh_relay::RelayMap::from(iroh_relay::RelayConfig::new(url, Some(quic)));
        b = b.relay_mode(RelayMode::Custom(map)).ca_tls_config(iroh_relay::tls::CaTlsConfig::insecure_skip_verify());
    }
    if v4_only {
        b = b.clear_ip_transports().bind_addr(SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)))?;
    }
    b.bind().await.map_err(|e| anyhow!("{e:#}"))
}

/// What the servers see of this PC: its public addresses, and whether its
/// router gives every destination another port (then punching is hard).
async fn public_of(ep: &Endpoint) -> (Option<IpAddr>, Option<IpAddr>, Option<bool>) {
    let mut w = ep.net_report();
    let r = timeout(Duration::from_secs(10), w.initialized()).await.ok();
    match r {
        Some(r) => (
            r.global_v4.map(|a| IpAddr::V4(*a.ip())),
            r.global_v6.map(|a| IpAddr::V6(*a.ip())),
            r.mapping_varies_by_dest(),
        ),
        None => (None, None, None),
    }
}

fn hello_of(p: &(Option<IpAddr>, Option<IpAddr>, Option<bool>)) -> String {
    let s = |a: &Option<IpAddr>| a.map(|a| a.to_string()).unwrap_or_default();
    format!("{}|{}|{}", s(&p.0), s(&p.1), p.2.map(|b| b as u8 + 1).unwrap_or(0))
}

fn hard_text(v: &str) -> &'static str {
    match v {
        "1" => "容易打洞",
        "2" => "不容易打洞（每个对象换一个端口）",
        _ => "没测出来",
    }
}

/// Both behind the same router?
fn same_home(mine: &str, theirs: &str) -> bool {
    let (a, b): (Vec<_>, Vec<_>) = (mine.split('|').collect(), theirs.split('|').collect());
    if a.len() < 2 || b.len() < 2 {
        return false;
    }
    if !a[0].is_empty() && a[0] == b[0] {
        return true;
    }
    match (a[1].parse::<std::net::Ipv6Addr>(), b[1].parse::<std::net::Ipv6Addr>()) {
        (Ok(x), Ok(y)) => x.segments()[..4] == y.segments()[..4],
        _ => false,
    }
}

#[derive(Clone, Debug)]
enum Way {
    Direct(SocketAddr, Duration),
    Relay,
    None,
}

/// The way application data goes now.
fn way(conn: &Connection) -> Way {
    for p in conn.paths().iter() {
        if p.is_selected() {
            return match p.remote_addr() {
                TransportAddr::Ip(a) => Way::Direct(*a, p.rtt()),
                _ => Way::Relay,
            };
        }
    }
    Way::None
}

fn is_direct(conn: &Connection) -> bool {
    matches!(way(conn), Way::Direct(..))
}

fn home_addr(a: &SocketAddr) -> bool {
    match a.ip() {
        IpAddr::V4(v) => v.is_private() || v.is_link_local() || v.is_loopback(),
        IpAddr::V6(v) => match v.to_ipv4_mapped() {
            Some(v) => v.is_private() || v.is_loopback(),
            None => v.is_loopback() || (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80,
        },
    }
}

async fn put(s: &mut SendStream, kind: u8, data: &[u8]) -> Result<()> {
    let mut h = [0u8; 5];
    h[0] = kind;
    h[1..].copy_from_slice(&(data.len() as u32).to_be_bytes());
    s.write_all(&h).await?;
    s.write_all(data).await?;
    Ok(())
}

async fn get(r: &mut RecvStream) -> Result<(u8, Vec<u8>)> {
    timeout(Duration::from_secs(90), async {
        let mut h = [0u8; 5];
        r.read_exact(&mut h).await?;
        let n = u32::from_be_bytes([h[1], h[2], h[3], h[4]]) as usize;
        if n > CHUNK {
            bail!("对方发来的内容不对");
        }
        let mut d = vec![0u8; n];
        r.read_exact(&mut d).await?;
        Ok((h[0], d))
    })
    .await
    .context("对方 90 秒没有回应")?
}

async fn expect(r: &mut RecvStream, kind: u8) -> Result<Vec<u8>> {
    let (k, d) = get(r).await?;
    if k != kind {
        bail!("对方发来的内容不对（{} / {}）", k as char, kind as char);
    }
    Ok(d)
}

/// Sends the test data; stops at once when the way is no longer direct.
async fn send_data(conn: &Connection, s: &mut SendStream, r: &mut RecvStream) -> Result<()> {
    let block: Vec<u8> = (0..CHUNK).map(|i| (i.wrapping_mul(2654435761) >> 11) as u8).collect();
    let mut sent = 0;
    while sent < DATA {
        if !is_direct(conn) {
            say("  中途不再是直连，停止发送（不经服务器传测试数据）");
            break;
        }
        put(s, b'U', &block).await?;
        sent += CHUNK;
    }
    put(s, b'E', &[]).await?;
    let d = expect(r, b'R').await?;
    say(format!("  发给对方：{}", String::from_utf8_lossy(&d)));
    Ok(())
}

async fn take_data(s: &mut SendStream, r: &mut RecvStream) -> Result<()> {
    let mut n = 0usize;
    let mut t0 = None;
    loop {
        let (k, d) = get(r).await?;
        match k {
            b'U' => {
                t0.get_or_insert_with(Instant::now);
                n += d.len();
            }
            b'E' => break,
            _ => bail!("对方发来的内容不对"),
        }
    }
    let secs = t0.map(|t: Instant| t.elapsed().as_secs_f64()).unwrap_or(0.0).max(0.001);
    let mb = n as f64 / 1048576.0;
    let text = format!("{mb:.0} MB，每秒 {:.1} MB", mb / secs);
    say(format!("  从对方收：{text}"));
    put(s, b'R', text.as_bytes()).await
}

/// The whole test over one connection. True: direct, over IPv6.
async fn run(conn: &Connection, caller: bool, mine: &str) -> Result<(bool, bool)> {
    let t0 = Instant::now();
    let (mut s, mut r) = if caller { conn.open_bi().await? } else { conn.accept_bi().await? };
    let theirs = if caller {
        put(&mut s, b'H', mine.as_bytes()).await?;
        expect(&mut r, b'H').await?
    } else {
        let t = expect(&mut r, b'H').await?;
        put(&mut s, b'H', mine.as_bytes()).await?;
        t
    };
    let theirs = String::from_utf8_lossy(&theirs).into_owned();
    let their_kind = theirs.split('|').nth(2).unwrap_or("").to_string();
    say(format!("  对方的网络：{}", hard_text(&their_kind)));
    let same = same_home(mine, &theirs);

    say(format!("  已经找到对方，正在打洞（最多等 {} 秒）…", WAIT_DIRECT.as_secs()));
    while !is_direct(conn) && t0.elapsed() < WAIT_DIRECT && conn.close_reason().is_none() {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let took = t0.elapsed();
    let now = way(conn);
    let ok = matches!(now, Way::Direct(..));
    put(&mut s, b'D', &[ok as u8]).await?;
    let other = expect(&mut r, b'D').await?.first() == Some(&1);
    let mut v6 = false;
    if let Way::Direct(a, rtt) = &now {
        v6 = matches!(a.ip(), IpAddr::V6(v) if v.to_ipv4_mapped().is_none());
        say(format!(
            "  直连了：{}，对方地址 {a}，用了 {:.1} 秒，来回 {} 毫秒",
            if v6 { "IPv6" } else { "IPv4" },
            took.as_secs_f64(),
            rtt.as_millis()
        ));
    }
    let home = same || matches!(&now, Way::Direct(a, _) if home_addr(a));
    if ok && other {
        say("  测速度（两个方向各 20 MB）…");
        if caller {
            send_data(conn, &mut s, &mut r).await?;
            take_data(&mut s, &mut r).await?;
        } else {
            take_data(&mut s, &mut r).await?;
            send_data(conn, &mut s, &mut r).await?;
        }
        say("  看能不能一直连着（1 分钟）…");
        let (mut good, mut all) = (0, 0);
        for _ in 0..12 {
            if caller {
                tokio::time::sleep(Duration::from_secs(5)).await;
                put(&mut s, b'P', &[]).await?;
                expect(&mut r, b'P').await?;
            } else {
                expect(&mut r, b'P').await?;
                put(&mut s, b'P', &[]).await?;
            }
            all += 1;
            good += is_direct(conn) as i32;
        }
        say(format!("  1 分钟里检查 {all} 次，{good} 次是直连"));
    }
    if caller {
        put(&mut s, b'B', &[]).await?;
        let _ = expect(&mut r, b'B').await;
    } else {
        expect(&mut r, b'B').await?;
        put(&mut s, b'B', &[]).await?;
        let _ = timeout(Duration::from_secs(5), conn.closed()).await;
    }
    say(match (ok && other, home) {
        (true, true) => "【这次不算】两台电脑在同一个网络里，当然连得上。请让其中一台改连手机热点再测。",
        (true, false) => "【成功】两台电脑在不同的网络里，不开端口也直接连上了。",
        (false, true) => "【没有直连】两台电脑在同一个网络里却没直连，请看防火墙有没有拦住这个程序。",
        (false, false) => "【没打通】能找到对方，但不能直接连。这种网络要靠中转，或者有一家开端口。",
    });
    Ok((ok && other, v6))
}

fn code_of(a: &Endpoint, b: &Endpoint) -> String {
    let t = |e: &Endpoint| EndpointTicket::new(e.addr()).to_string();
    format!("{PREFIX}{}.{}", t(a), t(b))
}

fn read_code(text: &str) -> Option<(EndpointAddr, EndpointAddr)> {
    let clean: String = text.split_whitespace().collect();
    let body = &clean[clean.find(PREFIX)? + PREFIX.len()..];
    let (a, b) = body.split_once('.')?;
    let one = |t: &str| {
        let t: String = t.chars().take_while(|c| c.is_ascii_alphanumeric()).collect();
        Some(EndpointTicket::from_str(&t).ok()?.endpoint_addr().clone())
    };
    Some((one(a)?, one(b)?))
}

#[cfg(windows)]
fn clip_set(t: &str) -> bool {
    arboard::Clipboard::new().and_then(|mut c| c.set_text(t.to_owned())).is_ok()
}
#[cfg(windows)]
fn clip_get() -> Option<String> {
    arboard::Clipboard::new().and_then(|mut c| c.get_text()).ok()
}
#[cfg(not(windows))]
fn clip_set(_: &str) -> bool {
    false
}
#[cfg(not(windows))]
fn clip_get() -> Option<String> {
    None
}

async fn call(ep: &Endpoint, to: EndpointAddr, mine: &str) -> Result<(bool, bool)> {
    let conn = timeout(Duration::from_secs(45), ep.connect(to, ALPN))
        .await
        .context("45 秒没有找到对方：对方的程序还开着吗？")?
        .map_err(|e| anyhow!("找不到对方：{e:#}"))?;
    let r = run(&conn, true, mine).await;
    conn.close(0u32.into(), b"done");
    r
}

fn done(path: &Option<PathBuf>) {
    say("");
    say("测完了。");
    if let Some(p) = path {
        println!("结果存在：{}", p.display());
    }
}

async fn work(path: &Option<PathBuf>) -> Result<()> {
    say(format!("Keepnear 打洞测试 {}（{}）", env!("CARGO_PKG_VERSION"), std::env::consts::OS));
    say("看两台在不同网络里的电脑，不在路由器上开端口，能不能直接连上。");
    say("会连 Iroh 的公共服务器（iroh.network），只用来让两台电脑找到对方。");
    say("测试数据只在直连时才发，每次最多约 80 MB；不会读取电脑上的任何文件。");
    say("");
    say("正在看这台电脑的网络…");
    let any = endpoint(false).await?;
    let v4 = endpoint(true).await?;
    for ep in [&any, &v4] {
        if timeout(Duration::from_secs(25), ep.online()).await.is_err() {
            say("连不上公共服务器：请检查网络，或者看防火墙有没有拦住这个程序。");
            bail!("没有连上公共服务器");
        }
    }
    let p = public_of(&any).await;
    let mine = hello_of(&p);
    let show = |a: &Option<IpAddr>| a.map(|a| a.to_string()).unwrap_or("没有".into());
    say(format!("  外网地址 IPv4：{}    IPv6：{}", show(&p.0), show(&p.1)));
    say(format!("  这个网络：{}", hard_text(mine.split('|').nth(2).unwrap_or(""))));
    let code = code_of(&any, &v4);
    println!("\n这台电脑的编号（里面有它的网络地址，只发给自己的另一台电脑）：\n\n{code}\n");
    if clip_set(&code) {
        println!("编号已经复制好了。");
    }
    println!("两台电脑都打开这个程序，然后只在其中一台上做：");
    println!("  1. 复制另一台电脑的编号");
    println!("  2. 回到这个窗口，按一下回车");
    println!("另一台开着就行，不用动。\n");

    let (tx, mut lines) = mpsc::channel::<String>(8);
    std::thread::spawn(move || {
        for l in std::io::stdin().lock().lines().map_while(Result::ok) {
            if tx.blocking_send(l).is_err() {
                return;
            }
        }
    });
    let mut open = true;
    loop {
        tokio::select! {
            l = lines.recv(), if open => {
                let Some(line) = l else { open = false; continue };
                let text = if line.trim().is_empty() { clip_get().unwrap_or_default() } else { line };
                let Some((a, b)) = read_code(&text) else {
                    println!("剪贴板里没有对方的编号。请先复制另一台电脑上那一长串 {PREFIX}… ，再按回车。");
                    continue;
                };
                if a.id == any.id() {
                    println!("这是本机自己的编号。请复制另一台电脑的编号，再按回车。");
                    continue;
                }
                say("");
                say("== 开始测试（这台去连对方）==");
                match call(&any, a, &mine).await {
                    Ok((true, true)) => {
                        // Not every home has IPv6: IPv4 alone too.
                        say("");
                        say("== 再测一次，只用 IPv4（有些家里没有 IPv6）==");
                        if let Err(e) = call(&v4, b, &mine).await {
                            say(format!("【没有测完】{e:#}"));
                        }
                    }
                    Ok(_) => {}
                    Err(e) => say(format!("【没有测完】{e:#}")),
                }
                say("");
                done(path);
                println!("想再测一次，直接按回车（剪贴板里还是对方的编号时）。");
            }
            Some(i) = any.accept() => { answer(i, &mine, "").await; done(path); }
            Some(i) = v4.accept() => { answer(i, &mine, "，只用 IPv4").await; done(path); }
        }
    }
}

async fn answer(i: iroh::endpoint::Incoming, mine: &str, what: &str) {
    say("");
    say(format!("== 对方连过来了，开始测试{what} =="));
    let r = async {
        let conn = timeout(Duration::from_secs(30), async { i.await.map_err(|e| anyhow!("{e:#}")) }).await.context("超时")??;
        run(&conn, false, mine).await
    }
    .await;
    if let Err(e) = r {
        say(format!("【没有测完】{e:#}"));
    }
}

#[tokio::main]
async fn main() {
    let path = open_report();
    let r = tokio::select! {
        r = work(&path) => r,
        r = tokio::signal::ctrl_c() => r.map_err(Into::into),
    };
    if let Err(e) = r {
        say(format!("出错了：{e:#}"));
        if let Some(p) = path {
            println!("结果存在：{}", p.display());
        }
        println!("按回车关闭。");
        let _ = std::io::stdin().read_line(&mut String::new());
    }
}
