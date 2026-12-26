// p2p/src/lib.rs
//! keepnear-p2p: two devices in different homes reaching each other directly,
//! with no port open in either router ("hole punching", by Iroh). On a PC
//! its own program (main.rs), started by keepnear-net; on a phone, where an
//! app cannot start programs, a library inside Keepnear (ffi.rs), used only
//! when its owner has switched it on. Either way: one JSON object per line.
//!
//! Iroh's servers only introduce the two PCs. What Keepnear sends (its own
//! end-to-end TLS, never read here) goes only over a direct connection: none
//! within the wait, or no longer direct: closed.
use std::{
    collections::HashMap,
    net::IpAddr,
    pin::Pin,
    str::FromStr,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU16, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayUrl, SecretKey, TransportAddr, Watcher,
    endpoint::{Connection, Incoming, IncomingAddr, PortmapperConfig, RecvStream, SendStream, presets},
};
use serde_json::{Value, json};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{Mutex as AsyncMutex, Semaphore},
    time::{sleep, timeout},
};

pub mod ffi;

const ALPN: &[u8] = b"keepnear-p2p/1";
/// How long punching may take before giving up.
const PUNCH: Duration = Duration::from_secs(12);
/// Begun anew by itself (1.7.0): at most this often, and ever less often
/// while that does not help (a network that lets nothing through).
const ANEW: Duration = Duration::from_secs(60);
const ANEW_MOST: Duration = Duration::from_secs(30 * 60);

/// Where answers and notes go.
pub struct Out {
    pub line: Box<dyn Fn(String) + Send + Sync>,
    pub note: Box<dyn Fn(String) + Send + Sync>,
}

static OUT: OnceLock<Out> = OnceLock::new();
/// This device's lasting identity (its public half is the address others use).
static SECRET: OnceLock<[u8; 32]> = OnceLock::new();

/// Once, before anything else.
pub fn init(out: Out, secret: [u8; 32]) {
    let _ = OUT.set(out);
    let _ = SECRET.set(secret);
}

fn send(v: Value) {
    if let Some(o) = OUT.get() {
        (o.line)(v.to_string());
    }
}

/// A line for Keepnear's log.
pub fn note(t: impl AsRef<str>) {
    if let Some(o) = OUT.get() {
        (o.note)(format!("p2p: {}", t.as_ref()));
    }
}

/// "Went online", for the list in Keepnear's settings.
fn net_log(kind: &str, site: &str, what: &str) {
    send(json!({"ev": "net", "k": kind, "s": site, "w": what}));
}

fn random_text() -> String {
    let mut b = [0u8; 24];
    getrandom::fill(&mut b).expect("random");
    b.iter().map(|x| format!("{x:02x}")).collect()
}

async fn endpoint() -> Result<Endpoint> {
    // Only the server this PC is met at is published, never its addresses
    // (Iroh's default). No UPnP: Keepnear's other way does that.
    #[allow(unused_mut)]
    let mut b = Endpoint::builder(presets::N0)
        .secret_key(SecretKey::from_bytes(SECRET.get().context("no identity")?))
        .portmapper_config(PortmapperConfig::Disabled)
        .alpns(vec![ALPN.to_vec()]);
    #[cfg(feature = "sim")]
    if let Ok(url) = std::env::var("P2P_RELAY") {
        let quic = iroh_relay::RelayQuicConfig::new(7842);
        let map = iroh_relay::RelayMap::from(iroh_relay::RelayConfig::new(RelayUrl::from_str(&url)?, Some(quic)));
        b = b
            .clear_address_lookup()
            .relay_mode(iroh::RelayMode::Custom(map))
            .ca_tls_config(iroh_relay::tls::CaTlsConfig::insecure_skip_verify());
    }
    b.bind().await.map_err(|e| anyhow!("{e:#}"))
}

enum Way {
    Direct(IpAddr, Duration),
    Relay,
    None,
}

fn plain(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v) => v.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(ip),
        _ => ip,
    }
}

fn way(c: &Connection) -> Way {
    for p in c.paths().iter() {
        if p.is_selected() {
            return match p.remote_addr() {
                TransportAddr::Ip(a) => Way::Direct(plain(a.ip()), p.rtt()),
                _ => Way::Relay,
            };
        }
    }
    Way::None
}

