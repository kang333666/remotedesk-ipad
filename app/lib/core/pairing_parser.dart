import 'dart:convert';

class PairingProfile {
  final String host;
  final String relay;
  final String publicKey;
  final String peerId;
  final String password;
  final String peerName;
  final String lanIp;

  const PairingProfile({
    required this.host,
    required this.relay,
    required this.publicKey,
    this.peerId = '',
    this.password = '',
    this.peerName = '',
    this.lanIp = '',
  });

  bool get hasServerConfig => host.isNotEmpty && publicKey.isNotEmpty;
  bool get hasPeerCredentials => peerId.isNotEmpty;
}

class PairingConfigParser {
  static PairingProfile? parse(String rawInput) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) return null;

    String jsonCandidate = trimmed;
    if (trimmed.startsWith('config=')) {
      jsonCandidate = trimmed.substring('config='.length).trim();
    } else if (trimmed.startsWith('rdpair://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri == null) return null;
      final dataParam = uri.queryParameters['data'] ?? '';
      if (dataParam.isNotEmpty) {
        try {
          jsonCandidate = utf8.decode(base64Url.decode(base64Url.normalize(dataParam)));
        } catch (_) {
          return null;
        }
      } else {
        final host = (uri.queryParameters['host'] ?? '').trim();
        final key = (uri.queryParameters['key'] ?? '').trim();
        if (host.isEmpty || key.isEmpty) return null;
        return PairingProfile(
          host: host,
          relay: (uri.queryParameters['relay'] ?? host).trim(),
          publicKey: key,
          peerId: (uri.queryParameters['id'] ?? '').replaceAll(' ', '').trim(),
          password: (uri.queryParameters['pw'] ?? '').trim(),
          peerName: (uri.queryParameters['name'] ?? '').trim(),
          lanIp: (uri.queryParameters['lan'] ?? '').trim(),
        );
      }
    }

    if (!jsonCandidate.startsWith('{')) return null;

    try {
      final decoded = jsonDecode(jsonCandidate);
      if (decoded is! Map) return null;
      final host = (decoded['host']?.toString() ?? '').trim();
      final key = (decoded['key']?.toString() ?? '').trim();
      if (host.isEmpty || key.isEmpty) return null;
      final relay = (decoded['relay']?.toString() ?? '').trim();
      final peerId = (decoded['id']?.toString() ?? '').replaceAll(' ', '').trim();
      final pw = (decoded['pw']?.toString() ?? decoded['password']?.toString() ?? '').trim();
      final name = (decoded['name']?.toString() ?? '').trim();
      final lanIp = (decoded['lan']?.toString() ?? '').trim();

      return PairingProfile(
        host: host,
        relay: relay.isEmpty ? host : relay,
        publicKey: key,
        peerId: peerId,
        password: pw,
        peerName: name,
        lanIp: lanIp,
      );
    } catch (_) {
      return null;
    }
  }
}
