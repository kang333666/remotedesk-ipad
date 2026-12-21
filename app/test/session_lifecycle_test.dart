import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_viewer/bridge/rustdesk_bridge.dart';
import 'package:remotedesk_viewer/core/peer_store.dart';
import 'package:remotedesk_viewer/session/remote_session_controller.dart';
import 'package:remotedesk_viewer/ui/remote_session_screen.dart';
import 'package:uuid/uuid.dart';

class _LiveSessionTestStore extends RemoteDeskAppStore {
  final RustDeskNativeBridge mockBridge;
  _LiveSessionTestStore(this.mockBridge);

  @override
  RustDeskNativeBridge get bridge => mockBridge;

  @override
  Future<void> syncAllEngineOptions() async {}

  @override
  Future<SavedComputer> upsertComputer({
    required String id,
    required String password,
    String? name,
    String? lanIp,
    String? serverHost,
    String? serverRelay,
    String? serverKey,
  }) async =>
      SavedComputer(id: id, password: password, name: name ?? id, lastConnectedMs: 0);
}

class _LiveDesktopSessionBridge implements RustDeskNativeBridge {
  final sessions = <UuidValue, StreamController<RdUiEvent>>{};
  final closedSessions = <UuidValue>[];
  UuidValue? mainSessionId;
  Completer<void>? closeGate;

  @override
  String mainGetOptionSync(String key) =>
      key == 'custom-rendezvous-server' ? '198.51.100.10' : '';

  @override
  Future<void> mainSetOption(String key, String value) async {}

  @override
  String mainSupportedHwdecodingsSync() => '{"h264":true,"h265":true}';

  @override
  String sessionAddSync({
    required UuidValue sessionId,
    required String peerId,
    required String password,
    bool isFileTransfer = false,
    bool forceRelay = false,
  }) {
    if (!isFileTransfer) {
      mainSessionId = sessionId;
    }
    sessions[sessionId] = StreamController<RdUiEvent>.broadcast();
    return '';
  }

  @override
  Stream<RdUiEvent> sessionStart(UuidValue sessionId, String peerId) =>
      sessions[sessionId]!.stream;

  @override
  Future<void> sessionPeerOption(UuidValue sessionId, String name, String value) async {}

  @override
  Future<void> sessionSetSize(UuidValue sessionId, int display, int width, int height) async {}

  @override
  bool sessionGetToggleOptionSync(UuidValue sessionId, String name) => false;

  @override
  Future<void> sessionToggleOption(UuidValue sessionId, String name) async {}

  @override
  Future<void> sessionChangePreferCodec(UuidValue sessionId) async {}

  @override
  Future<void> sessionSetImageQuality(UuidValue sessionId, String value) async {}

  @override
  Future<void> sessionSetCustomImageQuality(UuidValue sessionId, int bps) async {}

  @override
  Future<void> sessionSetCustomFps(UuidValue sessionId, int fps) async {}

  @override
  Future<void> sessionRefresh(UuidValue sessionId, int display) async {}

  @override
  Future<void> sessionSendMouse(UuidValue sessionId, Map<String, String> msg) async {}

  @override
  int sessionGetRgbaSize(UuidValue sessionId, int display) => 1024;

  @override
  void sessionNextRgba(UuidValue sessionId, int display) {}

  @override
  Future<void> sessionClose(UuidValue sessionId) async {
    closedSessions.add(sessionId);
    if (sessionId == mainSessionId && closeGate != null) {
      await closeGate!.future;
    }
  }

  void emitConnectedGpuFrame() {
    final sid = mainSessionId!;
    sessions[sid]!.add(const RdEventRgba(0));
  }

