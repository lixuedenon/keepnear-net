// apps/net/lib/fetch.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'net_log.dart';
import 'ytdlp.dart';

/// What a web address holds (one video; lists are not read).
class Probe {
  Probe(this.title, this.site, this.seconds, this.thumb, this.heights);

  final String title;
  final String site;
  final double seconds;
  final String? thumb;

  /// Video heights offered (1080, 720…), biggest first; empty: sound only.
  final List<int> heights;

  Map<String, Object?> toJson() => {'title': title, 'site': site, 'seconds': seconds, 'thumb': thumb, 'heights': heights};
}

/// Reading and downloading through yt-dlp.
class Fetcher {
  Fetcher(this.yt, this.log);

  final YtDlp yt;
  final NetLog log;

  final Map<int, Process> _running = {};

  static const _common = ['--no-playlist', '--no-warnings', '--ignore-config', '--no-cache-dir'];

  Future<Probe> probe(String url) async {
    final r = await Process.run(yt.exe.path, [..._common, '-J', url], stdoutEncoding: utf8, stderrEncoding: utf8)
        .timeout(const Duration(minutes: 2));
    log.add('read', siteOf(url), url);
    if (r.exitCode != 0) throw StateError(_lastError('${r.stderr}'));
    final j = jsonDecode('${r.stdout}') as Map<String, Object?>;
    final heights = <int>{
      for (final f in (j['formats'] as List? ?? const []))
        if (f is Map && f['vcodec'] != 'none' && f['height'] is num) (f['height'] as num).toInt(),
    }.toList()
      ..sort((a, b) => b.compareTo(a));
    return Probe(
      '${j['title'] ?? j['id'] ?? url}',
      '${j['extractor_key'] ?? siteOf(url)}',
      (j['duration'] as num?)?.toDouble() ?? 0,
      j['thumbnail'] as String?,
      heights,
    );
  }

  /// Downloads [url] into [dir]: [what] 'audio' ([fmt] 'orig' / 'mp3' /
  /// 'm4a') or 'video' (MP4, at most [height], 0: the best). [ffmpeg]:
  /// Keepnear's. The file made.
  Future<String> fetch(
    int id, {
    required String url,
    required String what,
    required String fmt,
    required int height,
    required String dir,
    required String ffmpeg,
    required void Function(double pct, String text) progress,
  }) async {
    final args = <String>[
      ..._common,
      '--newline',
      '--no-mtime',
      '--no-part',
      '--progress-template', 'download:KN %(progress._percent_str)s|%(progress._total_bytes_str)s',
      '--print', 'after_move:KNFILE %(filepath)s',
      '--ffmpeg-location', ffmpeg,
      '-P', dir,
      '-o', '%(title).120B.%(ext)s',
      if (what == 'audio') ...[
        '-f', fmt == 'm4a' ? 'bestaudio[ext=m4a]/bestaudio' : 'bestaudio/best',
        if (fmt == 'mp3') ...['-x', '--audio-format', 'mp3', '--audio-quality', '0'],
        if (fmt == 'm4a') ...['-x', '--audio-format', 'm4a'],
      ] else ...[
        // MP4 / M4A first (plays everywhere), the biggest up to [height].
        '-S', height > 0 ? 'res:$height,ext:mp4:m4a' : 'res,ext:mp4:m4a',
        '--merge-output-format', 'mp4',
      ],
      url,
    ];
    final p = await Process.start(yt.exe.path, args);
    _running[id] = p;
    String? made;
    final errs = <String>[];
    final out = p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
      if (l.startsWith('KNFILE ')) {
        made = l.substring(7).trim();
      } else if (l.startsWith('KN ')) {
        final parts = l.substring(3).split('|');
        final pct = double.tryParse(parts.first.replaceAll('%', '').trim());
        if (pct != null) progress(pct, parts.length > 1 ? parts[1].trim() : '');
      } else if (l.contains('[ExtractAudio]') || l.contains('[Merger]')) {
        progress(100, 'ffmpeg');
      }
    });
    final err = p.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
      errs.add(l);
      if (errs.length > 40) errs.removeAt(0);
    });
    final code = await p.exitCode;
    await out.asFuture<void>().catchError((_) {});
    await err.asFuture<void>().catchError((_) {});
    final cancelled = !_running.containsKey(id);
    _running.remove(id);
    if (cancelled) throw const CancelledByUser();
    if (code != 0 || made == null) throw StateError(_lastError(errs.join('\n')));
    final size = File(made!).existsSync() ? File(made!).lengthSync() : 0;
    log.add('download', siteOf(url), '${what == 'audio' ? 'audio' : 'video'} · ${(size / 1048576).toStringAsFixed(1)} MB');
    return made!;
  }

  /// Stops [id] (yt-dlp and the ffmpeg it started).
  Future<bool> cancel(int id) async {
    final p = _running.remove(id);
    if (p == null) return false;
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/T', '/F', '/PID', '${p.pid}']);
    } else {
      p.kill();
    }
    return true;
  }

  Future<void> cancelAll() async {
    for (final id in [..._running.keys]) {
      await cancel(id);
    }
  }

  /// yt-dlp's last "ERROR:" line, short.
  static String _lastError(String text) {
    final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final e = lines.lastWhere((l) => l.startsWith('ERROR'), orElse: () => lines.isEmpty ? 'yt-dlp failed' : lines.last);
    return e.length > 400 ? e.substring(0, 400) : e;
  }
}

class CancelledByUser implements Exception {
  const CancelledByUser();
  @override
  String toString() => 'cancelled';
}
