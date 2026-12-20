// bin/keepnear_net.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:keepnear_net/deno.dart';
import 'package:keepnear_net/fetch.dart';
import 'package:keepnear_net/net_log.dart';
import 'package:keepnear_net/ytdlp.dart';

/// Keepnear's network helper. Keepnear starts it and talks to it one JSON
/// object per line on stdin / stdout (see README.md). Ends when stdin ends.
const String version = '1.0.1';

Future<void> main(List<String> argv) async {
  final home = File(Platform.resolvedExecutable).parent;
  final log = NetLog(home);
  final yt = YtDlp(home, log);
  final deno = Deno(home, log);
  final fetcher = Fetcher(yt, log);

  // Keepnear reads UTF-8 (names in any language).
  stdout.encoding = utf8;
  void send(Map<String, Object?> m) => stdout.writeln(jsonEncode(m));

  if (argv.contains('--version')) {
    stdout.writeln(version);
    return;
  }

  Future<void> handle(Map<String, Object?> rq) async {
    final id = (rq['id'] as num?)?.toInt() ?? 0;
    void progress(double pct, String text) => send({'id': id, 'ev': 'progress', 'pct': pct, 'text': text});
    // yt-dlp, and Deno for YouTube: there and fresh.
    Future<void> tools(String url) async {
      await yt.ensure(progress: (p) => progress(p, 'yt-dlp'));
      if (Deno.neededFor(url)) await deno.ensure(progress: (p) => progress(p, 'deno'));
    }

    try {
      switch (rq['op']) {
        case 'hello':
          send({'id': id, 'ok': true, 'version': version, 'ytdlp': await yt.version(), 'deno': await deno.version()});
        case 'ensure':
          final v = await yt.ensure(progress: (p) => progress(p, 'yt-dlp'));
          send({'id': id, 'ok': true, 'ytdlp': v});
        case 'update':
          final v = await yt.ensure(force: true, progress: (p) => progress(p, 'yt-dlp'));
          final d = deno.exe.existsSync() ? await deno.ensure(force: true, progress: (p) => progress(p, 'deno')) : null;
          send({'id': id, 'ok': true, 'ytdlp': v, 'deno': d});
        case 'probe':
          await tools('${rq['url']}');
          final p = await fetcher.probe('${rq['url']}');
          send({'id': id, 'ok': true, ...p.toJson()});
        case 'fetch':
          await tools('${rq['url']}');
          final path = await fetcher.fetch(
            id,
            url: '${rq['url']}',
            what: '${rq['what'] ?? 'audio'}',
            fmt: '${rq['fmt'] ?? 'orig'}',
            height: (rq['height'] as num?)?.toInt() ?? 0,
            dir: '${rq['dir']}',
            ffmpeg: '${rq['ffmpeg']}',
            progress: progress,
          );
          send({'id': id, 'ok': true, 'path': path});
        case 'cancel':
          send({'id': id, 'ok': await fetcher.cancel((rq['target'] as num?)?.toInt() ?? -1)});
        case 'log':
          send({'id': id, 'ok': true, 'items': log.recent(max: (rq['max'] as num?)?.toInt() ?? 50)});
        default:
          send({'id': id, 'ok': false, 'error': 'unknown op ${rq['op']}'});
      }
    } on CancelledByUser {
      send({'id': id, 'ok': false, 'cancelled': true});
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
  await fetcher.cancelAll();
  exit(0);
}
