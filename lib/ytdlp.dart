// lib/ytdlp.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'net_log.dart';

/// yt-dlp: fetched from its own GitHub releases the first time it is
/// needed, checked against the SHA-256 it publishes, kept next to the
/// helper; looked for a newer one at most once a day.
class YtDlp {
  YtDlp(this.home, this.log);

  final Directory home;
  final NetLog log;

  static const _base = 'https://github.com/yt-dlp/yt-dlp/releases';
  static const _exe = 'yt-dlp.exe';

  File get exe => File('${home.path}${Platform.pathSeparator}$_exe');
  File get _checked => File('${home.path}${Platform.pathSeparator}yt-dlp.checked');

  /// The version installed ("2026.12.10"), or null.
  Future<String?> version() async {
    if (!exe.existsSync()) return null;
    try {
      final r = await Process.run(exe.path, ['--version']).timeout(const Duration(seconds: 30));
      final v = '${r.stdout}'.trim();
      return r.exitCode == 0 && v.isNotEmpty ? v : null;
    } catch (_) {
      return null;
    }
  }

  /// There, and looked for a newer one this week (unless [force]).
  /// [progress]: 0–100 while downloading.
  Future<String> ensure({bool force = false, void Function(double pct)? progress}) {
    // One at a time: a read and a download asked together fetch it once.
    final now = _ensuring;
    if (now != null && !force) return now;
    final f = _ensure(force, progress);
    _ensuring = f;
    return f.whenComplete(() {
      if (identical(_ensuring, f)) _ensuring = null;
    });
  }

  Future<String>? _ensuring;

  Future<String> _ensure(bool force, void Function(double pct)? progress) async {
    final have = await version();
    if (have != null && !force && _fresh()) return have;
    String latest;
    try {
      latest = await _latestTag();
    } catch (e) {
      if (have != null) return have; // offline: the one there will do
      rethrow;
    }
    if (have == latest) {
      _stamp();
      return have!;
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

  /// releases/latest redirects to …/tag/<version>; no API, no key.
  Future<String> _latestTag() async {
    final c = HttpClient()..userAgent = 'keepnear-net';
    try {
      final rq = await c.getUrl(Uri.parse('$_base/latest'));
      rq.followRedirects = false;
      final rs = await rq.close().timeout(const Duration(seconds: 30));
      await rs.drain<void>();
      final loc = rs.headers.value(HttpHeaders.locationHeader) ?? '';
      final tag = loc.split('/tag/').length == 2 ? loc.split('/tag/').last : '';
      if (tag.isEmpty) throw StateError('no yt-dlp version found (${rs.statusCode})');
      log.add('check', 'github.com', 'yt-dlp $tag');
      return tag;
    } finally {
      c.close(force: true);
    }
  }

  Future<void> _download(String tag, void Function(double pct)? progress) async {
    final sums = utf8.decode(await _get('$_base/download/$tag/SHA2-256SUMS'));
    final want = sums
        .split('\n')
        .map((l) => l.trim().split(RegExp(r'\s+')))
        .firstWhere((p) => p.length == 2 && p[1] == _exe, orElse: () => const [])
        .firstOrNull;
    if (want == null) throw StateError('yt-dlp $tag: no SHA-256 for $_exe');
    final part = File('${exe.path}.part');
    final bytes = await _get('$_base/download/$tag/$_exe', to: part, progress: progress);
    final got = sha256.convert(bytes).toString();
    if (got != want.toLowerCase()) {
      try {
        part.deleteSync();
      } catch (_) {}
      throw StateError('yt-dlp $tag: SHA-256 does not match');
    }
    if (exe.existsSync()) exe.deleteSync();
    part.renameSync(exe.path);
    log.add('update', 'github.com', 'yt-dlp $tag · ${(bytes.length / 1048576).toStringAsFixed(1)} MB');
  }

  /// GET [url] (redirects followed); also written to [to] when given.
  static Future<List<int>> get(String url, {File? to, void Function(double pct)? progress}) =>
      _get(url, to: to, progress: progress);

  static Future<List<int>> _get(String url, {File? to, void Function(double pct)? progress}) async {
    final c = HttpClient()..userAgent = 'keepnear-net';
    try {
      final rs = await (await c.getUrl(Uri.parse(url))).close().timeout(const Duration(seconds: 60));
      if (rs.statusCode != 200) throw HttpException('HTTP ${rs.statusCode}', uri: Uri.parse(url));
      final all = rs.contentLength;
      final out = <int>[];
      final sink = to?.openWrite();
      try {
        await for (final chunk in rs.timeout(const Duration(seconds: 60))) {
          out.addAll(chunk);
          sink?.add(chunk);
          if (progress != null && all > 0) progress(out.length * 100 / all);
        }
      } finally {
        await sink?.close();
      }
      return out;
    } finally {
      c.close(force: true);
    }
  }
}
