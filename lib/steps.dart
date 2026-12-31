// lib/steps.dart
import 'dart:convert';
import 'dart:math';

/// Where a download is: 1 reading the address, 2 downloading, 3 putting
/// picture and sound together.
class Step {
  const Step(this.step, {this.done = 0, this.total = 0, this.speed = 0, this.eta = -1, this.pct = -1});

  final int step;

  /// Bytes so far and in all (0: the site does not say).
  final int done, total;

  /// Bytes a second (0: not known yet).
  final double speed;

  /// Seconds left, -1: not known.
  final int eta;

  /// Percent of the download, picture and sound together; -1: not known.
  final double pct;

  Map<String, Object?> toJson() => {
        'step': step,
        if (step == 2) ...{'done': done, if (total > 0) 'total': total, if (speed > 0) 'speed': speed.round(), if (eta >= 0) 'eta': eta},
      };
}

/// Makes one progress of what yt-dlp prints: picture and sound come one
/// after the other, each counted from 0 by yt-dlp.
class StepReader {
  /// What yt-dlp is asked to print ([read] takes it).
  static const args = [
    '--progress',
    '--progress-template',
    'download:KN %(info.format_id)s|%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s',
    '--progress-template',
    'postprocess:KNPP %(progress.status)s|%(progress.postprocessor)s',
    '--print',
    'before_dl:KNPLAN %(format_id)s|%(requested_formats.:.{format_id,filesize,filesize_approx})j',
  ];

  /// Sizes the site gave, by format.
  final Map<String, int> _plan = {};
  int _parts = 1;

  final Map<String, int> _done = {}, _total = {};
  String? _now;
  double _best = -1;

  /// Null: nothing new to show.
  Step? read(String line) {
    if (line.startsWith('KNPLAN ')) {
      final p = line.substring(7);
      final bar = p.indexOf('|');
      _parts = max(1, p.substring(0, bar < 0 ? p.length : bar).split('+').length);
      try {
        for (final f in jsonDecode(p.substring(bar + 1)) as List) {
          final size = (f as Map)['filesize'] ?? f['filesize_approx'];
          if (size is num && size > 0) _plan['${f['format_id']}'] = size.round();
        }
      } catch (_) {
        // One part only.
      }
      return const Step(2);
    }
    if (line.startsWith('KNPP ')) {
      // (Moving the finished file is nothing to wait for.)
      return line.startsWith('KNPP started') && !line.endsWith('|MoveFiles') ? const Step(3) : null;
    }
    if (!line.startsWith('KN ')) return null;
    final v = line.substring(3).split('|');
    if (v.length < 6) return null;
    double? n(int i) => double.tryParse(v[i].trim());
    final id = _now = v[0];
    final had = n(2);
    if (had != null) _done[id] = had.round();
    final exact = n(3), about = n(4);
    final all = exact ?? about;
    if (all != null && all > 0) _total[id] = all.round();
    return _sum(n(5) ?? 0);
  }

  Step _sum(double speed) {
    final done = _done.values.fold<int>(0, (a, b) => a + b);
    var total = 0, known = 0;
    for (final id in {..._plan.keys, ..._total.keys}) {
      total += max(_done[id] ?? 0, _total[id] ?? _plan[id]!);
      known++;
    }
    if (known < _parts) total = 0;
    if (total > 0) _best = max(_best, min(100, done * 100 / total));
    final left = total - done;
    return Step(2, done: done, total: total, speed: speed, eta: total > 0 && speed > 0 ? (left / speed).ceil() : -1, pct: total > 0 ? _best : -1);
  }

  /// The format being fetched now.
  String? get now => _now;
}
