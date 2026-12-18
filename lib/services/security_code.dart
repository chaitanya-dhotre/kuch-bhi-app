import 'dart:convert';

import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart';

/// QR payload prefix for a security code (spec D2): the old key only.
/// Accepted until the P4 raise, and only for a friend with no identity key.
const kSecurityCodeQrPrefix = 'kuchbhi-sc0:';

/// Signal P4 (D-7a): identity key + reset key per side.
const kSecurityCodeQrPrefixV1 = 'kuchbhi-sc1:';

/// The key a side's sc1 half is computed over: identity key (33 bytes) ‖
/// reset key (32), as base64, so [fingerprintDigits] runs unchanged. The
/// server's forced_key check (identity_routes.pb.js) uses the same bytes.
String identityCodeKey(String identityKeyB64, String resetKeyB64) =>
    base64.encode([
      ...base64.decode(identityKeyB64),
      ...base64.decode(resetKeyB64),
    ]);

/// sc1's half (author's choice 2026-12-16): the same 5,200 iterated SHA-512
/// rounds as [fingerprintDigits], but each round hashes hex TEXT:
/// h = sha512hex("0000" ‖ hex(key) ‖ userId), then h = sha512hex(h ‖ hex(key)).
/// The server's built-in SHA-512 does this in ~20 ms (the byte form took
/// 75 s in JavaScript), so the route can check forced_key.
String fingerprintDigitsV1(String userId, String codeKeyB64) {
  final k = _hex(base64.decode(codeKeyB64));
  const sha = DartSha512();
  var h = _hex(sha.hashSync(utf8.encode('0000$k$userId')).bytes);
  for (var i = 1; i < 5200; i++) {
    h = _hex(sha.hashSync(utf8.encode('$h$k')).bytes);
  }
  final out = StringBuffer();
  for (var c = 0; c < 6; c++) {
    var n = 0;
    for (var b = 0; b < 5; b++) {
      n = n * 256 + int.parse(h.substring((c * 5 + b) * 2, (c * 5 + b) * 2 + 2), radix: 16);
    }
    out.write((n % 100000).toString().padLeft(5, '0'));
  }
  return out.toString();
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// The sc1 60-digit code: both halves ordered, joined.
String securityCodeV1(String myId, String myKey, String theirId, String theirKey) {
  final a = fingerprintDigitsV1(myId, myKey);
  final b = fingerprintDigitsV1(theirId, theirKey);
  return a.compareTo(b) <= 0 ? '$a$b' : '$b$a';
}

/// [securityCodeV1] off the UI isolate.
Future<String> computeSecurityCodeV1(
  String myId,
  String myKey,
  String theirId,
  String theirKey,
) => compute((List<String> a) => securityCodeV1(a[0], a[1], a[2], a[3]), [
  myId,
  myKey,
  theirId,
  theirKey,
]);

/// The first 12 digits of a side's sc1 half: what the person reads out to
/// the operator in a forced change (§4 forced_key).
String forcedKeyDigits(String userId, String identityKeyB64, String resetKeyB64) =>
    fingerprintDigitsV1(userId, identityCodeKey(identityKeyB64, resetKeyB64))
        .substring(0, 12);

/// 30 digits for one side (key-change-warning spec D1): SHA-512 over
/// `0x0000 ‖ key ‖ utf8(userId)`, then 5199 more rounds over `hash ‖ key`;
/// the first 30 bytes as six 5-byte big-endian chunks, each mod 100000.
String fingerprintDigits(String userId, String publicKeyB64) {
  final key = base64.decode(publicKeyB64);
  const sha = DartSha512();
  var hash = sha.hashSync([0, 0, ...key, ...utf8.encode(userId)]).bytes;
  for (var i = 1; i < 5200; i++) {
    hash = sha.hashSync([...hash, ...key]).bytes;
  }
  final out = StringBuffer();
  for (var c = 0; c < 6; c++) {
    var n = 0;
    for (var b = 0; b < 5; b++) {
      n = n * 256 + hash[c * 5 + b];
    }
    out.write((n % 100000).toString().padLeft(5, '0'));
  }
  return out.toString();
}

/// The 60-digit code both phones show: the two halves ordered, joined.
String securityCode(
  String myId,
  String myKeyB64,
  String theirId,
  String theirKeyB64,
) {
  final a = fingerprintDigits(myId, myKeyB64);
  final b = fingerprintDigits(theirId, theirKeyB64);
  return a.compareTo(b) <= 0 ? '$a$b' : '$b$a';
}

/// [securityCode] off the UI isolate (10,400 hashes).
Future<String> computeSecurityCode(
  String myId,
  String myKeyB64,
  String theirId,
  String theirKeyB64,
) => compute((List<String> a) => securityCode(a[0], a[1], a[2], a[3]), [
  myId,
  myKeyB64,
  theirId,
  theirKeyB64,
]);

/// 12 groups of 5 (D1/D9).
List<String> securityCodeGroups(String code) => [
  for (var i = 0; i + 5 <= code.length; i += 5) code.substring(i, i + 5),
];