/// Waits for the direct way; then the peer's address and the round trip.
async fn direct(c: &Connection, wait: Duration) -> Option<(IpAddr, Duration)> {
    let t = Instant::now();
    loop {
        if let Way::Direct(a, rtt) = way(c) {
            return Some((a, rtt));
        }
        if t.elapsed() > wait || c.close_reason().is_some() {
            return None;
        }
        sleep(Duration::from_millis(30)).await;
    }
}

/// No longer direct: closed at once (Keepnear connects again and goes on
/// where it was).
fn guard(c: Connection, who: String) {
    tokio::spawn(async move {
        let mut lost: Option<Instant> = None;
        while c.close_reason().is_none() {
            match way(&c) {
                Way::Direct(..) => lost = None,
                Way::Relay => {
                    note(format!("{who}: no longer direct, closed"));
                    c.close(2u32.into(), b"not direct");
                    return;
                }
                Way::None => {
                    if lost.get_or_insert_with(Instant::now).elapsed() > Duration::from_secs(5) {
                        c.close(2u32.into(), b"no way");
                        return;
                    }
                }
            }
            sleep(Duration::from_millis(100)).await;
        }
    });
}

/// What the servers see of this device: the public address a direct
/// connection needs. None: no answer over UDP (then nothing can be punched).
async fn seen(ep: &Endpoint) -> (Option<String>, String) {
    let mut w = ep.net_report();
    let Ok(r) = timeout(Duration::from_secs(6), w.initialized()).await else {
        return (None, "no look at the network yet".into());
    };
    let at = r.global_v4.map(|a| a.to_string()).or(r.global_v6.map(|a| a.to_string()));
    let say = match &at {
        Some(a) => format!(
            "seen from outside at {a}{}",
            if r.mapping_varies_by_dest() == Some(true) { ", another port for everyone (hard to punch)" } else { "" }
        ),
        None => format!("not seen from outside (UDP answers: IPv4 {}, IPv6 {})", r.udp_v4, r.udp_v6),
    };
    (at, say)
}

/// Where the other side was tried, for the log.
fn tried(c: &Connection) -> String {
    let all: Vec<String> = c
        .paths()
        .iter()
        .map(|p| match p.remote_addr() {
            TransportAddr::Ip(a) => a.to_string(),
            _ => "server".into(),
        })
        .collect();
    if all.is_empty() { "nowhere".into() } else { all.join(", ") }
}

/// What has passed through, both ways: is something being sent now?
static PASSED: AtomicU64 = AtomicU64::new(0);

async fn copy(from: &mut (impl AsyncRead + Unpin), to: &mut (impl AsyncWrite + Unpin)) -> std::io::Result<()> {
    let mut b = vec![0u8; 64 * 1024];
    loop {
        let n = AsyncReadExt::read(from, &mut b).await?;
        if n == 0 {
            return Ok(());
        }
        AsyncWriteExt::write_all(to, &b[..n]).await?;
        PASSED.fetch_add(n as u64, Ordering::Relaxed);
    }
}

/// More than the small talk of a live link passes now.
async fn busy() -> bool {
    let was = PASSED.load(Ordering::Relaxed);
    sleep(Duration::from_secs(3)).await;
    PASSED.load(Ordering::Relaxed) - was > 24 * 1024
}

/// Both ways until both ends are done; an error on one side ends both.
async fn bridge(tcp: TcpStream, mut tx: SendStream, mut rx: RecvStream) {
    let _ = tcp.set_nodelay(true);
    let (mut r, mut w) = tcp.into_split();
    let up = async {
        let done = copy(&mut r, &mut tx).await;
        match done {
            Ok(_) => tx.finish().map_err(std::io::Error::other),
            Err(e) => {
                let _ = tx.reset(1u32.into());
                Err(e)
            }
        }
    };
    let down = async {
        copy(&mut rx, &mut w).await?;
        w.shutdown().await
    };
    let _ = tokio::try_join!(up, down);
}

/// Too many tries (1.8.0; the open port had the same): an address that
/// knocks dozens of times a minute is stopped; while the brake is on
/// (Keepnear saw many wrong tries from many addresses), known addresses
/// pass and new ones only a few a minute.
#[derive(Default)]
struct Knocks {
    recent: HashMap<IpAddr, Vec<Instant>>,
    good: HashMap<IpAddr, Instant>,
    brake: Option<Instant>,
    new: Vec<Instant>,
}

