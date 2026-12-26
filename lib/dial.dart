// lib/dial.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'join.dart';
import 'p2p.dart';

/// Connections out to another home (1.4.0): Keepnear itself never goes
/// online, so when it talks to a PC paired from afar, it connects to this
/// helper on 127.0.0.1 and writes one line first:
///
///     KNOUT <key> p2p:<peer>\n
///
/// The helper has a direct connection opened to it (p2p.dart; since 1.6.0
/// nothing else can be dialled) and passes everything on both ways — Keepnear's
/// own end-to-end TLS, which this program never reads. [key] (random per
/// run, given to Keepnear only) keeps other programs on this PC from using
/// it to go online.
class Dialer {
  Dialer(this.p2p);

  final P2p p2p;
  ServerSocket? _server;
  late final String key = base64Url.encode(List<int>.generate(18, (_) => Random.secure().nextInt(256))).replaceAll('=', '');

  int? get port => _server?.port;

  Future<Map<String, Object?>> start() async {
    if (_server == null) {
      final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      srv.listen(_accept, onError: (Object _) {});
      _server = srv;
    }
    return {'port': _server!.port, 'key': key};
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
  }

  void _accept(Socket s) {
    final head = <int>[];
    var decided = false;
    late final StreamSubscription<Uint8List> sub;
    final timer = Timer(const Duration(seconds: 10), () {
      if (decided) return;
      decided = true;
      unawaited(sub.cancel());
      s.destroy();
    });
    sub = s.listen((data) {
      if (decided) return;
      head.addAll(data);
      final nl = head.indexOf(10);
      if (nl < 0) {
        if (head.length > 400) {
          decided = true;
          timer.cancel();
          unawaited(sub.cancel());
          s.destroy();
        }
        return;
      }
      decided = true;
      timer.cancel();
      sub.pause();
      final parts = ascii.decode(head.sublist(0, nl), allowInvalid: true).trim().split(' ');
      final rest = Uint8List.fromList(head.sublist(nl + 1));
      if (parts.length == 3 && parts[0] == 'KNOUT' && parts[1] == key && parts[2].startsWith('p2p:')) {
        unawaited(_pass(s, sub, rest, parts[2].substring(4)));
        return;
      }
      unawaited(sub.cancel());
      s.destroy();
    }, onError: (Object _) => s.destroy(), onDone: () {
      if (!decided) s.destroy();
    });
  }

  Future<void> _pass(Socket s, StreamSubscription<Uint8List> sub, Uint8List first, String peer) async {
    Socket? k;
    try {
      // (keepnear-p2p writes to the network log.)
      k = await p2p.open(peer);
      unawaited(k.done.catchError((Object _) {}));
      if (first.isNotEmpty) k.add(first);
      await joinSockets(s, sub, k);
    } catch (_) {
    } finally {
      k?.destroy();
      s.destroy();
      unawaited(sub.cancel());
    }
  }
}
