// lib/fetch.dart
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

  final Map<int, _Run> _running = {};

  static const _common = ['--no-playlist', '--no-warnings', '--ignore-config', '--no-cache-dir'];

  Future<Probe> probe(String url) async {
    // yt-dlp tries some formats out into a temporary file: in a folder of
    // its own, never the current one (1.4.1).
    final sep = Platform.pathSeparator;
    final work = Directory('${yt.home.path}${sep}work${sep}read-${DateTime.now().microsecondsSinceEpoch}')..createSync(recursive: true);
    try {
      return await _probe(url, work.path);
    } finally {
      try {
        work.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  Future<Probe> _probe(String url, String work) async {
    final p = await Process.start(yt.exe.path, [..._common, '--encoding', 'utf-8', '-P', work, '-J', url],
        environment: const {'PYTHONIOENCODING': 'utf-8', 'PYTHONUTF8': '1'});
    const dec = Utf8Decoder(allowMalformed: true);
    final outText = StringBuffer(), errText = StringBuffer();
    final out = p.stdout.transform(dec).listen(outText.write);
    final err = p.stderr.transform(dec).listen(errText.write);
    int code;
    try {
      code = await p.exitCode.timeout(const Duration(minutes: 2));
    } on TimeoutException {
      await _kill(p);
      throw StateError('reading took over 2 minutes');
    }
    // Programs it started may still hold its output: a moment, no more.
    try {
      await Future.wait([out.asFuture<void>(), err.asFuture<void>()]).timeout(const Duration(seconds: 3));
    } catch (_) {}
    unawaited(out.cancel());
    unawaited(err.cancel());
    log.add('read', siteOf(url), url);
    if (code != 0) throw StateError(_lastError('$errText'));
    final j = jsonDecode('$outText') as Map<String, Object?>;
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
    // Made in a work folder of its own, moved to [dir] only when whole: the
    // library never sees half a download.
    final work = Directory('${yt.home.path}${Platform.pathSeparator}work${Platform.pathSeparator}$id');
    if (work.existsSync()) work.deleteSync(recursive: true);
    work.createSync(recursive: true);
    final args = <String>[
      ..._common,
      '--encoding', 'utf-8',
      '--newline',
      '--no-mtime',
      '--progress-template', 'download:KN %(progress._percent_str)s|%(progress._total_bytes_str)s',
      '--print', 'after_move:KNFILE %(filepath)s',
      '--ffmpeg-location', ffmpeg,
      '-P', work.path,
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
    final p = await Process.start(yt.exe.path, args, environment: const {'PYTHONIOENCODING': 'utf-8', 'PYTHONUTF8': '1'});
    final run = _Run(p);
    _running[id] = run;
    String? made;
    final errs = <String>[];
    Timer? last;
    const dec = Utf8Decoder(allowMalformed: true);
    final out = p.stdout.transform(dec).transform(const LineSplitter()).listen((l) {
      if (l.startsWith('KNFILE ')) {
        made = l.substring(7).trim();
        // Everything is done once the file is in place: a yt-dlp that
        // still has not ended 30 s later is ended (and it counts).
        last ??= Timer(const Duration(seconds: 30), () {
          if (_running[id] == run) unawaited(_kill(p));
        });
      } else if (l.startsWith('KN ')) {
        final parts = l.substring(3).split('|');
        final pct = double.tryParse(parts.first.replaceAll('%', '').trim());
        if (pct != null) progress(pct, parts.length > 1 ? parts[1].trim() : '');
      } else if (l.contains('[ExtractAudio]') || l.contains('[Merger]')) {
        progress(100, 'ffmpeg');
      }
    });
    final err = p.stderr.transform(dec).transform(const LineSplitter()).listen((l) {
      errs.add(l);
      if (errs.length > 40) errs.removeAt(0);
    });
    final code = await p.exitCode;
    last?.cancel();
    // Programs it started (ffmpeg, Deno) may still hold its output: no
    // waiting for them past a moment.
    try {
      await Future.wait([out.asFuture<void>(), err.asFuture<void>()]).timeout(const Duration(seconds: 3));
    } catch (_) {}
    unawaited(out.cancel());
    unawaited(err.cancel());
    _running.remove(id);
    try {
      if (run.cancelled) throw const CancelledByUser();
      // The file: as printed, else the one file in the work folder.
      var file = made == null ? null : File(made!);
      if (file == null || !file.existsSync()) {
        final left = work.listSync().whereType<File>().where((f) => !f.path.endsWith('.part') && !f.path.endsWith('.ytdl')).toList();
        file = left.length == 1 ? left.first : null;
      }
      if (file == null || (code != 0 && made == null)) throw StateError(_lastError(errs.join('\n')));
      final name = file.path.split(Platform.pathSeparator).last;
      final to = _free(dir, name);
      try {
        file.renameSync(to);
      } catch (_) {
        file.copySync(to); // another drive
        file.deleteSync();
      }
      final size = File(to).lengthSync();
      log.add('download', siteOf(url), '${what == 'audio' ? 'audio' : 'video'} · ${(size / 1048576).toStringAsFixed(1)} MB');
      return to;
    } finally {
      try {
        work.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  /// [name] in [dir], or "name (2).ext" … when taken.
  static String _free(String dir, String name) {
    final sep = Platform.pathSeparator;
    var path = '$dir$sep$name';
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    for (var n = 2; File(path).existsSync(); n++) {
      path = '$dir$sep$stem ($n)$ext';
    }
    return path;
  }

  static Future<void> _kill(Process p) async {
    if (Platform.isWindows) {
      await Process.run('taskkill', ['/T', '/F', '/PID', '${p.pid}']);
    } else {
      p.kill();
    }
  }

  /// Stops [id] (yt-dlp and the ffmpeg / Deno it started).
  Future<bool> cancel(int id) async {
    final r = _running[id];
    if (r == null) return false;
    r.cancelled = true;
    await _kill(r.process);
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

class _Run {
  _Run(this.process);
  final Process process;
  bool cancelled = false;
}
