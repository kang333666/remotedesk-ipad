import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_viewer/bridge/rustdesk_bridge.dart';
import 'package:remotedesk_viewer/core/hardware_input_mapper.dart';
import 'package:remotedesk_viewer/session/remote_session_controller.dart';
import 'package:uuid/uuid.dart';

class RecordingMouseBridge implements RustDeskNativeBridge {
  final messages = <Map<String, String>>[];

  @override
  Future<void> sessionSendMouse(UuidValue sessionId, Map<String, String> msg) async {
    messages.add(Map.of(msg));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late RecordingMouseBridge bridge;
  late RemoteSessionController ctl;

  setUp(() {
    bridge = RecordingMouseBridge();
    ctl = RemoteSessionController(
      bridge: bridge,
      peerId: '123456789',
      password: 'test-password',
      initialInputMode: PointerInputMode.mouse,
      trackpadSensitivity: 1,
    )
      ..connected = true
      ..cursorPosition = const Offset(640, 360);
  });

  tearDown(() => ctl.releaseAllRemoteInputs());

  test('all five captured buttons click at the cursor with empty/stale state', () async {
    const buttonNames = ['left', 'right', 'wheel', 'back', 'forward'];
    for (var i = 0; i < buttonNames.length; i++) {
      final bit = 1 << i;
      ctl.onCapturedPointerEvent(action: 11, buttons: 0, actionButton: bit, dx: 900, dy: 600);
      // A second Android button notification must not cause a double click.
      ctl.onCapturedPointerEvent(action: 11, buttons: bit, actionButton: bit);
      ctl.onCapturedPointerEvent(action: 12, buttons: bit, actionButton: bit, dx: 900, dy: 600);
    }
    await ctl.flushPendingInputs();
    final buttonEvents = bridge.messages.where((m) => m['buttons'] != null).toList();
    await ctl.flushPendingInputs();
    expect(buttonEvents.length, 10);
    for (var i = 0; i < buttonNames.length; i++) {
      await ctl.flushPendingInputs();
    expect(buttonEvents[i * 2], {'type': 'down', 'buttons': buttonNames[i], 'x': '640', 'y': '360'});
      await ctl.flushPendingInputs();
    expect(buttonEvents[i * 2 + 1], {'type': 'up', 'buttons': buttonNames[i], 'x': '640', 'y': '360'});
    }
    await ctl.flushPendingInputs();
    expect(ctl.cursorPosition, const Offset(640, 360));
  });

  test('DOWN plus BUTTON_PRESS and stale final UP form one complete click', () async {
    ctl.onCapturedPointerEvent(action: 0, buttons: 0);
    ctl.onCapturedPointerEvent(action: 11, buttons: 1, actionButton: 1);
    ctl.onCapturedPointerEvent(action: 1, buttons: 1);
    ctl.onCapturedPointerEvent(action: 12, buttons: 0, actionButton: 1);
    await ctl.flushPendingInputs();
    expect(bridge.messages.where((m) => m['buttons'] != null).map((m) => m['type']), ['down', 'up']);
  });

  test('multi-button drag survives empty state on secondary press and release', () async {
    ctl.onCapturedPointerEvent(action: 0, buttons: 1);
    ctl.onCapturedPointerEvent(action: 11, buttons: 0, actionButton: 2);
    ctl.onCapturedPointerEvent(action: 12, buttons: 0, actionButton: 2);
    ctl.onCapturedPointerEvent(action: 2, buttons: 1, dx: 12, dy: -4);
    ctl.onCapturedPointerEvent(action: 1, buttons: 0);
    await ctl.flushPendingInputs();
    expect(ctl.cursorPosition, const Offset(652, 356));
    await ctl.flushPendingInputs();
    expect(bridge.messages.where((m) => m['buttons'] != null).map((m) => '${m['type']}:${m['buttons']}'),
        ['down:left', 'down:right', 'up:right', 'up:left']);
  });

  test('vertical horizontal and fractional wheel events retain cursor position', () async {
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, vscroll: -1, dx: 800, dy: 600);
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, vscroll: 1);
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, hscroll: 1);
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, hscroll: -1);
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, vscroll: 0.5);
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, vscroll: 0.5);
    await ctl.flushPendingInputs();
    expect(bridge.messages.where((m) => m['type'] == 'wheel').toList(), [
      {'type': 'wheel', 'x': '0', 'y': '-1'},
      {'type': 'wheel', 'x': '0', 'y': '1'},
      {'type': 'wheel', 'x': '1', 'y': '0'},
      {'type': 'wheel', 'x': '-1', 'y': '0'},
      {'type': 'wheel', 'x': '0', 'y': '1'},
    ]);
    await ctl.flushPendingInputs();
    expect(ctl.cursorPosition, const Offset(640, 360));
  });

  test('cancel releases held buttons and paused capture ignores late native events', () async {
    ctl.onCapturedPointerEvent(action: 11, buttons: 2, actionButton: 2);
    ctl.onCapturedPointerEvent(action: 3, buttons: 0);
    await ctl.flushPendingInputs();
    expect(bridge.messages.where((m) => m['buttons'] != null).map((m) => m['type']), ['down', 'up']);
    bridge.messages.clear();
    ctl.pointerCapturePausedForUi = true;
    ctl.onCapturedPointerEvent(action: 11, buttons: 1, actionButton: 1);
    ctl.onCapturedPointerEvent(action: 8, buttons: 0, vscroll: 1);
    await ctl.flushPendingInputs();
    expect(bridge.messages, isEmpty);
  });

  testWidgets('hover delivery resumes after canceling a pending hover timer', (tester) async {
    // Construct the queue in the widget test's fake clock zone.
    bridge = RecordingMouseBridge();
    ctl = RemoteSessionController(bridge: bridge, peerId: 'test', password: '', trackpadSensitivity: 1);
    ctl.onHardwarePointerHoverOrMove(const Offset(640, 360), 0);
    ctl.onHardwarePointerHoverOrMove(const Offset(641, 360), 0);
    ctl.onHardwarePointerDown(const Offset(641, 360), 1);
    ctl.onHardwarePointerUp(const Offset(641, 360), 0);
    bridge.messages.clear();
    ctl.onHardwarePointerHoverOrMove(const Offset(642, 360), 0);
    await tester.pump(const Duration(milliseconds: 10));
    expect(bridge.messages.last['x'], '642');
  });
}
