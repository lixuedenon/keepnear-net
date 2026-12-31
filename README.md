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
- lets paired phones and PCs reach Keepnear from other places directly (off
  unless turned on in Keepnear; no port is opened, nothing is asked of the
  router since 1.6.0): `keepnear-p2p.exe` (source in `p2p/`, built on
  [Iroh](https://github.com/n0-computer/iroh), MIT / Apache-2.0). Iroh's
  public servers introduce the two devices (they learn each one's address and a
  random id); what Keepnear sends goes only over the direct connection,
  never through them — when no direct one is possible, it says so;
- opens a window for watching video sites with their ads left out (1.7.0):
  `keepnear-web.exe` (source in `web/`), only when you open it. It uses
  Microsoft's WebView2 that is part of Windows and
  [uBlock Origin Lite](https://github.com/uBlockOrigin/uBOL-home) (GPL-3.0,
  not part of this ZIP: fetched from its official release the first time and
  checked against its published SHA-256), plus a few fixed answers of our own
  (`web/rules.json`, data only, looked for once a day). It asks
  `example.com` for an empty page to check that blocking works. Which sites
  or videos you open is written down nowhere; the sites' own sign-ins (cookies)
  stay in its folder on your PC, passwords are never kept, and "⋯" signs you
  out of all sites; the button "ads again" makes a
  small text file on your PC with the site's name and where its ads come
  from, which is sent to nobody unless you send it;
- keeps a list of every time it went online (`net-log.jsonl`), shown in
  Keepnear's settings.

It never uploads anything from your computer.

## Talking to it

Keepnear starts `keepnear-net.exe` and writes one JSON object per line to it;
it answers one JSON object per line: `{"id":1,"op":"hello"}` →
`{"id":1,"ok":true,"version":"1.0.0","ytdlp":"2026.12.10"}`. Operations:
`hello`, `ensure`, `update`, `probe`, `fetch`, `forget`, `cancel`, `log`, `dial_start`, `p2p_…`, `good`, `ban`, `brake`. While a
`fetch` runs it sends `{"id":…,"ev":"progress","pct":42.5,"step":2,"done":…,"total":…,"speed":…,"eta":…}`
(1.8.0; step 1 reading, 2 downloading, 3 putting together; bytes, bytes a
second, seconds). A `fetch` that breaks off keeps what it has for 7 days: the
same `fetch` goes on from there; `forget` drops it.

Out to another place (`dial_start`, 1.4.0): Keepnear never goes online itself, so
it connects to this program on 127.0.0.1 and writes `KNOUT <key> p2p:<address>`
(the key is given to Keepnear only); this program passes the bytes both ways over
the direct connection — Keepnear's own TLS, end to end, which it never reads.

Directly to another home (`p2p_start`, `p2p_connect`, `p2p_stop`, 1.5.0; `p2p_network`,
1.5.2: this PC's network changed, looked at anew):
`p2p_start` gives this PC's lasting address (its key is in `p2p.key`) and, with
`to`, lets others in: each connection is handed to Keepnear there after one line
`KN p2p:<address>`. An address that knocks too often or tries
wrongly (`ban`) is stopped for a while; after many wrong tries (`brake`) only known
addresses (`good`) and a few new ones a minute get in.

## Disclaimer / 免责声明

This software is provided "as is", without warranty of any kind. You are
responsible for how you use it: only download content you have the right to
download, and follow the laws of your country and the terms of the sites you
use. The authors are not responsible for any misuse.

本软件按「原样」提供，不提供任何保证。使用者自行负责：只下载你有权下载的内容，
遵守你所在地的法律和所用网站的条款。作者不对任何不当使用负责。

## Licence

The Unlicense / public domain, like yt-dlp. (Keepnear itself is separate.)
