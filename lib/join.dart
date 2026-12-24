// lib/join.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Passes everything between [a] (its reading already begun: [sub], paused)
/// and [b] both ways until it is over, then closes both.
///
/// A broken connection on one side ends the other at once (1.5.1): on
/// Windows it was sometimes left open, and Keepnear waited two minutes on a
/// dead line. One side finished in order: what still comes the other way
/// gets [grace] of silence.
Future<void> joinSockets(Socket a, StreamSubscription<Uint8List> sub, Socket b, {Duration grace = const Duration(seconds: 10)}) async {
  final over = Completer<void>();
  Timer? quiet;
  var ended = 0;

  void end([Object? _]) {
    if (!over.isCompleted) over.complete();
  }

  void wait() {
    quiet?.cancel();
    quiet = Timer(grace, end);
  }

  Future<void> pass(Stream<List<int>> from, Socket to) async {
    try {
      await to.addStream(from.map((d) {
        if (ended > 0) wait();
        return d;
      }));
      await to.flush();
      ended++;
      unawaited(to.close().then((_) {}, onError: end));
      ended == 2 ? end() : wait();
    } catch (_) {
      end();
    }
  }

  unawaited(a.done.then((_) {}, onError: end));
  unawaited(b.done.then((_) {}, onError: end));
  final up = StreamController<Uint8List>(onPause: sub.pause, onResume: sub.resume);
  unawaited(pass(up.stream, b));
  unawaited(pass(b, a));
  sub
    ..onData(up.add)
    ..onDone(() => unawaited(up.close()))
    ..onError(end)
    ..resume();
  await over.future;
  quiet?.cancel();
  a.destroy();
  b.destroy();
}