impl Knocks {
    /// None: may come in. Some(true): knocks too often; Some(false): not now.
    fn no(&mut self, ip: IpAddr, now: Instant) -> Option<bool> {
        let minute = Duration::from_secs(60);
        let fresh = |t: &Instant| now.duration_since(*t) < minute;
        if self.recent.len() > 2000 {
            self.recent.retain(|_, l| l.iter().any(fresh));
        }
        let l = self.recent.entry(ip).or_default();
        l.retain(fresh);
        l.push(now);
        if l.len() > 40 {
            return Some(true);
        }
        if self.brake.is_some_and(|until| now < until) && !self.good.contains_key(&ip) {
            self.new.retain(fresh);
            if self.new.len() >= 3 {
                return Some(false);
            }
            self.new.push(now);
        }
        None
    }

    fn known(&mut self, ip: IpAddr, now: Instant) {
        if self.good.len() > 500 {
            self.good.clear();
        }
        self.good.insert(ip, now);
    }
}

pub struct App {
    ep: AsyncMutex<Option<Endpoint>>,
    /// Keepnear's entry on 127.0.0.1 (0: nobody may come in).
    to: AtomicU16,
    /// The door for Keepnear's own connections out, and its key.
    port: AtomicU16,
    key: String,
    peers: Mutex<HashMap<EndpointId, Arc<AsyncMutex<Option<Connection>>>>>,
    banned: Mutex<HashMap<IpAddr, Instant>>,
    /// Who knocks how often, and the brake.
    knocks: Mutex<Knocks>,
    said: Mutex<HashMap<String, Instant>>,
    /// Begun anew: when last, and how often in a row without help.
    anew: AsyncMutex<(Option<Instant>, u32)>,
    /// The network changed while something was being sent: anew later.
    later: AtomicBool,
}

impl App {
    /// True once per 10 minutes for [what].
    fn first(&self, what: &str) -> bool {
        let mut s = self.said.lock().unwrap();
        if s.len() > 500 {
            s.clear();
        }
        match s.get(what) {
            Some(t) if t.elapsed() < Duration::from_secs(600) => false,
            _ => {
                s.insert(what.to_string(), Instant::now());
                true
            }
        }
    }

    fn is_banned(&self, ip: IpAddr) -> bool {
        let mut b = self.banned.lock().unwrap();
        b.retain(|_, until| *until > Instant::now());
        b.contains_key(&ip)
    }