  Future<void> disposeStreams() async {
    for (final s in sessions.values) {
      await s.close();
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FileSessionBridge implements RustDeskNativeBridge {
  final fileSessions = <UuidValue, StreamController<RdUiEvent>>{};
  final activeFiles = <UuidValue>{};
  final closedFiles = <UuidValue>[];
  final directoryReads = <UuidValue>[];
  final cancellationStarted = Completer<void>();
  Completer<void>? cancellationGate;

  @override
  String mainGetOptionSync(String key) => '';

  @override
  String sessionAddSync({
    required UuidValue sessionId,
    required String peerId,
    required String password,
    bool isFileTransfer = false,
    bool forceRelay = false,
  }) {
    if (isFileTransfer) {
      activeFiles.add(sessionId);
      fileSessions[sessionId] = StreamController<RdUiEvent>(onCancel: () async {
        if (!cancellationStarted.isCompleted) cancellationStarted.complete();
        await cancellationGate?.future;
      });
    }
    return '';
  }

  @override
  Stream<RdUiEvent> sessionStart(UuidValue sessionId, String peerId) =>
      fileSessions[sessionId]!.stream;

  @override
  Future<void> sessionClose(UuidValue sessionId) async {
    if (activeFiles.remove(sessionId)) closedFiles.add(sessionId);
  }

  @override
  Future<void> sessionReadRemoteDir(UuidValue sessionId, String path, {bool includeHidden = false}) async {
    directoryReads.add(sessionId);
  }

  void reportReady(UuidValue id) {
    fileSessions[id]!.add(const RdEventJson('{"name":"peer_info"}'));
  }

  void closeStreams() {
    for (final events in fileSessions.values) {
      unawaited(events.close());
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('concurrent folder requests share one file connection', (tester) async {
    final bridge = _FileSessionBridge();
    final controller = RemoteSessionController(
      bridge: bridge, peerId: '123456789', password: '', trackpadSensitivity: 1,
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (_) async => null);
    try {
      final first = controller.openRemoteFolder('C:\\');
      final second = controller.openRemoteFolder('D:\\');
      await tester.pump();
      expect(bridge.fileSessions.length, 1);
      bridge.reportReady(bridge.fileSessions.keys.single);
      await tester.pump();
      await Future.wait([first, second]);
      expect(bridge.directoryReads.length, 2);
      await controller.disconnect();
      expect(bridge.activeFiles, isEmpty);
      expect(bridge.closedFiles, bridge.fileSessions.keys.toList());
    } finally {
      await controller.disconnect();
      controller.dispose();
      bridge.closeStreams();
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
    }
  });

  testWidgets('disconnect closes a file connection awaiting its handshake', (tester) async {
    final bridge = _FileSessionBridge();
    final controller = RemoteSessionController(
      bridge: bridge, peerId: '123456789', password: '', trackpadSensitivity: 1,
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (_) async => null);
    try {
      final opening = controller.openRemoteFolder('C:\\');
      await tester.pump();
      expect(bridge.activeFiles.length, 1);
      await controller.disconnect();
      await opening;
      expect(bridge.activeFiles, isEmpty);
      expect(bridge.closedFiles, bridge.fileSessions.keys.toList());
      expect(bridge.directoryReads, isEmpty);
    } finally {
      await controller.disconnect();
      controller.dispose();
      bridge.closeStreams();
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
    }
  });

  testWidgets('disconnect cancels a replacement waiting for the old subscription', (tester) async {
    final bridge = _FileSessionBridge();
    final controller = RemoteSessionController(
      bridge: bridge, peerId: '123456789', password: '', trackpadSensitivity: 1,
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (_) async => null);
    try {
      final opening = controller.openRemoteFolder('C:\\');
      await tester.pump();
      final original = bridge.fileSessions.keys.single;
      bridge.reportReady(original);
      await tester.pump();
      await opening;
      bridge.fileSessions[original]!.add(const RdEventJson('close'));
      await tester.pump();
      bridge.cancellationGate = Completer<void>();
      final replacement = controller.openRemoteFolder('D:\\');
      await tester.pump();
      expect(bridge.cancellationStarted.isCompleted, isTrue);
      var disconnected = false;
      final closing = controller.disconnect().then((_) => disconnected = true);
      await tester.pump();
      expect(disconnected, isFalse);
      bridge.cancellationGate!.complete();
      await tester.pump();
      await Future.wait([replacement, closing]);
      expect(bridge.fileSessions.length, 1);
      expect(bridge.activeFiles, isEmpty);
      expect(bridge.closedFiles, [original]);
    } finally {
      if (bridge.cancellationGate?.isCompleted == false) bridge.cancellationGate!.complete();
      await controller.disconnect();
      controller.dispose();
      bridge.closeStreams();
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
    }
  });

  testWidgets(
      'double-tapping 断开 + concurrent back pop while disconnect is in-flight never pops root HomeScreen',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final bridge = _LiveDesktopSessionBridge()..closeGate = Completer<void>();
    final store = _LiveSessionTestStore(bridge);
    final messenger = tester.binding.defaultBinaryMessenger;
    var textureStillMountedAtDispose = false;
    var sawDisposeVideoSurface = false;

    messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (call) async {
      if (call.method == 'createVideoSurface') {
        return <String, Object>{'textureId': 77, 'windowPtr': 0x1000};
      }
      if (call.method == 'disposeVideoSurface') {
        sawDisposeVideoSurface = true;
        textureStillMountedAtDispose = find.byType(Texture).evaluate().isNotEmpty;
        return true;
      }
      return true;
    });

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (rootCtx) => Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('HOME_ROOT_MARKER'),
                    ElevatedButton(
                      onPressed: () {
                        Navigator.of(rootCtx).push(
                          MaterialPageRoute(
                            builder: (_) => RemoteSessionScreen(
                              store: store,
                              peerId: '160102674',
                              initialPassword: '',
                              peerTitle: '测试电脑',
                            ),
                          ),
                        );
                      },
                      child: const Text('OPEN_SESSION'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_SESSION'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(RemoteSessionScreen), findsOneWidget);

      final dynamic sessionState = tester.state(find.byType(RemoteSessionScreen));
      sessionState.ctl.videoTextureId = 77;
      bridge.emitConnectedGpuFrame();
      await tester.pump();
      expect(find.byType(Texture), findsOneWidget);

      // User taps 断开 repeatedly while sessionClose is still in-flight, and also triggers back!
      final disconnectBtn = find.byIcon(Icons.power_settings_new_rounded);
      expect(disconnectBtn, findsOneWidget);
      await tester.tap(disconnectBtn);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(disconnectBtn, warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 16));

      // Release native sessionClose gate and finish route pop animation
      bridge.closeGate!.complete();
      await tester.pumpAndSettle();

      // Root HomeScreen MUST still be mounted (never popped into a black empty Navigator!),
      // and Texture must have been detached BEFORE disposeVideoSurface ran!
      expect(find.byType(RemoteSessionScreen), findsNothing);
      expect(find.text('HOME_ROOT_MARKER'), findsOneWidget);
      expect(sawDisposeVideoSurface, isTrue);
      expect(textureStillMountedAtDispose, isFalse);
    } finally {
      if (bridge.closeGate?.isCompleted == false) {
        bridge.closeGate!.complete();
      }
      await bridge.disposeStreams();
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
    }
  });

  testWidgets(
      'disconnecting when a session bottom sheet is open pops both sheet and session without popping root HomeScreen',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final bridge = _LiveDesktopSessionBridge();
    final store = _LiveSessionTestStore(bridge);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (call) async {
      if (call.method == 'createVideoSurface') {
        return <String, Object>{'textureId': 88, 'windowPtr': 0x2000};
      }
      return true;
    });

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (rootCtx) => Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('HOME_ROOT_MARKER'),
                    ElevatedButton(
                      onPressed: () {
                        Navigator.of(rootCtx).push(
                          MaterialPageRoute(
                            builder: (_) => RemoteSessionScreen(
                              store: store,
                              peerId: '160102674',
                              initialPassword: '',
                              peerTitle: '测试电脑',
                            ),
                          ),
                        );
                      },
                      child: const Text('OPEN_SESSION'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_SESSION'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      bridge.emitConnectedGpuFrame();
      await tester.pump();

      // Open 设置 modal bottom sheet on top of RemoteSessionScreen
      await tester.tap(find.text('设置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('发送 Ctrl+Alt+Del'), findsOneWidget);

      // Force-close arrives (e.g. kicked or pairing code refreshed) while bottom sheet is open
      final dynamic state = tester.state(find.byType(RemoteSessionScreen));
      state.ctl.onSessionForceClosed?.call('配对码已更换');
      await tester.pumpAndSettle();

      // Both bottom sheet AND RemoteSessionScreen must be closed, while root HomeScreen stays intact!
      expect(find.text('发送 Ctrl+Alt+Del'), findsNothing);
      expect(find.byType(RemoteSessionScreen), findsNothing);
      expect(find.text('HOME_ROOT_MARKER'), findsOneWidget);
    } finally {
      await bridge.disposeStreams();
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
    }
  });

  testWidgets(
      'v5.0.1 automatic fallback unbinds physical VPN bypass and retries via system route when campus Wi-Fi blocks direct port',
      (tester) async {
    final bridge = _LiveDesktopSessionBridge();
    final messenger = tester.binding.defaultBinaryMessenger;
    var setVpnBypassCalls = 0;
    var lastBypassAllowed = true;
    var refreshedAuthHosts = <String>[];

    messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (call) async {
      if (call.method == 'prepareDirectNetwork') {
        return <String, Object>{
          'vpnActive': true,
          'boundPhysical': true,
          'hasInternet': true,
        };
      }
      if (call.method == 'setVpnBypassAllowed') {
        setVpnBypassCalls++;
        lastBypassAllowed = call.arguments == true;
        return <String, Object>{
          'vpnActive': true,
          'boundPhysical': false,
          'hasInternet': true,
        };
      }
      return true;
    });

    final ctl = RemoteSessionController(
      bridge: bridge,
      peerId: '160102674',
      password: '',
      trackpadSensitivity: 1.0,
      refreshNodeAuthorization: (host) async {
        refreshedAuthHosts.add(host);
        return true;
      },
    );

    try {
      await ctl.start();
      await tester.pump();
      final firstSid = bridge.mainSessionId!;
      expect(ctl.vpnBypassActive, isTrue);

      // Simulate campus firewall blocking physical port 21116 while VPN tunnel is active
      bridge.sessions[firstSid]!.add(const RdEventJson(
        '{"name":"msgbox","type":"error","title":"Connection Error","text":"Failed to connect to rendezvous server"}',
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(setVpnBypassCalls, 1);
      expect(lastBypassAllowed, isFalse);
      expect(ctl.vpnBypassActive, isFalse);
      expect(ctl.errorText, isEmpty);
      expect(refreshedAuthHosts, contains('198.51.100.10'));
      expect(bridge.mainSessionId, isNot(equals(firstSid)));

      // Second session succeeds over system/VPN route!
      bridge.emitConnectedGpuFrame();
      await tester.pump();
      expect(ctl.connected, isTrue);
      expect(ctl.errorText, isEmpty);
    } finally {
      await ctl.disconnect();
      ctl.dispose();
      await bridge.disposeStreams();
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
    }
  });
}
