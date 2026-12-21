// lib/outside.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'net_log.dart';

/// Paired phones away from home reaching Keepnear (Keepnear 1.1+): this
/// listens on the port the router passes on and hands each connection to
/// Keepnear on this PC only (127.0.0.1), first saying who it is
/// ("KN <address>\n"); everything after that is Keepnear's own TLS, which
/// this cannot read. Too many new connections from one address, or an
/// address Keepnear reports for wrong tries: stopped for a while.
class Outside {
  Outside(this.log);

  final NetLog log;

  ServerSocket? _server;
  int? ext;
  int? _to;
  String? lanIp;
  String? publicIp;

  /// "ok", "no" (no UPnP router answered), or what went wrong.
  String upnp = 'no';
  _Upnp? _router;
  Timer? _renew;

  final Map<String, List<DateTime>> _recent = {};
  final Map<String, DateTime> _banned = {};
  final Map<String, DateTime> _said = {};
  int _open = 0;

  /// Addresses Keepnear's devices came from (they pass the brake).
  final Map<String, DateTime> _good = {};

  /// The brake (Keepnear saw many failed tries from many addresses): until
  /// then, known addresses pass and new ones only a few a minute.
  DateTime? _brakeUntil;
  final List<DateTime> _newDuringBrake = [];

  void good(String address) {
    _good[address] = DateTime.now();
    if (_good.length > 500) _good.remove(_good.keys.first);
  }

  void brake(Duration d) {
    _brakeUntil = DateTime.now().add(d);
    log.add('brake', '-', '${d.inMinutes} min');
  }

  bool get listening => _server != null;

  /// Listens on [extPort] (all addresses) and passes to 127.0.0.1:[toPort];
  /// asks the router for the port (UPnP), finds the public address.
  Future<Map<String, Object?>> start(int extPort, int toPort) async {
    await stop();
    _to = toPort;
    ext = extPort;
    String? listenError;
    try {
      _server = await ServerSocket.bind(InternetAddress.anyIPv4, extPort);
      _server!.listen(_accept, onError: (Object _) {});
    } catch (e) {
      listenError = '$e';
    }
    // The router: UPnP if it lets us (many, e.g. AT&T's, do not).
    try {
      _router = await _Upnp.find();
      final r = _router;
      if (r == null) {
        upnp = 'no';
      } else {
        lanIp = r.lanIp;
        await r.add(extPort, r.lanIp);
        upnp = 'ok';
        publicIp = await r.externalIp();
        _renew = Timer.periodic(const Duration(minutes: 30), (_) => unawaited(r.add(extPort, r.lanIp).catchError((Object _) {})));
      }
    } catch (e) {
      upnp = '$e'.length > 200 ? '$e'.substring(0, 200) : '$e';
    }
    lanIp ??= await _lanIp();
    publicIp = _public(publicIp) ? publicIp : await stunAddress();
    log.add('outside', publicIp ?? '?', 'port $extPort · upnp $upnp');
    return status(listenError: listenError);
  }

  Map<String, Object?> status({String? listenError}) => {
    'listening': listening,
    'port': ext,
    'public': publicIp,
    'lan': lanIp,
    'upnp': upnp,
    'listenError': ?listenError,
  };

  Future<void> stop() async {
    _renew?.cancel();
    _renew = null;
    final r = _router;
    final p = ext;
    if (r != null && p != null && upnp == 'ok') {
      try {
        await r.remove(p);
      } catch (_) {}
    }
    await _server?.close();
    _server = null;
  }

  void ban(String address, Duration d) {
    _banned[address] = DateTime.now().add(d);
    log.add('ban', address, '${d.inMinutes} min');
  }

  bool _refused(String a) {
    final until = _banned[a];
    if (until != null) {
      if (DateTime.now().isBefore(until)) return true;
      _banned.remove(a);
    }
    final list = _recent[a] ??= [];
    final now = DateTime.now();
    list
      ..removeWhere((t) => now.difference(t) > const Duration(minutes: 1))
      ..add(now);
    if (_recent.length > 2000) _recent.remove(_recent.keys.first);
    // A phone opens a handful; dozens a minute is someone knocking.
    if (list.length > 40) {
      ban(a, const Duration(minutes: 10));
      return true;
    }
    final b = _brakeUntil;
    if (b != null && now.isBefore(b) && !_good.containsKey(a)) {
      _newDuringBrake.removeWhere((t) => now.difference(t) > const Duration(minutes: 1));
      if (_newDuringBrake.length >= 3) return true;
      _newDuringBrake.add(now);
    }
    return _open >= 64;
  }

