// lib/fetch.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'net_log.dart';
import 'steps.dart';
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
    if (code != 0) throw StateError(shortError('$errText'));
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
  /// Keepnear's. The file made. Broken off: what is there already stays for
  /// [keep], and the same asked again goes on from it (1.8.0) —
  /// [BrokenOff].
  Future<String> fetch(
    int id, {
    required String url,
    required String what,
    required String fmt,
    required int height,
    required String dir,
    required String ffmpeg,
    required void Function(Step s) progress,
  }) async {
    // Made in a work folder of its own, moved to [dir] only when whole: the
    // library never sees half a download.
    _oldGo();
    final key = _key(url, what, fmt, height);
    if (!_keys.add(key)) throw StateError('this is being downloaded already');
    try {
      final work = _workOf(key);
      try {
        return await _fetch(id, url, what, fmt, height, dir, ffmpeg, progress, work, skipGone: false);
      } on BrokenOff catch (e) {
        // A piece is gone from the site for good (not the network): without
        // it, as yt-dlp would have done.
        if (!_pieceGone.hasMatch(e.all)) rethrow;
        return await _fetch(id, url, what, fmt, height, dir, ffmpeg, progress, work, skipGone: true);
      }
    } finally {
      _keys.remove(key);
    }
  }

  static const Duration keep = Duration(days: 7);
  final Set<String> _keys = {};
  static final _pieceGone = RegExp(r'fragment[\s\S]*HTTP Error 4(04|10)|HTTP Error 4(04|10)[\s\S]*fragment', caseSensitive: false);

  static String _key(String url, String what, String fmt, int height) =>
      sha256.convert(utf8.encode('$url|$what|$fmt|$height')).toString().substring(0, 24);

  Directory _workOf(String key) => Directory('${yt.home.path}${Platform.pathSeparator}work${Platform.pathSeparator}part-$key');

  /// What is there of a broken-off download goes (no longer wanted).
  void forget({required String url, required String what, required String fmt, required int height}) {
    final key = _key(url, what, fmt, height);
    if (!_keys.contains(key)) _drop(_workOf(key));
  }

  static void _drop(Directory d) {
    try {
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
  }

  /// Parts nobody went on with for [keep] (and those of older versions).
  void _oldGo() {
    final all = Directory('${yt.home.path}${Platform.pathSeparator}work');
    if (!all.existsSync()) return;
    for (final d in all.listSync().whereType<Directory>()) {
      final name = d.path.split(Platform.pathSeparator).last;
      if (name.startsWith('read-') || _keys.any((k) => name == 'part-$k')) continue;
      try {
        final times = [d.statSync().modified, for (final f in d.listSync()) f.statSync().modified];
        final last = times.reduce((a, b) => a.isAfter(b) ? a : b);
        if (!name.startsWith('part-') || DateTime.now().difference(last) > keep) _drop(d);
      } catch (_) {}
    }
  }

  Future<String> _fetch(int id, String url, String what, String fmt, int height, String dir, String ffmpeg, void Function(Step s) progress, Directory work,
      {required bool skipGone}) async {
    work.createSync(recursive: true);
    final args = <String>[
      ..._common,
      '--encoding', 'utf-8',
      '--newline',
      '--no-mtime',
      ...StepReader.args,
      // A short gap in the network is got over here.
      '--socket-timeout', '20',
      '--retry-sleep', 'http:3',
      '--retry-sleep', 'fragment:3',
      // Never a video with holes because the network was gone.
      if (!skipGone) '--abort-on-unavailable-fragments',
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
    final reader = StepReader();
    var pct = -1.0;
    progress(const Step(1));
    // The download is told on stdout, putting together on stderr.
    void heard(String l) {
      final st = reader.read(l);
      if (st == null) return;
      if (st.pct >= 0) pct = st.pct;
      progress(st);
    }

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
      } else {
        heard(l);
      }
    });
    final err = p.stderr.transform(dec).transform(const LineSplitter()).listen((l) {
      if (l.startsWith('KNPP ')) return heard(l);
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
      if (file == null || (code != 0 && made == null)) {
        final all = errs.join('\n');
        throw BrokenOff(shortError(all), pct, all);
      }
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
      _drop(work);
      return to;
    } on CancelledByUser {
      // Windows lets go of the files a moment after the programs ended.
      for (var n = 0; n < 5 && work.existsSync(); n++) {
        if (n > 0) await Future<void>.delayed(const Duration(milliseconds: 400));
        _drop(work);
      }
      rethrow;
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
  static String shortError(String text) {
    // ("ERROR:" may stand alone, what it was on the next line.)
    text = text.replaceAll(RegExp(r'ERROR:\s+'), 'ERROR: ');
    final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final e = lines.lastWhere((l) => l.startsWith('ERROR'), orElse: () => lines.isEmpty ? 'yt-dlp failed' : lines.last);
    // The reason, not only "fragment 4 not found".
    final why = lines.lastWhere((l) => l.contains('Got error:'), orElse: () => '');
    if (why.isNotEmpty) return why.length > 400 ? why.substring(0, 400) : why;
    return e.length > 400 ? e.substring(0, 400) : e;
  }
}

class CancelledByUser implements Exception {
  const CancelledByUser();
  @override
  String toString() => 'cancelled';
}

/// A download that did not get to its end.
class BrokenOff implements Exception {
  const BrokenOff(this.cause, this.pct, [String? all]) : all = all ?? cause;

  final String cause;

  /// Everything yt-dlp said.
  final String all;

  /// How far it was, -1: not known.
  final double pct;

  /// The network, not the site or the address.
  bool get network => RegExp(
        r'timed? ?out|getaddrinfo|resolve|connection|network|unreachable|reset by|errno (11001|-?2|-?3|101|104|110|111|113)\b|winerror (100\d\d)|remote end closed|incompleteread|bytes read',
        caseSensitive: false,
      ).hasMatch(all);

  @override
  String toString() => cause;
}

class _Run {
  _Run(this.process);
  final Process process;
  bool cancelled = false;
}
