import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_viewer/bridge/rustdesk_bridge.dart';
import 'package:remotedesk_viewer/session/remote_session_controller.dart';
import 'package:uuid/uuid.dart';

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
}
