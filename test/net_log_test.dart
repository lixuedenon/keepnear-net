// test/net_log_test.dart
import 'dart:io';

import 'package:keepnear_net/deno.dart';
import 'package:keepnear_net/net_log.dart';
import 'package:test/test.dart';

void main() {
  test('only YouTube needs Deno', () {
    expect(Deno.neededFor('https://www.youtube.com/watch?v=x'), isTrue);
    expect(Deno.neededFor('https://youtu.be/x'), isTrue);
    expect(Deno.neededFor('https://music.youtube.com/x'), isTrue);
    expect(Deno.neededFor('https://vimeo.com/1'), isFalse);
  });

  test('site names drop www.', () {
    expect(siteOf('https://www.youtube.com/watch?v=x'), 'youtube.com');
    expect(siteOf('https://vimeo.com/1'), 'vimeo.com');
  });

  test('the log keeps the newest first', () {
    final d = Directory.systemTemp.createTempSync('netlog');
    final log = NetLog(d)
      ..add('read', 'a.com', 'one')
      ..add('download', 'b.com', 'two');
    final r = log.recent();
    expect(r.first['s'], 'b.com');
    expect(r.length, 2);
    d.deleteSync(recursive: true);
  });
}
