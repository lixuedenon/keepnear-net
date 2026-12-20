// lib/deno.dart
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'net_log.dart';
import 'ytdlp.dart';

/// Deno, the JavaScript runtime yt-dlp needs for YouTube (since yt-dlp
/// 2025.11.12). Fetched only when a YouTube address is used, from Deno's
/// own GitHub releases, checked against the SHA-256 it publishes, put next
/// to yt-dlp.exe (where yt-dlp looks for it); a newer one looked for at
/// most once a day. MIT licence.
class Deno {
  Deno(this.home, this.log);

  final Directory home;
  final NetLog log;

  static const _base = 'https://github.com/denoland/deno/releases';
  static const _zip = 'deno-x86_64-pc-windows-msvc.zip';

  File get exe => File('${home.path}${Platform.pathSeparator}deno.exe');
  File get _checked => File('${home.path}${Platform.pathSeparator}deno.checked');

  /// Does [url] need it?
  static bool neededFor(String url) {
    final h = siteOf(url);
    return h == 'youtube.com' || h.endsWith('.youtube.com') || h == 'youtu.be' || h == 'youtube-nocookie.com';
  }

  Future<String?> version() async {
    if (!exe.existsSync()) return null;
    try {
      final r = await Process.run(exe.path, ['--version']).timeout(const Duration(seconds: 30));
      final first = '${r.stdout}'.split('\n').first.trim(); // "deno 2.6.5 (…)"
      return r.exitCode == 0 && first.startsWith('deno ') ? first.split(' ')[1] : null;
    } catch (_) {
      return null;
    }
  }

  Future<String>? _ensuring;

  Future<String> ensure({bool force = false, void Function(double pct)? progress}) {
    final now = _ensuring;
    if (now != null && !force) return now;
    final f = _ensure(force, progress);
    _ensuring = f;
    return f.whenComplete(() {
      if (identical(_ensuring, f)) _ensuring = null;
    });
  }

  Future<String> _ensure(bool force, void Function(double pct)? progress) async {
    final have = await version();
    if (have != null && !force && _fresh()) return have;
    String latest;
    try {
      latest = await _latestTag();
    } catch (e) {
      if (have != null) return have;
      rethrow;
    }
    if (have != null && 'v$have' == latest) {
      _stamp();
      return have;
    }
    try {
      await _download(latest, progress);
    } catch (e) {
      // Not all there yet (a release still uploading), no network, a file
      // in use…: the one there stays; tried again next time.
      if (have != null) {
        log.add('skip', 'github.com', '$e');
        return have;
      }
      rethrow;
    }
    _stamp();
    return await version() ?? latest;
  }

  bool _fresh() {
    try {
      return DateTime.now().difference(_checked.lastModifiedSync()).inHours < 24;
    } catch (_) {
      return false;
    }
  }

  void _stamp() {
    try {
      _checked.writeAsStringSync(DateTime.now().toIso8601String());
    } catch (_) {}
  }

  Future<String> _latestTag() async {
    final c = HttpClient()..userAgent = 'keepnear-net';
    try {
      final rq = await c.getUrl(Uri.parse('$_base/latest'));
      rq.followRedirects = false;
      final rs = await rq.close().timeout(const Duration(seconds: 30));
      await rs.drain<void>();
      final loc = rs.headers.value(HttpHeaders.locationHeader) ?? '';
      final tag = loc.contains('/tag/') ? loc.split('/tag/').last : '';
      if (tag.isEmpty) throw StateError('no Deno version found (${rs.statusCode})');
      log.add('check', 'github.com', 'deno $tag');
      return tag;
    } finally {
      c.close(force: true);
    }
  }

  Future<void> _download(String tag, void Function(double pct)? progress) async {
    // "Hash      : EFDEB5…" (PowerShell's Get-FileHash, as Deno publishes it).
    final sums = String.fromCharCodes(await YtDlp.get('$_base/download/$tag/$_zip.sha256sum'));
    final want = RegExp(r'[0-9A-Fa-f]{64}').firstMatch(sums)?.group(0)?.toLowerCase();
    if (want == null) throw StateError('deno $tag: no SHA-256');
    final zip = File('${home.path}${Platform.pathSeparator}$_zip');
    final bytes = await YtDlp.get('$_base/download/$tag/$_zip', to: zip, progress: progress);
    if (sha256.convert(bytes).toString() != want) {
      _delete(zip);
      throw StateError('deno $tag: SHA-256 does not match');
    }
    final tmp = Directory('${home.path}${Platform.pathSeparator}deno-new');
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    tmp.createSync();
    // Windows 10+ has bsdtar, which reads ZIP files.
    final r = await Process.run('tar', ['-xf', zip.path, '-C', tmp.path]);
    _delete(zip);
    final got = File('${tmp.path}${Platform.pathSeparator}deno.exe');
    if (r.exitCode != 0 || !got.existsSync()) {
      tmp.deleteSync(recursive: true);
      throw StateError('deno $tag: could not unpack (${r.stderr})');
    }
    _delete(exe);
    got.renameSync(exe.path);
    tmp.deleteSync(recursive: true);
    log.add('update', 'github.com', 'deno $tag · ${(bytes.length / 1048576).toStringAsFixed(1)} MB');
  }

  static void _delete(File f) {
    try {
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
