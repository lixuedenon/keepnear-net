// lib/p2p.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'net_log.dart';

/// Reaching a PC in another home directly, with no port open in either
/// router (1.5.0): keepnear-p2p.exe next to this program does it (Iroh, see
/// p2p/). Started when first needed; this passes Keepnear's orders on.
class P2p {
  P2p(this.home, this.log);

  final Directory home;
  final NetLog log;

  Process? _p;
  Future<Process>? _starting;
  int _next = 1;
  final Map<int, Completer<Map<String, Object?>>> _calls = {};

  /// Keepnear's entry when others may come in; told again to a new run.
  int? _to;

  /// Its door on 127.0.0.1 and the key for it.
  (int, String)? _door;

  /// Tests only: another program file.
  File? exeForTest;

  File get exe => exeForTest ?? File('${home.path}${Platform.pathSeparator}keepnear-p2p.exe');

  Future<Process> _process() => _starting ??= () async {
    final p = await Process.start(exe.path, const []);
    _p = p;
    unawaited(p.stdin.done.catchError((Object _) {}));
    p.stdout.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((line) {
      Map<String, Object?> m;
      try {
        m = (jsonDecode(line) as Map).cast<String, Object?>();
      } catch (_) {
        return;
      }
      if (m['ev'] == 'net') return log.add('${m['k']}', '${m['s']}', '${m['w']}');
      final c = _calls.remove((m['id'] as num?)?.toInt() ?? -1);
      if (c != null && !c.isCompleted) c.complete(m);
    });
    // For Keepnear's log.
    p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(stderr.write);
    unawaited(p.exitCode.then((code) {
      if (!identical(_p, p)) return;
      _p = null;
      _starting = null;
      _door = null;
      for (final c in _calls.values) {
        if (!c.isCompleted) c.complete({'ok': false, 'error': 'keepnear-p2p ended ($code)'});
      }
      _calls.clear();
    }));
    return p;
  }().onError((Object e, StackTrace s) {
    _starting = null;
    return Future.error(e, s);
  });

  Future<Map<String, Object?>> _call(String op, [Map<String, Object?> args = const {}]) async {
    final p = await _process();
    final id = _next++;
    final c = _calls[id] = Completer();
    p.stdin.writeln(jsonEncode({'id': id, 'op': op, ...args}));
    final r = await c.future.timeout(const Duration(seconds: 40), onTimeout: () {
      _calls.remove(id);
      return {'ok': false, 'error': 'no answer'};
    });
    if (r['ok'] != true) throw StateError('${r['error']}');
    return r;
  }

  /// [to]: others may come in, handed to Keepnear there; null: as it was.
  Future<Map<String, Object?>> start([int? to]) async {
    if (to != null) _to = to;
    final r = await _call('start', {'to': ?_to});
    _door = ((r['port'] as num).toInt(), '${r['key']}');
    return {'me': r['me'], 'online': r['online']};
  }

  /// Nobody may come in any more.
  Future<void> closeIn() async {
    _to = null;
    if (_p != null) await _call('stop');
  }

  /// A direct connection to [peer] stands (made now if there was none).
  Future<Map<String, Object?>> connect(String peer) async {
    if (_door == null) await start();
    final r = await _call('connect', {'peer': peer});
    return {'address': r['address'], 'ms': r['ms']};
  }

  /// This PC's network changed (1.5.2): looked at anew, so others can
  /// reach it directly there. Nothing to do when it does not run.
  Future<void> network() async {
    if (_p != null) await _call('network', {'anew': true});
  }

  Future<void> ban(String address, int minutes) async {
    if (_p != null) await _call('ban', {'address': address, 'minutes': minutes});
  }

  /// One of Keepnear's devices came from [address]: it passes the brake.
  Future<void> good(String address) async {
    if (_p != null) await _call('good', {'address': address});
  }

  /// Many wrong tries: for a while only known addresses, few new ones.
  Future<void> brake(int minutes) async {
    if (_p != null) await _call('brake', {'minutes': minutes});
  }

  /// One connection to [peer] (after [connect]).
  Future<Socket> open(String peer) async {
    if (_door == null) await start();
    final (port, key) = _door!;
    final s = await Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(seconds: 3));
    s.add(ascii.encode('KNP2P $key $peer\n'));
    return s;
  }

  /// Ends it and waits: its file may be replaced next.
  Future<void> stop() async {
    final p = _p;
    if (p == null) return;
    try {
      await p.stdin.close();
    } catch (_) {}
    try {
      await p.exitCode.timeout(const Duration(milliseconds: 1500));
    } catch (_) {
      p.kill();
      try {
        await p.exitCode.timeout(const Duration(seconds: 1));
      } catch (_) {}
    }
  }
}
