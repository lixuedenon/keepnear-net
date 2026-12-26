<!-- README.md -->
# Keepnear 联网助手 / Keepnear network helper

Keepnear itself never goes on the internet. Everything that needs the
internet is done by this small, separate, open-source program — and only
when the user has installed it and asks for it.

What it does (1.0):

- reads a web address (YouTube and the other sites yt-dlp knows) — title,
  length, picture;
- downloads its video (MP4) or only its sound (as it is, MP3 or M4A), with
  Keepnear's own ffmpeg;
- gets [yt-dlp](https://github.com/yt-dlp/yt-dlp) the first time it is
  needed (checked against yt-dlp's published SHA-256) and keeps it up to
  date (at most once a day, and at once when a download fails);
- gets [Deno](https://github.com/denoland/deno) (MIT) the same way, only
  when a YouTube address is used: yt-dlp needs a JavaScript runtime for
  YouTube since 2025.11.12;
- keeps itself up to date: looks for its own new versions here, fetches
  the ZIP and checks it against the published SHA-256; Keepnear installs it
  when nothing is running and goes back to the old one if the new one does
  not start;
- lets paired phones reach Keepnear from away from home (Keepnear 1.1+,
  off unless turned on in Keepnear): listens on the router's port, asks the
  router for it (UPnP, where allowed), finds the home's public address
  (STUN), and hands each connection to Keepnear on this PC only — it is
  Keepnear's own encryption end to end, this cannot read it; addresses that
  knock too often or try wrongly are stopped for a while;
- connects two PCs in different homes directly (1.5+, Keepnear 1.1+, only
  PCs paired in Keepnear): `keepnear-p2p.exe` (source in `p2p/`, built on
  [Iroh](https://github.com/n0-computer/iroh), MIT / Apache-2.0). Iroh's
  public servers introduce the two PCs (they learn each PC's address and a
  random id); what Keepnear sends goes only over the direct connection,
  never through them — when no direct one is possible, it says so;
- keeps a list of every time it went online (`net-log.jsonl`), shown in
  Keepnear's settings.

It never uploads anything from your computer.

## Talking to it

Keepnear starts `keepnear-net.exe` and writes one JSON object per line to it;
it answers one JSON object per line: `{"id":1,"op":"hello"}` →
`{"id":1,"ok":true,"version":"1.0.0","ytdlp":"2026.12.10"}`. Operations:
`hello`, `ensure`, `update`, `probe`, `fetch`, `cancel`, `log`, `outside_start`, `outside_status`, `outside_stop`, `ban`. While a
`fetch` runs it sends `{"id":…,"ev":"progress","pct":42.5,"bytes":…}`.

From outside (`outside_start`): connections on the router's port are handed to
Keepnear on 127.0.0.1, after one line `KN <address>`. Since 1.3.0 one opened
port serves every PC of the home: a phone that writes `KNTO <lan-ip>:<port>`
first is passed on to that PC (private addresses of this PC's own home network
only), whose helper is told `KNVIA <address>`. The connection stays Keepnear's
own end-to-end TLS; this program never reads it.

Out to another home (`dial_start`, 1.4.0): Keepnear never goes online itself,
so to reach a PC paired from afar it connects to this program on 127.0.0.1
and writes `KNOUT <key> <host>:<port>` (the key is given to Keepnear only);
this program dials there and passes the bytes both ways — again Keepnear's own
TLS, end to end. Each place dialled is written to the network log.

Directly to another home (`p2p_start`, `p2p_connect`, `p2p_stop`, 1.5.0; `p2p_network`,
1.5.2: this PC's network changed, looked at anew):
`p2p_start` gives this PC's lasting address (its key is in `p2p.key`) and, with
`to`, lets others in: each connection is handed to Keepnear there after one line
`KN p2p:<address>`. After `p2p_connect` with another PC's address,
`KNOUT <key> p2p:<address>` opens a connection to it.

## Disclaimer / 免责声明

This software is provided "as is", without warranty of any kind. You are
responsible for how you use it: only download content you have the right to
download, and follow the laws of your country and the terms of the sites you
use. The authors are not responsible for any misuse.

本软件按「原样」提供，不提供任何保证。使用者自行负责：只下载你有权下载的内容，
遵守你所在地的法律和所用网站的条款。作者不对任何不当使用负责。

## Licence

The Unlicense / public domain, like yt-dlp. (Keepnear itself is separate.)
