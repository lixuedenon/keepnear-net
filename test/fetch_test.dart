// test/fetch_test.dart
import 'package:keepnear_net/fetch.dart';
import 'package:keepnear_net/steps.dart';
import 'package:test/test.dart';

void main() {
  test('picture and sound: one progress', () {
    final r = StepReader();
    expect(r.read('KNPLAN 137+140|[{"format_id":"137","filesize":900},{"format_id":"140","filesize_approx":100.4}]')!.step, 2);
    var s = r.read('KN 137|downloading|450|900|NA|90.0')!;
    expect((s.done, s.total, s.pct, s.eta), (450, 1000, 45.0, 7));
    r.read('KN 137|finished|900|900|NA|NA');
    s = r.read('KN 140|downloading|50|100|NA|NA')!;
    expect((s.done, s.total, s.pct, s.eta), (950, 1000, 95.0, -1));
    expect(r.read('KNPP started|Merger')!.step, 3);
    expect(r.read('KNPP started|MoveFiles'), isNull);
    expect(r.read('[info] x'), isNull);
  });

  test('sizes not told: only what has arrived', () {
    final r = StepReader()..read('KNPLAN 0+1|[{"format_id":"0"},{"format_id":"1"}]');
    final s = r.read('KN 0|downloading|700|NA|900|5')!;
    expect((s.done, s.total, s.pct), (700, 0, -1.0));
  });

  test('an estimate that grows: never backwards', () {
    final r = StepReader()..read('KNPLAN 0|[]');
    expect(r.read('KN 0|downloading|50|NA|100|NA')!.pct, 50);
    expect(r.read('KN 0|downloading|55|NA|220|NA')!.pct, 50);
  });

  test('what went wrong, from all yt-dlp said', () {
    const t = 'ERROR: \n[download] Got error: HTTPConnection: Failed to establish a new connection: [Errno 111] refused. Giving up\nERROR: fragment 4 not found, unable to continue';
    expect(Fetcher.shortError(t), contains('Errno 111'));
    expect(BrokenOff(Fetcher.shortError(t), 3, t).network, isTrue);
    expect(Fetcher.shortError('WARNING: x\nERROR: [youtube] a: Video unavailable'), 'ERROR: [youtube] a: Video unavailable');
  });

  test('the network or the site', () {
    bool net(String t) => BrokenOff(t, 1).network;
    expect(net('ERROR: unable to download video data: <urlopen error [Errno 11001] getaddrinfo failed>'), isTrue);
    expect(net("ERROR: [download] Got error: HTTPSConnectionPool(host='x', port=443): Read timed out."), isTrue);
    expect(net('ERROR: [youtube] x: Video unavailable'), isFalse);
    expect(net('ERROR: unable to download video data: HTTP Error 403: Forbidden'), isFalse);
  });
}
