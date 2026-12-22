import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'peer_store.dart';

/// Transparent local loopback TCP bridge (`127.0.0.1:21116` & `127.0.0.1:21117` -> active cloud node).
///
/// When a controlled Windows PC runs behind Clash/Mihomo TUN using a legacy `PhysicalRelayBridge`
/// (`v4.0`–`v5.0.0` with `relay-server = '127.0.0.1'`) AND shares the same public NAT IPv4 with
/// this tablet/phone/iPad (e.g. Campus/Enterprise Wi-Fi with AP Client Isolation), upstream `hbbs`
/// treats both devices as same-intranet (`FetchLocalAddr`) and forwards `PunchHoleResponse` carrying
/// `relay_server = "127.0.0.1"`. Without this guard, `librustdesk.so` dials `127.0.0.1:21117` on the
/// mobile device itself and fails with `Failed to connect to relay server`. Forwarding loopback
/// `21116`/`21117` straight to the active cloud server lets both peers pair seamlessly on `hbbr`.
class LoopbackRelayGuard {
  static final LoopbackRelayGuard instance = LoopbackRelayGuard();

  final int localHbbsPort;
  final int localHbbrPort;
  final bool allowLoopbackUpstreamForTest;

  ServerSocket? _hbbsServer;
  ServerSocket? _hbbrServer;
  String _upstreamHost = '';
  int _upstreamHbbsPort = 21116;
  int _upstreamHbbrPort = 21117;
  Future<void>? _bindingFuture;
  final Set<Socket> _activeSockets = <Socket>{};

  LoopbackRelayGuard({
    this.localHbbsPort = 21116,
    this.localHbbrPort = 21117,
    this.allowLoopbackUpstreamForTest = false,
  });

  int get boundHbbsPort => _hbbsServer?.port ?? 0;
  int get boundHbbrPort => _hbbrServer?.port ?? 0;
  String get upstreamHost => _upstreamHost;

  /// Extracts a clean IP/hostname suitable for `Socket.connect` (returns `''` for loopback/empty).
  static String extractUpstreamHost(String rawServer, {bool allowLoopback = false}) {
    final cleaned = RemoteDeskAppStore.normalizeServerHost(rawServer);
    if (cleaned.isEmpty) return '';
    String host;
    if (cleaned.startsWith('[')) {
      final closeIdx = cleaned.indexOf(']');
      if (closeIdx <= 1) return '';
      host = cleaned.substring(1, closeIdx).trim();
    } else {
      final firstColon = cleaned.indexOf(':');
      final lastColon = cleaned.lastIndexOf(':');
      if (firstColon >= 0 && firstColon != lastColon) {
        host = cleaned;
      } else {
        host = firstColon >= 0 ? cleaned.substring(0, firstColon).trim() : cleaned;
      }
    }
    final low = host.toLowerCase();
    if (low.isEmpty || low == '0.0.0.0') return '';
    if (!allowLoopback &&
        (low == '127.0.0.1' || low == 'localhost' || low == '::1')) {
      return '';
    }
    return host;
  }

  Future<void> pointToServer(
    String rawServerHost, {
    int upstreamHbbsPort = 21116,
    int upstreamHbbrPort = 21117,
  }) async {
    final host = extractUpstreamHost(
      rawServerHost,
      allowLoopback: allowLoopbackUpstreamForTest,
    );
    if (host.isEmpty) return;
    _upstreamHost = host;
    _upstreamHbbsPort = upstreamHbbsPort;
    _upstreamHbbrPort = upstreamHbbrPort;
    await (_bindingFuture ??= _ensureBound().whenComplete(() {
      _bindingFuture = null;
    }));
  }

  Future<void> _ensureBound() async {
    if (_hbbrServer == null) {
      try {
        final srv = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          localHbbrPort,
          shared: true,
        );
        _hbbrServer = srv;
        srv.listen(
          (cli) => _handleAccepted(cli, isRelay: true),
          onError: (_) {},
          cancelOnError: false,
        );
      } catch (_) {}
    }
    if (_hbbsServer == null) {
      try {
        final srv = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          localHbbsPort,
          shared: true,
        );
        _hbbsServer = srv;
        srv.listen(
          (cli) => _handleAccepted(cli, isRelay: false),
          onError: (_) {},
          cancelOnError: false,
        );
      } catch (_) {}
    }
  }

  void _handleAccepted(Socket client, {required bool isRelay}) {
    final targetHost = _upstreamHost;
    final targetPort = isRelay ? _upstreamHbbrPort : _upstreamHbbsPort;
    if (targetHost.isEmpty || targetPort <= 0) {
      try {
        client.destroy();
      } catch (_) {}
      return;
    }
    _activeSockets.add(client);
    client.done.then((_) => _activeSockets.remove(client), onError: (_) {
      _activeSockets.remove(client);
    });
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    // Buffer any initial bytes sent before upstream TCP handshake completes!
    final preConnectBuffer = <Uint8List>[];
    Socket? upstream;
    var closed = false;
    StreamSubscription<Uint8List>? clientSub;
    StreamSubscription<Uint8List>? upstreamSub;

    void tearDown() {
      if (closed) return;
      closed = true;
      _activeSockets.remove(client);
      if (upstream != null) {
        _activeSockets.remove(upstream);
      }
      unawaited(clientSub?.cancel());
      unawaited(upstreamSub?.cancel());
      try {
        client.destroy();
      } catch (_) {}
      try {
        upstream?.destroy();
      } catch (_) {}
    }

    clientSub = client.listen(
      (Uint8List chunk) {
        if (closed) return;
        final up = upstream;
        if (up != null) {
          try {
            up.add(chunk);
          } catch (_) {
            tearDown();
          }
        } else {
          if (preConnectBuffer.length < 64) {
            preConnectBuffer.add(Uint8List.fromList(chunk));
          } else {
            tearDown();
          }
        }
      },
      onError: (_) => tearDown(),
      onDone: tearDown,
      cancelOnError: true,
    );

    unawaited(
      Socket.connect(
        targetHost,
        targetPort,
        timeout: const Duration(seconds: 5),
      ).then((Socket connectedUp) {
        if (closed) {
          try {
            connectedUp.destroy();
          } catch (_) {}
          return;
        }
        upstream = connectedUp;
        _activeSockets.add(connectedUp);
        connectedUp.done.then((_) => _activeSockets.remove(connectedUp), onError: (_) {
          _activeSockets.remove(connectedUp);
        });
        try {
          connectedUp.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}
        for (final buffered in preConnectBuffer) {
          try {
            connectedUp.add(buffered);
          } catch (_) {
            tearDown();
            return;
          }
        }
        preConnectBuffer.clear();

        upstreamSub = connectedUp.listen(
          (Uint8List data) {
            if (closed) return;
            try {
              client.add(data);
            } catch (_) {
              tearDown();
            }
          },
          onError: (_) => tearDown(),
          onDone: tearDown,
          cancelOnError: true,
        );
      }, onError: (_) {
        tearDown();
      }),
    );
  }

  void closeActivePipes() {
    final snap = _activeSockets.toList(growable: false);
    _activeSockets.clear();
    for (final s in snap) {
      try {
        s.destroy();
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    closeActivePipes();
    final s1 = _hbbrServer;
    final s2 = _hbbsServer;
    _hbbrServer = null;
    _hbbsServer = null;
    try {
      await s1?.close();
    } catch (_) {}
    try {
      await s2?.close();
    } catch (_) {}
  }
}
