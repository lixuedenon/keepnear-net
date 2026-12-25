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
        atomic::{AtomicU16, Ordering},
    },
    time::{Duration, Instant},
};

use anyhow::{Context, Result, anyhow, bail};
use iroh::{
    Endpoint, EndpointAddr, EndpointId, RelayUrl, SecretKey, TransportAddr,
    endpoint::{Connection, Incoming, IncomingAddr, PortmapperConfig, RecvStream, SendStream, presets},
};
use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt, copy},
    net::{TcpListener, TcpStream},
    sync::{Mutex as AsyncMutex, Semaphore},
    time::{sleep, timeout},
};

pub mod ffi;

const ALPN: &[u8] = b"keepnear-p2p/1";
/// How long punching may take before giving up.
const PUNCH: Duration = Duration::from_secs(12);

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

pub struct App {
    ep: AsyncMutex<Option<Endpoint>>,
    /// Keepnear's entry on 127.0.0.1 (0: nobody may come in).
    to: AtomicU16,
    /// The door for Keepnear's own connections out, and its key.
    port: AtomicU16,
    key: String,
    peers: Mutex<HashMap<EndpointId, Arc<AsyncMutex<Option<Connection>>>>>,
    banned: Mutex<HashMap<IpAddr, Instant>>,
    said: Mutex<HashMap<String, Instant>>,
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
            net_log("p2p", "iroh.network", "ready");
            *now = Some(ep.clone());
            Ok(ep)
        })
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
            tokio::spawn(async move {
                let _place = place;
                let from = match i.remote_addr() {
                    IncomingAddr::Ip(a) => plain(a.ip()).to_string(),
                    IncomingAddr::Relay { url, .. } => format!("{url}"),
                    _ => "?".into(),
                };
                if let Err(e) = me.guest(i).await {
                    if me.first(&format!("in {from}")) {
                        note(format!("nothing came of a connection from {from}: {e:#}"));
                    }
                }
            });
        }
    }

    async fn guest(self: &Arc<Self>, i: Incoming) -> Result<()> {
        let c = timeout(Duration::from_secs(15), async { i.await.map_err(|e| anyhow!("{e:#}")) })
            .await
            .context("timed out")??;
        let Some((ip, rtt)) = direct(&c, PUNCH + Duration::from_secs(3)).await else {
            c.close(1u32.into(), b"not direct");
            bail!("no direct way");
        };
        if self.is_banned(ip) {
            c.close(3u32.into(), b"");
            bail!("stopped for a while");
        }
        if self.first(&format!("ok {ip}")) {
            net_log("in", &ip.to_string(), "connected (p2p)");
        }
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
            c.close(1u32.into(), b"not direct");
            bail!("no direct way");
        };
        if self.first(&format!("out {ip}")) {
            net_log("out", &ip.to_string(), "connected (p2p)");
        }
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
            said: Mutex::default(),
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
