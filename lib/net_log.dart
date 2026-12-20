// apps/net/lib/net_log.dart
import 'dart:convert';
import 'dart:io';

/// Every time the helper went online: when, what kind, which site, what.
/// One JSON object per line in net-log.jsonl; the newest 500 are kept.
class NetLog {
  NetLog(Directory home) : _file = File('${home.path}${Platform.pathSeparator}net-log.jsonl');

  final File _file;

  void add(String kind, String site, String what) {
    try {
      _file.writeAsStringSync(
        '${jsonEncode({'t': DateTime.now().millisecondsSinceEpoch, 'k': kind, 's': site, 'w': what})}\n',
        mode: FileMode.append,
        flush: true,
      );
      if (_file.lengthSync() > 400 * 1024) {
        final lines = _file.readAsLinesSync();
        _file.writeAsStringSync('${lines.skip(lines.length - 500).join('\n')}\n');
      }
    } catch (_) {}
  }

  /// The newest [max], newest first.
  List<Map<String, Object?>> recent({int max = 50}) {
    try {
      final lines = _file.readAsLinesSync();
      return [
        for (final l in lines.reversed.take(max))
          if (l.trim().isNotEmpty) (jsonDecode(l) as Map).cast<String, Object?>(),
      ];
    } catch (_) {
      return const [];
    }
  }
}

/// "www.youtube.com" → "youtube.com".
String siteOf(String url) {
  final h = Uri.tryParse(url)?.host ?? '';
  return h.startsWith('www.') ? h.substring(4) : (h.isEmpty ? url : h);
}