  void _accept(Socket s) {
    final from = s.remoteAddress.address;
    // The first bytes say what this is (1.3.0): TLS right away (0x16) — a
    // phone for this PC; "KNTO lan-ip:port" + newline — a phone for another
    // PC of this home, passed on inside the home (one router port for all);
    // "KNVIA address" + newline from another PC of this home — such a
    // phone, with its real address.
    final head = <int>[];
    var decided = false;
    late final StreamSubscription<Uint8List> sub;
    final timer = Timer(const Duration(seconds: 10), () {
      if (decided) return;
      decided = true;
      unawaited(sub.cancel());
      s.destroy();
    });
    sub = s.listen(
      (data) {
        if (decided) return;
        head.addAll(data);
        if (head.isEmpty) return;
        if (head.first == 0x16) {
          decided = true;
          timer.cancel();
          sub.pause();
          return _pass(s, sub, from, Uint8List.fromList(head), null);
        }
        final nl = head.indexOf(10);
        if (nl < 0) {
          if (head.length > 120) {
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
        final line = ascii.decode(head.sublist(0, nl), allowInvalid: true).trim();
        final rest = Uint8List.fromList(head.sublist(nl + 1));
        if (line.startsWith('KNTO ')) {
          final to = _homeTarget(line.substring(5).trim());
          if (to == null) {
            log.add('in', from, 'refused: not a PC of this home');
            unawaited(sub.cancel());
            s.destroy();
            return;
          }
          return _pass(s, sub, from, rest, to);
        }
        if (line.startsWith('KNVIA ') && _isLan(from)) {
          final real = line.substring(6).trim();
          if (InternetAddress.tryParse(real) == null) {
            unawaited(sub.cancel());
            s.destroy();
            return;
          }
          return _pass(s, sub, real, rest, null);
        }
        unawaited(sub.cancel());
        s.destroy();
      },
      onError: (Object _) => s.destroy(),
      onDone: () {
        if (!decided) s.destroy();
      },
    );
  }

  /// Passes [s] on: to Keepnear on this PC ([to] null, `KN who` first) or
  /// to another PC of this home ([to], `KNVIA who` first). [first]: bytes
  /// already read. Limits and bans go by [who] (the phone's real address).
  void _pass(Socket s, StreamSubscription<Uint8List> sub, String who, Uint8List first, (String, int)? to) {
    if (_refused(who)) {
      unawaited(sub.cancel());
      s.destroy();
      return;
    }
    final said = _said[who];
    if (said == null || DateTime.now().difference(said) > const Duration(minutes: 10)) {
      _said[who] = DateTime.now();
      log.add('in', who, to == null ? 'connected' : 'for ${to.$1}');
    }
    _open++;
    unawaited(() async {
      Socket? k;
      try {
        k = to == null
            ? await Socket.connect(InternetAddress.loopbackIPv4, _to!, timeout: const Duration(seconds: 5))
            : await Socket.connect(to.$1, to.$2, timeout: const Duration(seconds: 5));
        // Written to below piece by piece: a failed write (the other side
        // already gone) must not end this program.
        unawaited(k.done.catchError((Object _) {}));
        k.add(ascii.encode(to == null ? 'KN $who\n' : 'KNVIA $who\n'));
        if (first.isNotEmpty) k.add(first);
        final keep = k;
        // The phone's side, read on from where the first line ended; paused
        // while the other side is slow to take it.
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
      } catch (_) {
      } finally {
        k?.destroy();
        s.destroy();
        unawaited(sub.cancel());
        _open--;
      }
    }());
  }

  /// "ip:port" of another PC of this home: a private address in this PC's
  /// own home network (same first three numbers), never this PC or the
  /// internet — so this can't be used to reach anywhere else.
  (String, int)? _homeTarget(String spec) {
    final t = homeForTest;
    if (t != null) return t(spec);
    final i = spec.lastIndexOf(':');
    if (i <= 0) return null;
    final ip = InternetAddress.tryParse(spec.substring(0, i));
    final port = int.tryParse(spec.substring(i + 1));
    if (ip == null || ip.type != InternetAddressType.IPv4 || port == null || port < 1024 || port > 65535) return null;
    if (!_isLan(ip.address)) return null;
    final lan = lanIp;
    if (lan == null || ip.address == lan) return null;
    final a = lan.split('.'), b = ip.address.split('.');
    if (a.length != 4 || a[0] != b[0] || a[1] != b[1] || a[2] != b[2]) return null;
    return (ip.address, port);
  }

  /// Tests only: which "ip:port" counts as another PC of this home.
  (String, int)? Function(String spec)? homeForTest;

  /// Tests only: KNVIA also from loopback.
  bool viaFromLoopbackForTest = false;

  bool _isLan(String ip) {
    if (viaFromLoopbackForTest && ip == '127.0.0.1') return true;
    final a = InternetAddress.tryParse(ip);
    if (a == null || a.type != InternetAddressType.IPv4) return false;
    final b = a.rawAddress;
    return b[0] == 10 || (b[0] == 192 && b[1] == 168) || (b[0] == 172 && b[1] >= 16 && b[1] <= 31);
  }

  static bool _public(String? ip) {
    if (ip == null) return false;
    final a = InternetAddress.tryParse(ip);
    if (a == null || a.type != InternetAddressType.IPv4) return false;
    final b = a.rawAddress;
    if (b[0] == 10 || b[0] == 127 || (b[0] == 192 && b[1] == 168) || (b[0] == 172 && b[1] >= 16 && b[1] <= 31)) return false;
    if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false; // the provider's own (CGNAT)
    return true;
  }

  static Future<String?> _lanIp() async {
    try {
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in i.addresses) {
          final b = a.rawAddress;
          if (b[0] == 192 && b[1] == 168 || b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31)) return a.address;
        }
      }
    } catch (_) {}
    return null;
  }

  /// This home's public address as the internet sees it (STUN).
  static Future<String?> stunAddress() async {
    for (final (host, port) in const [('stun.l.google.com', 19302), ('stun.cloudflare.com', 3478)]) {
      RawDatagramSocket? u;
      try {
        final to = (await InternetAddress.lookup(host, type: InternetAddressType.IPv4)).first;
        u = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        final id = List<int>.generate(12, (_) => Random.secure().nextInt(256));
        final rq = Uint8List.fromList([0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42, ...id]);
        final got = Completer<String?>();
        u.listen((e) {
          if (e != RawSocketEvent.read) return;
          final d = u!.receive();
          if (d == null || got.isCompleted) return;
          got.complete(_mapped(d.data));
        });
        for (var i = 0; i < 3 && !got.isCompleted; i++) {
          u.send(rq, to, port);
          await Future.any([got.future, Future<void>.delayed(const Duration(seconds: 1))]);
        }
        final ip = got.isCompleted ? await got.future : null;
        if (ip != null) return ip;
      } catch (_) {
      } finally {
        u?.close();
      }
    }
    return null;
  }

  static String? _mapped(Uint8List m) {
    if (m.length < 20) return null;
    var i = 20;
    while (i + 4 <= m.length) {
      final type = (m[i] << 8) | m[i + 1];
      final len = (m[i + 2] << 8) | m[i + 3];
      final v = i + 4;
      if (v + len > m.length) break;
      if ((type == 0x0020 || type == 0x0001) && len >= 8 && m[v + 1] == 1) {
        final x = type == 0x0020;
        final ip = [
          for (var k = 0; k < 4; k++) m[v + 4 + k] ^ (x ? const [0x21, 0x12, 0xA4, 0x42][k] : 0),
        ];
        return ip.join('.');
      }
      i = v + len + ((4 - len % 4) % 4);
    }
    return null;
  }
}

