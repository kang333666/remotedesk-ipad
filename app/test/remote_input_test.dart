import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_viewer/bridge/rustdesk_bridge.dart';
import 'package:remotedesk_viewer/core/hardware_input_mapper.dart';
import 'package:remotedesk_viewer/core/remote_input_queue.dart';
import 'package:remotedesk_viewer/session/remote_session_controller.dart';
import 'package:remotedesk_viewer/ui/collapsible_session_toolbar.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

class InputBridge implements RustDeskNativeBridge {
  final events = <String>[];
  Completer<void>? firstCallBarrier;
  bool _first = true;

  Future<void> record(String event) async {
    events.add(event);
    if (_first) {
      _first = false;
      await firstCallBarrier?.future;
    }
  }

  @override
  Future<void> sessionInputKey({required UuidValue sessionId, required String name,
    bool down = true, bool press = true, bool alt = false, bool ctrl = false,
    bool shift = false, bool command = false}) => record('$name:${down ? "down" : "up"}:press=$press:ctrl=$ctrl');

  @override
  Future<void> sessionInputString(UuidValue sessionId, String text) => record('text:$text');

  @override
  Future<void> sessionSendMouse(UuidValue sessionId, Map<String, String> msg) => record('mouse:${msg['type'] ?? 'move'}');

  @override
  Future<void> sessionHandleFlutterKeyEvent({required UuidValue sessionId,
    required String character, required int usbHid, required int lockModes,
    required bool downOrUp}) => record('hid:$usbHid:$downOrUp');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('arrow taps and text cannot overtake a slow native key-down', () async {
    final bridge = InputBridge()..firstCallBarrier = Completer<void>();
    final ctl = RemoteSessionController(bridge: bridge, peerId: 'test', password: '', trackpadSensitivity: 1)
      ..connected = true;
    final left = ctl.tapKey('VK_LEFT');
    final text = ctl.sendText('连续中文');
    final right = ctl.tapKey('VK_RIGHT');
    await Future<void>.delayed(Duration.zero);
    expect(bridge.events, ['VK_LEFT:down:press=false:ctrl=false']);
    bridge.firstCallBarrier!.complete();
    await Future.wait([left, text, right]);
    expect(bridge.events, [
      'VK_LEFT:down:press=false:ctrl=false', 'VK_LEFT:up:press=false:ctrl=false',
      'text:连续中文', 'VK_RIGHT:down:press=false:ctrl=false', 'VK_RIGHT:up:press=false:ctrl=false',
    ]);
  });

  test('four physical arrows use balanced legacy events and release before typing after blur', () async {
    final bridge = InputBridge();
    final ctl = RemoteSessionController(bridge: bridge, peerId: 'test', password: '', trackpadSensitivity: 1)
      ..connected = true;
    for (final keys in [
      (PhysicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowLeft, 'VK_LEFT'),
      (PhysicalKeyboardKey.arrowUp, LogicalKeyboardKey.arrowUp, 'VK_UP'),
      (PhysicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowDown, 'VK_DOWN'),
      (PhysicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowRight, 'VK_RIGHT'),
    ]) {
      ctl.handleHardwareKeyEvent(KeyDownEvent(physicalKey: keys.$1, logicalKey: keys.$2, timeStamp: Duration.zero));
      expect(ctl.isRemoteHardwareKeyPressed(KeyUpEvent(physicalKey: keys.$1, logicalKey: keys.$2, timeStamp: Duration.zero)), isTrue);
      ctl.releaseAllRemoteInputs();
      await ctl.sendText('后续文字');
      expect(bridge.events.sublist(bridge.events.length - 3), [
        '${keys.$3}:down:press=false:ctrl=false', '${keys.$3}:up:press=false:ctrl=false', 'text:后续文字',
      ]);
    }
  });

  test('mouse down/up complete before text input instead of moving the text caret late', () async {
    final bridge = InputBridge()..firstCallBarrier = Completer<void>();
    final ctl = RemoteSessionController(bridge: bridge, peerId: 'test', password: '', trackpadSensitivity: 1);
    ctl.clickAt(const Offset(100, 100));
    final text = ctl.sendText('abc');
    await Future<void>.delayed(Duration.zero);
    expect(bridge.events, ['mouse:move']);
    bridge.firstCallBarrier!.complete();
    await text;
    expect(bridge.events, ['mouse:move', 'mouse:down', 'mouse:up', 'text:abc']);
  });

  test('a native failure cannot prevent subsequent releases', () async {
    final queue = RemoteInputQueue();
    final events = <String>[];
    final failure = queue.enqueue(() async { throw StateError('bridge failure'); });
    final released = queue.enqueue(() async { events.add('up'); });
    await expectLater(failure, throwsStateError);
    await released;
    expect(events, ['up']);
  });

  testWidgets('session toolbar hides the FPS row and retains an explicit restore control', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox(width: 300,
      child: CollapsibleSessionToolbar(child: Text('24帧·H264'))))));
    expect(find.text('24帧·H264'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('hide-session-toolbar')));
    await tester.pump();
    expect(find.text('24帧·H264'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('restore-session-toolbar')));
    await tester.pump();
    expect(find.text('24帧·H264'), findsOneWidget);
  });

  test('palm-rejection suppresses accidental unmoved click during physical typing while allowing moved clicks', () async {
    final bridge = InputBridge();
    final ctl = RemoteSessionController(bridge: bridge, peerId: 'test', password: '', trackpadSensitivity: 1)
      ..connected = true
      ..cursorPosition = const Offset(400, 300);

    ctl.handleHardwareKeyEvent(const KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.keyA,
      logicalKey: LogicalKeyboardKey.keyA,
      character: 'a',
      timeStamp: Duration.zero,
    ));
    // Accidental palm tap right at the old cursor position within 260ms is suppressed:
    ctl.clickAt(const Offset(401, 301));
    await ctl.flushPendingInputs();
    expect(bridge.events.where((e) => e.startsWith('mouse:')), isEmpty);

    // Deliberately moving > 6px away and clicking succeeds immediately:
    ctl.clickAt(const Offset(430, 320));
    await ctl.flushPendingInputs();
    expect(bridge.events.where((e) => e.startsWith('mouse:')).toList(), [
      'mouse:move',
      'mouse:down',
      'mouse:up',
    ]);
  });

  test('isRemoteNavigationKey recognizes all four arrow keys for empty IME dock forwarding', () {
    for (final k in [
      (PhysicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowLeft),
      (PhysicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowRight),
      (PhysicalKeyboardKey.arrowUp, LogicalKeyboardKey.arrowUp),
      (PhysicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowDown),
    ]) {
      expect(
        HardwareInputMapper.isRemoteNavigationKey(
          usbHidUsage: k.$1.usbHidUsage,
          logicalKeyId: k.$2.keyId,
          keyLabel: k.$2.keyLabel,
        ),
        isTrue,
      );
    }
  });
}
