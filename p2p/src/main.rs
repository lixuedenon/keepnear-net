// p2p/src/main.rs
//! keepnear-p2p.exe: started by keepnear-net, one JSON object per line on
//! stdin / stdout; ends with stdin.
use std::path::PathBuf;

use keepnear_p2p::{App, Out, init};
use tokio::io::{AsyncBufReadExt, BufReader};

/// Kept beside the program.
fn identity() -> [u8; 32] {
    let file: Option<PathBuf> = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.join("p2p.key")))
        .filter(|_| cfg!(not(feature = "sim")));
    if let Some(k) = file.as_ref().and_then(|f| std::fs::read(f).ok()).and_then(|b| <[u8; 32]>::try_from(b).ok()) {
        return k;
    }
    let mut b = [0u8; 32];
    getrandom::fill(&mut b).expect("random");
    if let Some(f) = file {
        if let Err(e) = std::fs::write(&f, b) {
            eprintln!("p2p: identity not kept: {e}");
        }
    }
    b
}

#[tokio::main]
async fn main() {
    if std::env::args().any(|a| a == "--version") {
        println!("{}", env!("CARGO_PKG_VERSION"));
        return;
    }
    let out = Out { line: Box::new(|l| println!("{l}")), note: Box::new(|t| eprintln!("{t}")) };
    init(out, identity());
    let app = App::new();
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    while let Ok(Some(l)) = lines.next_line().await {
        tokio::spawn(app.clone().take(l));
    }
    app.end().await;
    std::process::exit(0);
}
