// p2p/try_library.dart
// Opens the library the way Keepnear on a phone does and meets Iroh's
// servers:  dart run p2p/try_library.dart <library>
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

typedef _Hear = Void Function(Int32, Pointer<Uint8>);

final _malloc = DynamicLibrary.process().lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');

Pointer<Uint8> _bytes(List<int> b) {
  final p = _malloc(b.length + 1);
  p.asTypedList(b.length + 1)
    ..setAll(0, b)
    ..[b.length] = 0;
  return p;
}

String _text(Pointer<Uint8> p) {
  var n = 0;
  while (p[n] != 0) {
    n++;
  }
  return utf8.decode(p.asTypedList(n).toList());
}

Future<void> main(List<String> args) async {
  final lib = DynamicLibrary.open(args.first);
  final free = lib.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('kn_p2p_free');
  final version = lib.lookupFunction<Pointer<Uint8> Function(), Pointer<Uint8> Function()>('kn_p2p_version');
  final open = lib.lookupFunction<Int32 Function(Pointer<Uint8>, Pointer<NativeFunction<_Hear>>),
      int Function(Pointer<Uint8>, Pointer<NativeFunction<_Hear>>)>('kn_p2p_open');
  final send = lib.lookupFunction<Int32 Function(Pointer<Uint8>), int Function(Pointer<Uint8>)>('kn_p2p_send');
  final answer = Completer<Map<String, dynamic>>();
  final hear = NativeCallable<_Hear>.listener((int kind, Pointer<Uint8> p) {
    final t = _text(p);
    free(p);
    if (kind != 0) return;
    final j = jsonDecode(t) as Map<String, dynamic>;
    if (j['id'] == 1) answer.complete(j);
  });
  stdout.writeln('version ${_text(version())}');
  if (open(_bytes(List.generate(32, (i) => i + 1)), hear.nativeFunction) != 0) exit(1);
  if (send(_bytes(utf8.encode('{"id":1,"op":"start"}'))) != 0) exit(1);
  final a = await answer.future.timeout(const Duration(seconds: 30));
  stdout.writeln('ok ${a['ok']}, online ${a['online']}');
  exit(a['ok'] == true && a['online'] == true ? 0 : 1);
}
