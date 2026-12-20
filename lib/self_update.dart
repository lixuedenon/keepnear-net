// lib/self_update.dart
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'net_log.dart';
import 'ytdlp.dart';

/// The helper's own new versions: looked for on its GitHub releases; the
/// ZIP fetched next to it (update\), checked against the SHA-256 published
/// with it. Installing is Keepnear's (a running program can't replace
/// itself on Windows); versions Keepnear found broken (file "bad") are
/// skipped. Only ever upwards.
class SelfUpdate {
  SelfUpdate(this.home, this.log, this.current);

  final Directory home;
  final NetLog log;
  final String current;

  static const _base = 'https://github.com/lixuedenon/keepnear-net/releases';

  /// A newer version ready to install: (version, zip path), or null.
  Future<(String, String)?> check() async {
    final tag = await _latestTag(); // "v1.0.3"
    final v = tag.startsWith('v') ? tag.substring(1) : tag;
    if (!newer(v, current) || _bad().contains(v)) return null;
    final dir = Directory('${home.path}${Platform.pathSeparator}update');
    dir.createSync(recursive: true);
    final zip = File('${dir.path}${Platform.pathSeparator}Keepnear-Net-$v.zip');
    // Already fetched and whole: no second download.
    if (zip.existsSync() && await _matches(zip, tag)) return (v, zip.path);
    final part = File('${zip.path}.part');
    final bytes = await YtDlp.get('$_base/download/$tag/Keepnear-Net.zip', to: part);
    final want = await _sum(tag);
    if (sha256.convert(bytes).toString() != want) {
      _delete(part);
      throw StateError('keepnear-net $v: SHA-256 does not match');
    }
    _delete(zip);
    part.renameSync(zip.path);
    log.add('update', 'github.com', 'keepnear-net $v · ${(bytes.length / 1048576).toStringAsFixed(1)} MB');
    // Older fetched ones go.
    for (final f in dir.listSync().whereType<File>()) {
      if (f.path != zip.path) _delete(f);
    }
    return (v, zip.path);
  }

  Future<bool> _matches(File zip, String tag) async {
    try {
      return sha256.convert(await zip.readAsBytes()).toString() == await _sum(tag);
    } catch (_) {
      return false;
    }
  }

  /// "…sha256  Keepnear-Net.zip" → the hash (missing while a release is
  /// still uploading: an error, tried again later).
  static Future<String> _sum(String tag) async {
    final text = String.fromCharCodes(await YtDlp.get('$_base/download/$tag/Keepnear-Net.zip.sha256'));
    final h = RegExp(r'[0-9a-fA-F]{64}').firstMatch(text)?.group(0);
    if (h == null) throw StateError('keepnear-net $tag: no SHA-256 yet');
    return h.toLowerCase();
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
      if (tag.isEmpty) throw StateError('no keepnear-net version found (${rs.statusCode})');
      log.add('check', 'github.com', 'keepnear-net $tag');
      return tag;
    } finally {
      c.close(force: true);
    }
  }

  Set<String> _bad() {
    try {
      return File('${home.path}${Platform.pathSeparator}bad').readAsLinesSync().map((l) => l.trim()).toSet();
    } catch (_) {
      return const {};
    }
  }

  /// "1.0.10" > "1.0.9".
  static bool newer(String a, String b) {
    List<int> p(String v) => [for (final x in v.split('.')) int.tryParse(x) ?? 0];
    final x = p(a), y = p(b);
    for (var i = 0; i < 3; i++) {
      final m = i < x.length ? x[i] : 0, n = i < y.length ? y[i] : 0;
      if (m != n) return m > n;
    }
    return false;
  }

  static void _delete(File f) {
    try {
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}
