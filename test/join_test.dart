// test/join_test.dart
import 'dart:async';
import 'dart:io';

import 'package:keepnear_net/join.dart';
import 'package:test/test.dart';

Future<(Socket, Socket)> pair() async {
  final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final inner = srv.first;
  final a = await Socket.connect(InternetAddress.loopbackIPv4, srv.port);
  final b = await inner;
  await srv.close();
  return (a, b);
}

Future<void> join(Socket l, Socket r) => joinSockets(l, l.listen(null)..pause(), r);

void main() {
  test('everything arrives both ways', () async {
    final (left, l) = await pair();
    final (r, right) = await pair();
    final joined = join(l, r);
    final got = right.fold<int>(0, (n, d) => n + d.length).then((n) async {
      right.add(List.filled(2 << 20, 9));
      await right.close();
      return n;
    });
    final back = left.fold<int>(0, (n, d) => n + d.length);
    left.add(List.filled(3 << 20, 7));
    await left.close();
    expect(await got, 3 << 20);
    expect(await back, 2 << 20);
    await joined.timeout(const Duration(seconds: 5));
  });

  // Several times: on Windows it went wrong only now and then.
  for (var i = 0; i < 12; i++) {
    test('a broken line ends the waiting side at once ($i)', () async {
      final (left, l) = await pair();
      final (r, right) = await pair();
      final joined = join(l, r);
      unawaited(left.done.then((_) {}, onError: (Object _) {}));
      unawaited(right.done.then((_) {}, onError: (Object _) {}));
      left.add(List.filled(8 << 20, 1)); // More than fits: waits.
      left.listen((_) {}, onError: (Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 200));
      right.destroy();
      await joined.timeout(const Duration(seconds: 3));
      left.destroy();
    });
  }
}