    /// Ready to be reached and to reach others.
    fn up(self: &Arc<Self>) -> Pin<Box<dyn Future<Output = Result<Endpoint>> + Send + '_>> {
        Box::pin(async move {
            let mut now = self.ep.lock().await;
            if let Some(ep) = now.as_ref() {
                return Ok(ep.clone());
            }
            let ep = endpoint().await?;
            tokio::spawn(self.clone().come_in(ep.clone()));
            tokio::spawn(self.clone().watch(ep.clone()));
            net_log("p2p", "iroh.network", "ready");
            *now = Some(ep.clone());
            Ok(ep)
        })
    }

    /// While [ep] is in use: has it lost sight of the network? (Seen on a PC
    /// whose hotspot came on just after the start: met by others, but no
    /// direct way for hours, until this program was ended — 1.7.0.)
    async fn watch(self: Arc<Self>, ep: Endpoint) {
        let _ = timeout(Duration::from_secs(20), ep.online()).await;
        note(seen(&ep).await.1);
        let mut blind = 0;
        loop {
            sleep(Duration::from_secs(60)).await;
            if ep.is_closed() {
                return;
            }
            if self.later.load(Ordering::SeqCst) {
                self.clone().begin_anew("the network changed").await;
                continue;
            }
            blind = if seen(&ep).await.0.is_some() { 0 } else { blind + 1 };
            if blind >= 3 {
                blind = 0;
                self.clone().begin_anew("no longer seen from outside").await;
            }
        }
    }

    /// Closes the endpoint and opens a new one (same identity): what ending
    /// this program and starting it again does. Never while something is
    /// being sent; links that only wait come back by themselves.
    fn begin_anew(self: Arc<Self>, why: &'static str) -> Pin<Box<dyn Future<Output = ()> + Send>> {
        Box::pin(async move {
            // One at a time.
            let Ok(mut a) = self.anew.try_lock() else { return };
            let wait = ANEW.saturating_mul(1 << a.1.min(5)).min(ANEW_MOST);
            if a.0.is_some_and(|t| t.elapsed() < wait) {
                return;
            }
            if self.ep.lock().await.is_none() {
                return;
            }
            if busy().await {
                self.later.store(true, Ordering::SeqCst);
                return;
            }
            self.later.store(false, Ordering::SeqCst);
            *a = (Some(Instant::now()), a.1 + 1);
            note(format!("{why}: begun anew"));
            let old = self.ep.lock().await.take();
            if let Some(ep) = old {
                let _ = timeout(Duration::from_secs(2), ep.close()).await;
            }
            match self.up().await {
                Ok(ep) => {
                    let _ = timeout(Duration::from_secs(10), ep.online()).await;
                }
                Err(e) => note(format!("not begun anew: {e:#}")),
            }
        })
    }

    /// Met at the server, but no direct way: said with what is known, and
    /// begun anew (the next try may work).
    async fn not_direct(self: &Arc<Self>, ep: &Endpoint, c: &Connection) {
        if self.first(&format!("nd {}", c.remote_id())) {
            note(format!("met, but no direct way: tried {}; this device {}", tried(c), seen(ep).await.1));
        }
        tokio::spawn(self.clone().begin_anew("no direct way"));
    }

    /// It works (or all is different now): begun anew without a longer
    /// delay the next time it is needed.
    async fn works(&self) {
        if let Ok(mut a) = self.anew.try_lock() {
            a.1 = 0;
        }
    }

    /// The door for Keepnear's own connections out. A phone closes it while
    /// the app is in the background: opened anew when it does not answer.
    async fn door(self: &Arc<Self>) -> Result<()> {
        let p = self.port.load(Ordering::SeqCst);
        if p != 0 && matches!(timeout(Duration::from_millis(500), TcpStream::connect(("127.0.0.1", p))).await, Ok(Ok(_))) {
            return Ok(());
        }
        let door = TcpListener::bind(("127.0.0.1", 0)).await?;
        self.port.store(door.local_addr()?.port(), Ordering::SeqCst);
        tokio::spawn(self.clone().out_door(door));
        Ok(())
    }

    // ------------------------------------------------------------ coming in

    async fn come_in(self: Arc<Self>, ep: Endpoint) {
        let room = Arc::new(Semaphore::new(64));
        while let Some(i) = ep.accept().await {
            // Never one after the other: stray packets (seen in tests) look
            // like a connection and only fail after a while.
            let Ok(place) = room.clone().try_acquire_owned() else {
                i.refuse();
                continue;
            };
            if self.to.load(Ordering::SeqCst) == 0 {
                i.refuse();
                continue;
            }
            let me = self.clone();
            let ep = ep.clone();
            tokio::spawn(async move {
                let _place = place;
                let from = match i.remote_addr() {
                    IncomingAddr::Ip(a) => plain(a.ip()).to_string(),
                    IncomingAddr::Relay { url, .. } => format!("{url}"),
                    _ => "?".into(),
                };
                if let Err(e) = me.guest(&ep, i).await {
                    if me.first(&format!("in {from}")) {
                        note(format!("nothing came of a connection from {from}: {e:#}"));
                    }
                }
            });
        }
    }

    async fn guest(self: &Arc<Self>, ep: &Endpoint, i: Incoming) -> Result<()> {
        let c = timeout(Duration::from_secs(15), async { i.await.map_err(|e| anyhow!("{e:#}")) })
            .await
            .context("timed out")??;
        let Some((ip, rtt)) = direct(&c, PUNCH + Duration::from_secs(3)).await else {
            self.not_direct(ep, &c).await;
            c.close(1u32.into(), b"not direct");
            bail!("no direct way");
        };
        if self.is_banned(ip) {
            c.close(3u32.into(), b"");
            bail!("stopped for a while");
        }
        let no = self.knocks.lock().unwrap().no(ip, Instant::now());
        if let Some(often) = no {
            if often {
                self.banned.lock().unwrap().insert(ip, Instant::now() + Duration::from_secs(600));
                net_log("ban", &ip.to_string(), "10 min");
            }
            c.close(3u32.into(), b"");
            bail!("{}", if often { "knocks too often" } else { "not now (many wrong tries)" });
        }
        if self.first(&format!("ok {ip}")) {
            net_log("in", &ip.to_string(), "connected (p2p)");
        }
        self.works().await;
        note(format!("in: direct from {ip}, {} ms", rtt.as_millis()));
        guard(c.clone(), ip.to_string());
        while let Ok((tx, rx)) = c.accept_bi().await {
            let to = self.to.load(Ordering::SeqCst);
            // Its address now (it may have moved to another way).
            let ip = match way(&c) {
                Way::Direct(a, _) => a,
                _ => ip,
            };
            if to == 0 || self.is_banned(ip) {
                c.close(3u32.into(), b"");
                break;
            }
            tokio::spawn(async move {
                let Ok(Ok(mut tcp)) = timeout(Duration::from_secs(5), TcpStream::connect(("127.0.0.1", to))).await else {
                    return;
                };
                if tcp.write_all(format!("KN p2p:{ip}\n").as_bytes()).await.is_ok() {
                    bridge(tcp, tx, rx).await;
                }
            });
        }
        Ok(())
    }

    // ----------------------------------------------------------- going out

    /// A direct connection to [peer], the present one if there is.
    async fn reach(self: &Arc<Self>, id: EndpointId, relay: Option<RelayUrl>) -> Result<(Connection, IpAddr, Duration)> {
        let ep = self.up().await?;
        let slot = self.peers.lock().unwrap().entry(id).or_default().clone();
        let mut now = slot.lock().await;
        if let Some(c) = now.as_ref() {
            if let Way::Direct(ip, rtt) = way(c) {
                if c.close_reason().is_none() {
                    return Ok((c.clone(), ip, rtt));
                }
            }
            c.close(0u32.into(), b"again");
            *now = None;
        }
        let mut to = EndpointAddr::new(id);
        if let Some(r) = relay {
            to = to.with_relay_url(r);
        }
        let c = timeout(Duration::from_secs(12), ep.connect(to, ALPN))
            .await
            .context("not found")?
            .map_err(|e| anyhow!("not found: {e:#}"))?;
        let Some((ip, rtt)) = direct(&c, PUNCH).await else {
            self.not_direct(&ep, &c).await;
            c.close(1u32.into(), b"not direct");
            bail!("no direct way");
        };
        if self.first(&format!("out {ip}")) {
            net_log("out", &ip.to_string(), "connected (p2p)");
        }
        self.works().await;
        note(format!("out: direct to {ip}, {} ms", rtt.as_millis()));
        guard(c.clone(), ip.to_string());
        *now = Some(c.clone());
        Ok((c, ip, rtt))
    }

    /// keepnear-net's side: "KNP2P <key> <id>\n", then the bytes.
    async fn out_door(self: Arc<Self>, door: TcpListener) {
        let mine = door.local_addr().map(|a| a.port()).unwrap_or(0);
        let mut failed = 0;
        loop {
            let Ok((tcp, _)) = door.accept().await else {
                failed += 1;
                // Closed for good (see [door]), and another one is open.
                if failed > 20 && self.port.load(Ordering::SeqCst) != mine {
                    return;
                }
                sleep(Duration::from_millis(200)).await;
                continue;
            };
            failed = 0;
            let me = self.clone();
            tokio::spawn(async move {
                let _ = me.out_one(tcp).await;
            });
        }
    }

    async fn out_one(self: &Arc<Self>, mut tcp: TcpStream) -> Result<()> {
        let line = timeout(Duration::from_secs(10), async {
            let mut l = Vec::new();
            loop {
                let b = tcp.read_u8().await?;
                if b == b'\n' {
                    return Ok(l);
                }
                l.push(b);
                if l.len() > 400 {
                    bail!("too long");
                }
            }
        })
        .await??;
        let line = String::from_utf8(line)?;
        let p: Vec<&str> = line.trim().split(' ').collect();
        if p.len() != 3 || p[0] != "KNP2P" || p[1] != self.key {
            bail!("no");
        }
        let (id, relay) = parse_peer(p[2])?;
        let (c, _, _) = self.reach(id, relay).await?;
        let (tx, rx) = c.open_bi().await?;
        bridge(tcp, tx, rx).await;
        Ok(())
    }

    // -------------------------------------------------------------- orders

    async fn order(self: &Arc<Self>, rq: &Value) -> Result<Value> {
        match rq["op"].as_str().unwrap_or("") {
            // [to]: Keepnear's entry; without: only going out.
            "start" => {
                if let Some(t) = rq["to"].as_u64() {
                    self.to.store(t as u16, Ordering::SeqCst);
                }
                self.door().await?;
                let ep = self.up().await?;
                let online = timeout(Duration::from_secs(10), ep.online()).await.is_ok();
                let me = match ep.addr().relay_urls().next() {
                    Some(r) => format!("{}@{r}", ep.id()),
                    None => ep.id().to_string(),
                };
                Ok(json!({"me": me, "online": online, "port": self.port.load(Ordering::SeqCst), "key": self.key}))
            }
            "stop" => {
                self.to.store(0, Ordering::SeqCst);
                Ok(json!({}))
            }
            "connect" => {
                let (id, relay) = parse_peer(rq["peer"].as_str().unwrap_or(""))?;
                let (_, ip, rtt) = self.reach(id, relay).await?;
                Ok(json!({"address": ip.to_string(), "ms": rtt.as_millis() as u64}))
            }
            // The phone woke up or changed networks: looked at anew at once.
            "network" => {
                let ep = self.ep.lock().await.clone();
                if let Some(ep) = ep {
                    ep.network_change().await;
                    // A PC (1.7.0): anew altogether once it has settled.
                    if rq["anew"] == true {
                        sleep(Duration::from_secs(2)).await;
                        self.works().await;
                        self.later.store(true, Ordering::SeqCst);
                        self.clone().begin_anew("the network changed").await;
                    }
                }
                Ok(json!({}))
            }
            // Switched off: nothing stays connected to any server.
            "off" => {
                self.end().await;
                Ok(json!({}))
            }
            "ban" => {
                let ip = IpAddr::from_str(rq["address"].as_str().unwrap_or(""))?;
                let until = Instant::now() + Duration::from_secs(60 * rq["minutes"].as_u64().unwrap_or(60));
                self.banned.lock().unwrap().insert(ip, until);
                Ok(json!({}))
            }
            "good" => {
                let ip = IpAddr::from_str(rq["address"].as_str().unwrap_or(""))?;
                self.knocks.lock().unwrap().known(ip, Instant::now());
                Ok(json!({}))
            }
            "brake" => {
                let until = Instant::now() + Duration::from_secs(60 * rq["minutes"].as_u64().unwrap_or(30));
                self.knocks.lock().unwrap().brake = Some(until);
                Ok(json!({}))
            }
            o => bail!("unknown op {o}"),
        }
    }
}

