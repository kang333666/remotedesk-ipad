import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class LanDirectEndpoint {
  final String host;
  final int port;

  const LanDirectEndpoint({required this.host, required this.port});

  String get dialTarget {
    final cleanHost = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    return port == 21118 ? cleanHost : '$cleanHost:$port';
  }
}

/// Zero-knowledge authenticator & stream opener matching Python `seal_lan_hint` / `open_lan_hint`.
class LanHintCipher {
  static LanDirectEndpoint? open({
    required String blob,
    required String peerId,
    required String password,
  }) {
    final pid = peerId.trim();
    final pw = password.trim();
    final parts = blob.trim().split('.');
    if (parts.length != 4 || parts[0] != 'v1' || pid.isEmpty || pw.isEmpty) {
      return null;
    }

    final nHex = parts[1];
    final cHex = parts[2];
    final tagHex = parts[3].toLowerCase();
    if (nHex.length != 16 || cHex.isEmpty || cHex.length > 64 || tagHex.length != 32) {
      return null;
    }

    final keyBytes = utf8.encode(pw);
    final hmac = Hmac(sha256, keyBytes);
    final expectedTag = hmac
        .convert(utf8.encode('rd-lan-mac|$pid|$nHex|$cHex'))
        .toString()
        .substring(0, 32)
        .toLowerCase();
    if (!_constantTimeEquals(expectedTag, tagHex)) {
      return null;
    }

    final cipher = _hexToBytes(cHex);
    if (cipher == null || cipher.isEmpty) {
      return null;
    }

    final stream = hmac.convert(utf8.encode('rd-lan-stream|$pid|$nHex')).bytes;
    if (stream.length < cipher.length) {
      return null;
    }

    final plainBytes = Uint8List(cipher.length);
    for (var i = 0; i < cipher.length; i++) {
      plainBytes[i] = cipher[i] ^ stream[i];
    }

    try {
      final decoded = utf8.decode(plainBytes).trim();
      final idx = decoded.lastIndexOf(':');
      if (idx <= 0) return null;
      final host = decoded.substring(0, idx).trim();
      final port = int.tryParse(decoded.substring(idx + 1).trim());
      if (host.isEmpty || port == null || port <= 0 || port > 65535) return null;
      return LanDirectEndpoint(host: host, port: port);
    } catch (_) {
      return null;
    }
  }

  static Uint8List? _hexToBytes(String hex) {
    if (hex.length.isOdd) return null;
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final byteVal = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (byteVal == null) return null;
      out[i] = byteVal;
    }
    return out;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}