/// The home router, if it speaks UPnP (IGD): opens / closes a port, says
/// the public address. Only on this network (SSDP and the router's page).
class _Upnp {
  _Upnp(this.control, this.service, this.lanIp);

  final Uri control;
  final String service;
  final String lanIp;

  static Future<_Upnp?> find() async {
    final u = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final found = Completer<(String, String)?>();
    try {
      final msg = ascii.encode(
        'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\n'
        'ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n',
      );
      u.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = u.receive();
        if (d == null || found.isCompleted) return;
        final text = latin1.decode(d.data);
        final m = RegExp(r'^location:\s*(\S+)', caseSensitive: false, multiLine: true).firstMatch(text);
        if (m != null) found.complete((m.group(1)!, d.address.address));
      });
      for (var i = 0; i < 3 && !found.isCompleted; i++) {
        u.send(msg, InternetAddress('239.255.255.250'), 1900);
        await Future.any([found.future, Future<void>.delayed(const Duration(seconds: 1))]);
      }
      if (!found.isCompleted) return null;
      final (loc, routerIp) = (await found.future)!;
      final base = Uri.parse(loc);
      final xml = await _http('GET', base, null, null);
      for (final st in const [
        'urn:schemas-upnp-org:service:WANIPConnection:2',
        'urn:schemas-upnp-org:service:WANIPConnection:1',
        'urn:schemas-upnp-org:service:WANPPPConnection:1',
      ]) {
        final at = xml.indexOf(st);
        if (at < 0) continue;
        final c = RegExp(r'<controlURL>\s*([^<]+?)\s*</controlURL>').firstMatch(xml.substring(at));
        if (c == null) continue;
        final lan = await _lanFor(routerIp);
        if (lan == null) return null;
        return _Upnp(base.resolve(c.group(1)!), st, lan);
      }
      return null;
    } finally {
      u.close();
    }
  }

  /// This PC's address on the router's network.
  static Future<String?> _lanFor(String routerIp) async {
    final r = InternetAddress(routerIp).rawAddress;
    for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final a in i.addresses) {
        final b = a.rawAddress;
        if (b[0] == r[0] && b[1] == r[1] && b[2] == r[2]) return a.address;
      }
    }
    return null;
  }

  Future<void> add(int port, String to) => _soap(
    'AddPortMapping',
    '<NewRemoteHost></NewRemoteHost><NewExternalPort>$port</NewExternalPort>'
        '<NewProtocol>TCP</NewProtocol><NewInternalPort>$port</NewInternalPort><NewInternalClient>$to</NewInternalClient>'
        '<NewEnabled>1</NewEnabled><NewPortMappingDescription>Keepnear</NewPortMappingDescription><NewLeaseDuration>3600</NewLeaseDuration>',
  );

  Future<void> remove(int port) =>
      _soap('DeletePortMapping', '<NewRemoteHost></NewRemoteHost><NewExternalPort>$port</NewExternalPort><NewProtocol>TCP</NewProtocol>');

  Future<String?> externalIp() async {
    final x = await _soap('GetExternalIPAddress', '');
    return RegExp(r'<NewExternalIPAddress>\s*([^<]*?)\s*</NewExternalIPAddress>').firstMatch(x)?.group(1);
  }

  Future<String> _soap(String action, String args) => _http(
    'POST',
    control,
    '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:$action xmlns:u="$service">$args</u:$action></s:Body></s:Envelope>',
    '"$service#$action"',
  );

  static Future<String> _http(String method, Uri uri, String? body, String? soapAction) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final rq = await c.openUrl(method, uri);
      if (body != null) {
        rq.headers.set('Content-Type', 'text/xml; charset="utf-8"');
        if (soapAction != null) rq.headers.set('SOAPAction', soapAction);
        rq.add(utf8.encode(body));
      }
      final rs = await rq.close().timeout(const Duration(seconds: 6));
      final text = await rs.transform(const Utf8Decoder(allowMalformed: true)).join();
      if (rs.statusCode != 200) {
        final err = RegExp(r'<errorDescription>([^<]*)</errorDescription>').firstMatch(text)?.group(1);
        throw HttpException('router: ${err ?? rs.statusCode}');
      }
      return text;
    } finally {
      c.close(force: true);
    }
  }
}