/// "id" or "id@https://server" (where it was last met).
fn parse_peer(t: &str) -> Result<(EndpointId, Option<RelayUrl>)> {
    let (id, relay) = match t.split_once('@') {
        Some((i, r)) => (i, RelayUrl::from_str(r).ok()),
        None => (t, None),
    };
    Ok((EndpointId::from_str(id).map_err(|_| anyhow!("not an address"))?, relay))
}

impl App {
    pub fn new() -> Arc<Self> {
        Arc::new(App {
            ep: AsyncMutex::new(None),
            to: AtomicU16::new(0),
            port: AtomicU16::new(0),
            key: random_text(),
            peers: Mutex::default(),
            banned: Mutex::default(),
            knocks: Mutex::default(),
            said: Mutex::default(),
            anew: AsyncMutex::new((None, 0)),
            later: AtomicBool::new(false),
        })
    }

    /// One order (a line of JSON); its answer goes out as a line.
    pub async fn take(self: Arc<Self>, line: String) {
        let Ok(rq) = serde_json::from_str::<Value>(&line) else { return };
        let mut a = match self.order(&rq).await {
            Ok(mut v) => {
                v["ok"] = json!(true);
                v
            }
            Err(e) => json!({"ok": false, "error": format!("{e:#}")}),
        };
        a["id"] = rq["id"].clone();
        send(a);
    }

    pub async fn end(&self) {
        self.to.store(0, Ordering::SeqCst);
        self.peers.lock().unwrap().clear();
        let ep = self.ep.lock().await.take();
        if let Some(ep) = ep {
            let _ = timeout(Duration::from_secs(1), ep.close()).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn knocking() {
        let (mut k, now) = (Knocks::default(), Instant::now());
        let ip = |n: u8| IpAddr::from([203, 0, 113, n]);
        for _ in 0..40 {
            assert_eq!(k.no(ip(1), now), None);
        }
        assert_eq!(k.no(ip(1), now), Some(true));
        // The brake: three new ones a minute, known ones always.
        k.known(ip(9), now);
        k.brake = Some(now + Duration::from_secs(1800));
        for n in 2..5 {
            assert_eq!(k.no(ip(n), now), None);
        }
        assert_eq!(k.no(ip(5), now), Some(false));
        assert_eq!(k.no(ip(9), now), None);
        assert_eq!(k.no(ip(6), now + Duration::from_secs(61)), None);
    }
}
