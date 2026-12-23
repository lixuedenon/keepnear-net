// lib/dial.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'net_log.dart';
import 'p2p.dart';

/// Connections out to another home (1.4.0): Keepnear itself never goes
/// online, so when it talks to a PC paired from afar, it connects to this
/// helper on 127.0.0.1 and writes one line first:
///
///     KNOUT <key> <host>:<port>\n
///
/// The helper dials there and passes everything on both ways — Keepnear's
/// own end-to-end TLS, which this program never reads. [key] (random per
/// run, given to Keepnear only) keeps other programs on this PC from using
/// it to go online.
class Dialer {
  Dialer(this.log, [this.p2p]);

  final NetLog log;

  /// For "KNOUT <key> p2p:<peer>" (1.5.0): a PC reached directly.
  final P2p? p2p;
  ServerSocket? _server;
  late final String key = base64Url.encode(List<int>.generate(18, (_) => Random.secure().nextInt(256))).replaceAll('=', '');
  final Map<String, DateTime> _said = {};

  int? get port => _server?.port;

  /// Tests only: this PC may be dialled too.
  bool loopbackForTest = false;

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
      if (parts.length == 3 && parts[0] == 'KNOUT' && parts[1] == key && parts[2].startsWith('p2p:') && p2p != null) {
        unawaited(_pass(s, sub, ('p2p', 0), rest, open: () => p2p!.open(parts[2].substring(4))));
        return;
      }
      final to = parts.length == 3 && parts[0] == 'KNOUT' && parts[1] == key ? _target(parts[2], loopbackForTest) : null;
      if (to == null) {
        unawaited(sub.cancel());
        s.destroy();
        return;
      }
      unawaited(_pass(s, sub, to, rest));
    }, onError: (Object _) => s.destroy(), onDone: () {
      if (!decided) s.destroy();
    });
  }

  /// "host:port" (IPv4, IPv6 in [brackets], or a name); never this PC.
  static (String, int)? _target(String spec, bool loopback) {
    final i = spec.lastIndexOf(':');
    if (i <= 0) return null;
    var host = spec.substring(0, i);
    if (host.startsWith('[') && host.endsWith(']')) host = host.substring(1, host.length - 1);
    final port = int.tryParse(spec.substring(i + 1));
    if (host.isEmpty || port == null || port < 1 || port > 65535) return null;
    final ip = InternetAddress.tryParse(host);
    if (!loopback && (ip != null && ip.isLoopback || host.toLowerCase() == 'localhost')) return null;
    return (host, port);
  }

  Future<void> _pass(Socket s, StreamSubscription<Uint8List> sub, (String, int) to, Uint8List first, {Future<Socket> Function()? open}) async {
    Socket? k;
    try {
      k = open != null ? await open() : await Socket.connect(to.$1, to.$2, timeout: const Duration(seconds: 8));
      unawaited(k.done.catchError((Object _) {}));
      final last = _said[to.$1];
      // (keepnear-p2p writes its own.)
      if (open == null && (last == null || DateTime.now().difference(last) > const Duration(minutes: 10))) {
        _said[to.$1] = DateTime.now();
        log.add('out', to.$1, 'connected');
      }
      if (first.isNotEmpty) k.add(first);
      final keep = k;
      final up = StreamController<Uint8List>(onPause: sub.pause, onResume: sub.resume);
      sub
        ..onData(up.add)
        ..onDone(() => unawaited(up.close()))
        ..onError((Object _) => unawaited(up.close()))
        ..resume();
      await Future.wait([
        keep.addStream(up.stream).then((_) => keep.close()).catchError((Object _) {}),
        keep.cast<List<int>>().pipe(s).catchError((Object _) {}),
      ]);
    } catch (e) {
      final last = _said['!${to.$1}'];
      if (last == null || DateTime.now().difference(last) > const Duration(minutes: 10)) {
        _said['!${to.$1}'] = DateTime.now();
        log.add('out', to.$1, 'failed: ${'$e'.split('\n').first}');
      }
    } finally {
      k?.destroy();
      s.destroy();
      unawaited(sub.cancel());
    }
  }
}
