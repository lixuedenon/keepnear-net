// bin/keepnear_net.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:keepnear_net/deno.dart';
import 'package:keepnear_net/fetch.dart';
import 'package:keepnear_net/net_log.dart';
import 'package:keepnear_net/dial.dart';
import 'package:keepnear_net/outside.dart';
import 'package:keepnear_net/p2p.dart';
import 'package:keepnear_net/self_update.dart';
import 'package:keepnear_net/ytdlp.dart';

/// Keepnear's network helper. Keepnear starts it and talks to it one JSON
/// object per line on stdin / stdout (see README.md). Ends when stdin ends.
const String version = '1.5.2';

Future<void> main(List<String> argv) async {
  final home = File(Platform.resolvedExecutable).parent;
  final log = NetLog(home);
  final yt = YtDlp(home, log);
  final deno = Deno(home, log);
  final fetcher = Fetcher(yt, log);
  final self = SelfUpdate(home, log, version);
  final outside = Outside(log);
  final p2p = P2p(home, log);
  final dialer = Dialer(log, p2p);

  // Keepnear reads UTF-8 (names in any language).
  stdout.encoding = utf8;
  void send(Map<String, Object?> m) => stdout.writeln(jsonEncode(m));

  if (argv.contains('--version')) {
    stdout.writeln(version);
    return;
  }

  // Programs started here write to the current folder when told of no other;
  // Keepnear's may be system32 (1.4.1).
  try {
    Directory.current = home;
  } catch (_) {}

  Future<void> handle(Map<String, Object?> rq) async {
    final id = (rq['id'] as num?)?.toInt() ?? 0;
    void progress(double pct, String text) => send({'id': id, 'ev': 'progress', 'pct': pct, 'text': text});
    // yt-dlp, and Deno for YouTube: there and fresh.
    Future<void> tools(String url) async {
      await yt.ensure(progress: (p) => progress(p, 'yt-dlp'));
      if (Deno.neededFor(url)) await deno.ensure(progress: (p) => progress(p, 'deno'));
    }

    /// [work], and when it fails: newer yt-dlp / Deno looked for at once
    /// (a site changed since the last look); one more try with them. Still
    /// failing with the newest: said so ('latest').
    Future<T> retrying<T>(String url, Future<T> Function() work) async {
      try {
        return await work();
      } on CancelledByUser {
        rethrow;
      } catch (e) {
        final had = (await yt.version(), await deno.version());
        try {
          await yt.ensure(force: true, progress: (p) => progress(p, 'yt-dlp'));
          if (Deno.neededFor(url)) await deno.ensure(force: true, progress: (p) => progress(p, 'deno'));
        } catch (_) {}
        final now = (await yt.version(), await deno.version());
        if (now == had) throw _Latest(e);
        log.add('retry', siteOf(url), 'yt-dlp ${now.$1} · deno ${now.$2}');
        return await work();
      }
    }

    try {
      switch (rq['op']) {
        case 'hello':
          send({'id': id, 'ok': true, 'version': version, 'ytdlp': await yt.version(), 'deno': await deno.version()});
        case 'ensure':
          final v = await yt.ensure(progress: (p) => progress(p, 'yt-dlp'));
          send({'id': id, 'ok': true, 'ytdlp': v});
        case 'update':
          // All three; [force]: now, else only what was not looked at today.
          // One failing (no network…) does not stop the others.
          final force = rq['force'] == true;
          String? v, d, err;
          (String, String)? mine;
          try {
            v = await yt.ensure(force: force, progress: (p) => progress(p, 'yt-dlp'));
          } catch (e) {
            err = '$e';
          }
          try {
            // Deno only where YouTube was used (it is 40 MB).
            if (deno.exe.existsSync()) d = await deno.ensure(force: force, progress: (p) => progress(p, 'deno'));
          } catch (e) {
            err ??= '$e';
          }
          try {
            mine = await self.check();
          } catch (e) {
            err ??= '$e';
          }
          send({
            'id': id,
            'ok': true,
            'ytdlp': v,
            'deno': d,
            if (mine != null) 'self': {'version': mine.$1, 'zip': mine.$2},
            'error': ?err,
          });
        case 'probe':
          final url = '${rq['url']}';
          await tools(url);
          final p = await retrying(url, () => fetcher.probe(url));
          send({'id': id, 'ok': true, ...p.toJson()});
        case 'fetch':
          final url = '${rq['url']}';
          await tools(url);
          final path = await retrying(url, () => fetcher.fetch(
            id,
            url: '${rq['url']}',
            what: '${rq['what'] ?? 'audio'}',
            fmt: '${rq['fmt'] ?? 'orig'}',
            height: (rq['height'] as num?)?.toInt() ?? 0,
            dir: '${rq['dir']}',
            ffmpeg: '${rq['ffmpeg']}',
            progress: progress,
          ));
          send({'id': id, 'ok': true, 'path': path});
        case 'outside_start':
          // Keepnear 1.1+: paired phones away from home.
          final st = await outside.start((rq['ext'] as num).toInt(), (rq['to'] as num).toInt());
          send({'id': id, 'ok': true, ...st});
        case 'outside_status':
          // The public address again (it may have changed).
          if (rq['refresh'] == true) outside.publicIp = await Outside.stunAddress() ?? outside.publicIp;
          send({'id': id, 'ok': true, ...outside.status()});
        case 'dial_start':
          // Keepnear 1.4+: connections out to PCs paired from afar.
          send({'id': id, 'ok': true, ...await dialer.start()});
        case 'p2p_start':
          // Keepnear 1.5+: straight to a PC in another home, no port open.
          // [to]: Keepnear's entry, when this PC may be reached too.
          send({'id': id, 'ok': true, ...await p2p.start((rq['to'] as num?)?.toInt())});
        case 'p2p_connect':
          send({'id': id, 'ok': true, ...await p2p.connect('${rq['peer']}')});
        case 'p2p_network':
          // Keepnear 0.1.0-beta.222+: another Wi-Fi, a hotspot on or off.
          await p2p.network();
          send({'id': id, 'ok': true});
        case 'p2p_stop':
          await p2p.closeIn();
          send({'id': id, 'ok': true});
        case 'outside_stop':
          await outside.stop();
          send({'id': id, 'ok': true});
        case 'good':
          outside.good('${rq['address']}');
          send({'id': id, 'ok': true});
        case 'brake':
          outside.brake(Duration(minutes: (rq['minutes'] as num?)?.toInt() ?? 30));
          send({'id': id, 'ok': true});
        case 'ban':
          final from = '${rq['address']}', minutes = (rq['minutes'] as num?)?.toInt() ?? 60;
          if (from.startsWith('p2p:')) {
            await p2p.ban(from.substring(4), minutes);
          } else {
            outside.ban(from, Duration(minutes: minutes));
          }
          send({'id': id, 'ok': true});
        case 'cancel':
          send({'id': id, 'ok': await fetcher.cancel((rq['target'] as num?)?.toInt() ?? -1)});
        case 'log':
          send({'id': id, 'ok': true, 'items': log.recent(max: (rq['max'] as num?)?.toInt() ?? 50)});
        default:
          send({'id': id, 'ok': false, 'error': 'unknown op ${rq['op']}'});
      }
    } on CancelledByUser {
      send({'id': id, 'ok': false, 'cancelled': true});
    } on _Latest catch (e) {
      send({'id': id, 'ok': false, 'error': '${e.cause}', 'latest': true});
    } catch (e) {
      send({'id': id, 'ok': false, 'error': '$e'});
    }
  }

  await for (final line in stdin.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter())) {
    if (line.trim().isEmpty) continue;
    Map<String, Object?> rq;
    try {
      rq = (jsonDecode(line) as Map).cast<String, Object?>();
    } catch (_) {
      send({'ok': false, 'error': 'not JSON'});
      continue;
    }
    unawaited(handle(rq));
  }
  // Keepnear went away: stop what still runs.
  await p2p.stop();
  await fetcher.cancelAll();
  await outside.stop();
  await dialer.stop();
  exit(0);
}

/// Failed with the newest yt-dlp / Deno already there.
class _Latest implements Exception {
  _Latest(this.cause);
  final Object cause;
}
