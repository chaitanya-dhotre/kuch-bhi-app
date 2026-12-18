import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Codes from libkb_signal (signal-protocol.md §1).
abstract final class KbCode {
  static const badInput = -1;
  static const untrustedIdentity = -2;
  static const duplicate = -3;
  static const invalidPrekey = -4;
  static const noSession = -5;
  static const noSenderKey = -6;
  static const badSignature = -7;
  static const invalidMessage = -8;
  static const panic = -99;
}

/// A libkb_signal call returned a non-zero code. Carries no key material.
class KbCryptoException implements Exception {
  const KbCryptoException(this.call, this.code);
  final String call;
  final int code;

  @override
  String toString() => 'KbCryptoException(kb_$call: $code)';
}

/// Packs a run of fields: each a 4-byte little-endian length, then the bytes.
class KbFields {
  final _b = BytesBuilder(copy: false);

  static Uint8List _len(int n) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, n, Endian.little);

  KbFields bytes(List<int> f) {
    _b
      ..add(_len(f.length))
      ..add(f);
    return this;
  }

  KbFields str(String s) => bytes(utf8.encode(s));

  KbFields u32(int v) => bytes(_len(v));

  KbFields u64(int v) =>
      bytes(Uint8List(8)..buffer.asByteData().setUint64(0, v, Endian.little));

  KbFields byte(int v) => bytes([v]);

  /// A zero-length field when absent.
  KbFields opt(List<int>? f) => bytes(f ?? const []);

  /// A list: one field holding a count, then that many fields.
  KbFields list(Iterable<List<int>> items) {
    final l = items.toList();
    final inner = BytesBuilder(copy: false)..add(_len(l.length));
    for (final i in l) {
      inner
        ..add(_len(i.length))
        ..add(i);
    }
    return bytes(inner.takeBytes());
  }

  Uint8List take() => _b.takeBytes();

  /// Splits a run of fields.
  static List<Uint8List> split(Uint8List b) {
    final out = <Uint8List>[];
    final d = ByteData.sublistView(b);
    var i = 0;
    while (i < b.length) {
      final n = d.getUint32(i, Endian.little);
      out.add(Uint8List.sublistView(b, i + 4, i + 4 + n));
      i += 4 + n;
    }
    return out;
  }

  /// The fields of a list field.
  static List<Uint8List> splitList(Uint8List b) {
    final out = split(Uint8List.sublistView(b, 4));
    assert(out.length == ByteData.sublistView(b).getUint32(0, Endian.little));
    return out;
  }

  static int readU32(Uint8List f) =>
      ByteData.sublistView(f).getUint32(0, Endian.little);
}

typedef _CallC =
    Int32 Function(
      Pointer<Uint8>,
      Size,
      Pointer<Pointer<Uint8>>,
      Pointer<Size>,
    );
typedef _Call =
    int Function(Pointer<Uint8>, int, Pointer<Pointer<Uint8>>, Pointer<Size>);

/// The raw `kb_` calls over dart:ffi: fields in, fields out.
class KbSignalBindings {
  KbSignalBindings(this._lib)
    : _free = _lib
          .lookupFunction<
            Void Function(Pointer<Uint8>, Size),
            void Function(Pointer<Uint8>, int)
          >('kb_free');

  /// The library: bundled on Android; the host build in tests
  /// (`KB_SIGNAL_LIB`, default `build/native/libkb_signal.so`).
  factory KbSignalBindings.open() => KbSignalBindings(
    DynamicLibrary.open(
      Platform.isAndroid ? 'libkb_signal.so' : hostLibraryPath,
    ),
  );

  static String get hostLibraryPath =>
      Platform.environment['KB_SIGNAL_LIB'] ?? 'build/native/libkb_signal.so';

  final DynamicLibrary _lib;
  final void Function(Pointer<Uint8>, int) _free;
  final _calls = <String, _Call>{};

  /// Runs `kb_<name>` on [input]; throws [KbCryptoException] on a non-zero code.
  List<Uint8List> call(String name, KbFields input) {
    final fn = _calls[name] ??= _lib.lookupFunction<_CallC, _Call>('kb_$name');
    final bytes = input.take();
    final inp = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      inp.asTypedList(bytes.length).setAll(0, bytes);
      final code = fn(inp, bytes.length, out, outLen);
      if (code != 0) throw KbCryptoException(name, code);
      final n = outLen.value;
      final copy = Uint8List.fromList(out.value.asTypedList(n));
      _free(out.value, n);
      return KbFields.split(copy);
    } finally {
      // The input may hold keys: zero it before handing it back.
      inp.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      calloc
        ..free(inp)
        ..free(out)
        ..free(outLen);
    }
  }
}
