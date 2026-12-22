import 'dart:ui' show Offset, Size;
import 'package:flutter/gestures.dart';

enum PointerInputMode {
  mouse,
  trackpad,
  touch;

  String get key => switch (this) {
        PointerInputMode.mouse => 'mouse',
        PointerInputMode.trackpad => 'trackpad',
        PointerInputMode.touch => 'touch',
      };

  static PointerInputMode fromKey(
    String? raw, {
    bool fallbackDirectTouch = false,
  }) {
    return switch (raw?.trim().toLowerCase()) {
      'mouse' => PointerInputMode.mouse,
      'touch' => PointerInputMode.touch,
      'trackpad' => PointerInputMode.trackpad,
      _ => fallbackDirectTouch ? PointerInputMode.touch : PointerInputMode.trackpad,
    };
  }
}

enum HardwareKeyMode {
  usbHidMap,
  legacyVk,
  textCommit,
  ignore,
}

class HardwareKeyPlan {
  final HardwareKeyMode mode;
  final int usbHid16;
  final String vkName;
  final String character;
  final bool down;
  final bool press;
  final bool syncClipboardBeforeSend;

  const HardwareKeyPlan({
    required this.mode,
    this.usbHid16 = 0,
    this.vkName = '',
    this.character = '',
    this.down = false,
    this.press = false,
    this.syncClipboardBeforeSend = false,
  });
}

/// Exact RustDesk 1.5.3 USB HID & LogicalKeyboardKey -> Windows/Desktop VK tables
/// plus external physical mouse/trackpad hover & button state machine.
class HardwareInputMapper {
  static String normalizeLegacyKeyName(String name) => name == 'VK_ENTER' ? 'VK_RETURN' : name;

  static const navigationKeys = {
    'VK_LEFT', 'VK_RIGHT', 'VK_UP', 'VK_DOWN', 'VK_HOME', 'VK_END',
    'VK_PRIOR', 'VK_NEXT', 'VK_INSERT', 'VK_DELETE', 'VK_RETURN', 'VK_BACK', 'VK_TAB', 'VK_ESCAPE',
  };
  static const Map<int, String> logicalKeyMap = <int, String>{
    0x00000000020: 'VK_SPACE',
    0x00000000022: 'VK_QUOTE',
    0x0000000002c: 'VK_COMMA',
    0x0000000002d: 'VK_MINUS',
    0x0000000002f: 'VK_SLASH',
    0x00000000030: 'VK_0',
    0x00000000031: 'VK_1',
    0x00000000032: 'VK_2',
    0x00000000033: 'VK_3',
    0x00000000034: 'VK_4',
    0x00000000035: 'VK_5',
    0x00000000036: 'VK_6',
    0x00000000037: 'VK_7',
    0x00000000038: 'VK_8',
    0x00000000039: 'VK_9',
    0x0000000003b: 'VK_SEMICOLON',
    0x0000000003d: 'VK_PLUS',
    0x0000000005b: 'VK_LBRACKET',
    0x0000000005c: 'VK_BACKSLASH',
    0x0000000005d: 'VK_RBRACKET',
    0x00000000061: 'VK_A',
    0x00000000062: 'VK_B',
    0x00000000063: 'VK_C',
    0x00000000064: 'VK_D',
    0x00000000065: 'VK_E',
    0x00000000066: 'VK_F',
    0x00000000067: 'VK_G',
    0x00000000068: 'VK_H',
    0x00000000069: 'VK_I',
    0x0000000006a: 'VK_J',
    0x0000000006b: 'VK_K',
    0x0000000006c: 'VK_L',
    0x0000000006d: 'VK_M',
    0x0000000006e: 'VK_N',
    0x0000000006f: 'VK_O',
    0x00000000070: 'VK_P',
    0x00000000071: 'VK_Q',
    0x00000000072: 'VK_R',
    0x00000000073: 'VK_S',
    0x00000000074: 'VK_T',
    0x00000000075: 'VK_U',
    0x00000000076: 'VK_V',
    0x00000000077: 'VK_W',
    0x00000000078: 'VK_X',
    0x00000000079: 'VK_Y',
    0x0000000007a: 'VK_Z',
    0x00100000008: 'VK_BACK',
    0x00100000009: 'VK_TAB',
    0x0010000000d: 'VK_ENTER',
    0x0010000001b: 'VK_ESCAPE',
    0x0010000007f: 'VK_DELETE',
    0x00100000104: 'VK_CAPITAL',
    0x00100000301: 'VK_DOWN',
    0x00100000302: 'VK_LEFT',
    0x00100000303: 'VK_RIGHT',
    0x00100000304: 'VK_UP',
    0x00100000305: 'VK_END',
    0x00100000306: 'VK_HOME',
    0x00100000307: 'VK_NEXT',
    0x00100000308: 'VK_PRIOR',
    0x00100000407: 'VK_INSERT',
    0x00100000801: 'VK_F1',
    0x00100000802: 'VK_F2',
    0x00100000803: 'VK_F3',
    0x00100000804: 'VK_F4',
    0x00100000805: 'VK_F5',
    0x00100000806: 'VK_F6',
    0x00100000807: 'VK_F7',
    0x00100000808: 'VK_F8',
    0x00100000809: 'VK_F9',
    0x0010000080a: 'VK_F10',
    0x0010000080b: 'VK_F11',
    0x0010000080c: 'VK_F12',
    0x00200000100: 'VK_CONTROL',
    0x00200000101: 'RControl',
    0x00200000102: 'VK_SHIFT',
    0x00200000103: 'RShift',
    0x00200000104: 'VK_MENU',
    0x00200000105: 'RAlt',
    0x002000001f0: 'VK_CONTROL',
    0x002000001f2: 'VK_SHIFT',
    0x002000001f4: 'VK_MENU',
    0x002000001f6: 'Meta',
  };

  static const Map<int, String> physicalKeyMap = <int, String>{
    0x00070004: 'VK_A',
    0x00070005: 'VK_B',
    0x00070006: 'VK_C',
    0x00070007: 'VK_D',
    0x00070008: 'VK_E',
    0x00070009: 'VK_F',
    0x0007000a: 'VK_G',
    0x0007000b: 'VK_H',
    0x0007000c: 'VK_I',
    0x0007000d: 'VK_J',
    0x0007000e: 'VK_K',
    0x0007000f: 'VK_L',
    0x00070010: 'VK_M',
    0x00070011: 'VK_N',
    0x00070012: 'VK_O',
    0x00070013: 'VK_P',
    0x00070014: 'VK_Q',
    0x00070015: 'VK_R',
    0x00070016: 'VK_S',
    0x00070017: 'VK_T',
    0x00070018: 'VK_U',
    0x00070019: 'VK_V',
    0x0007001a: 'VK_W',
    0x0007001b: 'VK_X',
    0x0007001c: 'VK_Y',
    0x0007001d: 'VK_Z',
    0x0007001e: 'VK_1',
    0x0007001f: 'VK_2',
    0x00070020: 'VK_3',
    0x00070021: 'VK_4',
    0x00070022: 'VK_5',
    0x00070023: 'VK_6',
    0x00070024: 'VK_7',
    0x00070025: 'VK_8',
    0x00070026: 'VK_9',
    0x00070027: 'VK_0',
    0x00070028: 'VK_ENTER',
    0x00070029: 'VK_ESCAPE',
    0x0007002a: 'VK_BACK',
    0x0007002b: 'VK_TAB',
    0x0007002c: 'VK_SPACE',
    0x0007002d: 'VK_MINUS',
    0x0007002e: 'VK_PLUS',
    0x0007002f: 'VK_LBRACKET',
    0x00070030: 'VK_RBRACKET',
    0x00070031: 'VK_BACKSLASH',
    0x00070033: 'VK_SEMICOLON',
    0x00070034: 'VK_QUOTE',
    0x00070035: 'VK_GRAVE',
    0x00070036: 'VK_COMMA',
    0x00070037: 'VK_PERIOD',
    0x00070038: 'VK_SLASH',
    0x00070039: 'VK_CAPITAL',
    0x0007003a: 'VK_F1',
    0x0007003b: 'VK_F2',
    0x0007003c: 'VK_F3',
    0x0007003d: 'VK_F4',
    0x0007003e: 'VK_F5',
    0x0007003f: 'VK_F6',
    0x00070040: 'VK_F7',
    0x00070041: 'VK_F8',
    0x00070042: 'VK_F9',
    0x00070043: 'VK_F10',
    0x00070044: 'VK_F11',
    0x00070045: 'VK_F12',
    0x00070049: 'VK_INSERT',
    0x0007004a: 'VK_HOME',
    0x0007004b: 'VK_PRIOR',
    0x0007004c: 'VK_DELETE',
    0x0007004d: 'VK_END',
    0x0007004e: 'VK_NEXT',
    0x0007004f: 'VK_RIGHT',
    0x00070050: 'VK_LEFT',
    0x00070051: 'VK_DOWN',
    0x00070052: 'VK_UP',
    0x00070054: 'VK_DIVIDE',
    0x00070055: 'VK_MULTIPLY',
    0x00070056: 'VK_SUBTRACT',
    0x00070057: 'VK_ADD',
    0x00070058: 'VK_ENTER',
    0x000700e0: 'VK_CONTROL',
    0x000700e1: 'VK_SHIFT',
    0x000700e2: 'VK_MENU',
    0x000700e3: 'Meta',
    0x000700e4: 'RControl',
    0x000700e5: 'RShift',
    0x000700e6: 'RAlt',
    0x000700e7: 'RWin',
  };

  static bool isRemoteNavigationKey({
    required int usbHidUsage,
    required int logicalKeyId,
    required String keyLabel,
  }) {
    final vk = normalizeLegacyKeyName(
      physicalKeyMap[usbHidUsage] ?? logicalKeyMap[logicalKeyId] ?? keyLabel,
    );
    return const {
      'VK_LEFT',
      'VK_RIGHT',
      'VK_UP',
      'VK_DOWN',
      'VK_HOME',
      'VK_END',
      'VK_PRIOR',
      'VK_NEXT',
      'VK_DELETE',
      'VK_ESCAPE',
      'VK_TAB',
    }.contains(vk);
  }

  static HardwareKeyPlan planKeyEvent({
    required int usbHidUsage,
    required int logicalKeyId,
    required String keyLabel,
    required String? character,
    required bool isDown,
    required bool isRepeat,
    required bool ctrlPressed,
  }) {
    final isNormalUsbHid = (usbHidUsage >> 20) == 0 && usbHidUsage >= 0x00070004;
    final vkCandidate = normalizeLegacyKeyName(
        physicalKeyMap[usbHidUsage] ?? logicalKeyMap[logicalKeyId] ?? keyLabel);
    final isPaste =
        isDown && ctrlPressed && (vkCandidate == 'VK_V' || keyLabel.toUpperCase() == 'V');

    // Multi-character or non-ASCII IME text commit on Android external keyboard
    if (isDown &&
        !isNormalUsbHid &&
        character != null &&
        character.isNotEmpty &&
        (character.runes.length > 1 || character.codeUnitAt(0) > 0x7F)) {
      return HardwareKeyPlan(
        mode: HardwareKeyMode.textCommit,
        character: character,
        down: true,
        syncClipboardBeforeSend: false,
      );
    }

    // Upstream RustDesk Android rule: Enter & Backspace use legacy VK for IME reliability;
    // standard physical USB HID keys use sessionHandleFlutterKeyEvent!
    if (isNormalUsbHid &&
        !navigationKeys.contains(vkCandidate) &&
        keyLabel != 'Enter' &&
        keyLabel != 'Backspace') {
      return HardwareKeyPlan(
        mode: HardwareKeyMode.usbHidMap,
        usbHid16: usbHidUsage & 0xFFFF,
        vkName: vkCandidate,
        character: isDown ? (character ?? '') : '',
        down: isDown,
        press: false,
        syncClipboardBeforeSend: isPaste,
      );
    }

    if (vkCandidate.isNotEmpty) {
      return HardwareKeyPlan(
        mode: HardwareKeyMode.legacyVk,
        vkName: vkCandidate,
        down: isDown,
        press: false,
        syncClipboardBeforeSend: isPaste,
      );
    }

    if (isDown && character != null && character.isNotEmpty) {
      return HardwareKeyPlan(
        mode: HardwareKeyMode.textCommit,
        character: character,
        down: true,
      );
    }

    return const HardwareKeyPlan(mode: HardwareKeyMode.ignore);
  }

  static String buttonNameFromBit(int bit) {
    if ((bit & kSecondaryMouseButton) != 0) return 'right';
    if ((bit & kMiddleMouseButton) != 0) return 'wheel';
    if ((bit & kBackMouseButton) != 0) return 'back';
    if ((bit & kForwardMouseButton) != 0) return 'forward';
    return 'left';
  }

  /// Shortcut `Ctrl + Alt + M` temporarily unlocks/relocks exclusive mouse pointer capture
  /// so the user can interact with the floating toolbar without touching the tablet screen.
  static bool isToggleMouseCaptureShortcut({
    required int usbHidUsage,
    required int logicalKeyId,
    required String keyLabel,
    required bool isDown,
    required bool isRepeat,
    required bool ctrlPressed,
    required bool altPressed,
  }) {
    if (!isDown || isRepeat || !ctrlPressed || !altPressed) return false;
    return usbHidUsage == 0x00070010 ||
        logicalKeyId == 0x0000000006d ||
        keyLabel.toUpperCase() == 'M';
  }
}

/// Pure-relative hardware mouse mapper for Android `View.requestPointerCapture()` (`SOURCE_MOUSE_RELATIVE`).
class CapturedMouseMapper {
  static Offset applyRelativeDelta({
    required Offset current,
    required Offset delta,
    required Size remoteSize,
    double sensitivity = 1.0,
  }) {
    final effSens = sensitivity.clamp(0.3, 3.0);
    final maxW = (remoteSize.width - 1.0).clamp(0.0, 32767.0);
    final maxH = (remoteSize.height - 1.0).clamp(0.0, 32767.0);
    return Offset(
      (current.dx + delta.dx * effSens).clamp(0.0, maxW),
      (current.dy + delta.dy * effSens).clamp(0.0, maxH),
    );
  }

  /// Maps Android `OnCapturedPointerListener` `AXIS_VSCROLL` / `AXIS_HSCROLL` into Windows wheel detents:
  /// - Physical wheel UP (`vscroll > 0`) -> `wheelDy > 0` (page up)
  /// - Physical wheel DOWN (`vscroll < 0`) -> `wheelDy < 0` (page down)
  static ({int wheelDx, int wheelDy, double carryXOut, double carryYOut}) mapCapturedScroll({
    required double vscroll,
    required double hscroll,
    double carryX = 0.0,
    double carryY = 0.0,
  }) {
    var nextY = carryY;
    var nextX = carryX;
    if (vscroll != 0.0 && nextY != 0.0 && (vscroll > 0.0) != (nextY > 0.0)) {
      nextY = 0.0;
    }
    if (hscroll != 0.0 && nextX != 0.0 && (hscroll > 0.0) != (nextX > 0.0)) {
      nextX = 0.0;
    }
    nextY += vscroll;
    nextX += hscroll;

    final dy = nextY.truncate();
    final dx = nextX.truncate();
    if (dy != 0) nextY -= dy;
    if (dx != 0) nextX -= dx;
    return (wheelDx: dx, wheelDy: dy, carryXOut: nextX, carryYOut: nextY);
  }

  /// Maps uncaptured Flutter `PointerScrollEvent` from a physical mouse in Exclusive Mouse Mode:
  /// - Wheel roll DOWN (`scrollDelta.dy > 0`) -> `wheelDy < 0` (Windows page down)
  /// - Wheel roll UP (`scrollDelta.dy < 0`) -> `wheelDy > 0` (Windows page up)
  static ({int wheelDx, int wheelDy}) mapPhysicalMouseFlutterScroll({
    required Offset scrollDelta,
  }) {
    final rawDx = scrollDelta.dx;
    final rawDy = scrollDelta.dy;
    int dx = 0;
    int dy = 0;
    if (rawDx.abs() > rawDy.abs()) {
      final mag = rawDx.abs();
      if (mag > 0.001) {
        final steps = (mag / 100.0).round().clamp(1, 2);
        dx = rawDx > 0 ? steps : -steps;
      }
    } else {
      final mag = rawDy.abs();
      if (mag > 0.001) {
        final steps = (mag / 100.0).round().clamp(1, 2);
        dy = rawDy > 0 ? -steps : steps;
      }
    }
    return (wheelDx: dx, wheelDy: dy);
  }
}

class HardwarePointerTracker {
  static const List<int> _orderedButtons = <int>[
    kPrimaryMouseButton,
    kSecondaryMouseButton,
    kMiddleMouseButton,
    kBackMouseButton,
    kForwardMouseButton,
  ];

  int _pressedMask = 0;

  int get pressedMask => _pressedMask;

  /// Processes a hover or drag-move event.
  /// Self-healing: if any previously held button bit is no longer set in [buttonsMask]
  /// (e.g. missed `PointerUpEvent` on Android trackpad tap-to-click), immediately emits
  /// matching `'up'` event(s) so Windows never stays stuck in drag (`🚫`) state.
  List<Map<String, String>> onHoverOrMove({
    required Offset remotePos,
    required int buttonsMask,
  }) {
    final x = remotePos.dx.round().toString();
    final y = remotePos.dy.round().toString();
    final out = <Map<String, String>>[];

    final released = _pressedMask & ~buttonsMask;
    if (released != 0) {
      for (final bit in _orderedButtons) {
        if ((released & bit) != 0) {
          out.add({
            'type': 'up',
            'buttons': HardwareInputMapper.buttonNameFromBit(bit),
            'x': x,
            'y': y,
          });
        }
      }
    }

    final newlyPressed = buttonsMask & ~_pressedMask;
    _pressedMask = buttonsMask;

    out.add({'x': x, 'y': y});

    if (newlyPressed != 0) {
      for (final bit in _orderedButtons) {
        if ((newlyPressed & bit) != 0) {
          out.add({
            'type': 'down',
            'buttons': HardwareInputMapper.buttonNameFromBit(bit),
            'x': x,
            'y': y,
          });
        }
      }
    }
    return out;
  }

  /// Synchronously records button-down transition and returns ordered `[move, down]` payloads.
  List<Map<String, String>> onButtonDown({
    required Offset remotePos,
    required int buttonsMask,
  }) {
    final x = remotePos.dx.round().toString();
    final y = remotePos.dy.round().toString();
    final effectiveMask = buttonsMask != 0 ? buttonsMask : kPrimaryMouseButton;
    final newlyPressed = effectiveMask & ~_pressedMask;
    final activeBits = newlyPressed != 0 ? newlyPressed : effectiveMask;
    _pressedMask |= effectiveMask;

    final out = <Map<String, String>>[
      {'x': x, 'y': y},
    ];
    for (final bit in _orderedButtons) {
      if ((activeBits & bit) != 0) {
        out.add({
          'type': 'down',
          'buttons': HardwareInputMapper.buttonNameFromBit(bit),
          'x': x,
          'y': y,
        });
      }
    }
    if (out.length == 1) {
      out.add({
        'type': 'down',
        'buttons': HardwareInputMapper.buttonNameFromBit(activeBits),
        'x': x,
        'y': y,
      });
    }
    return out;
  }

  /// Synchronously records button-up transition, handling Flutter Android's
  /// stale-button-on-mouse-up quirk (`buttonsMask == _pressedMask`).
  List<Map<String, String>> onButtonUp({
    required Offset remotePos,
    required int buttonsMask,
  }) {
    final x = remotePos.dx.round().toString();
    final y = remotePos.dy.round().toString();

    // Upstream RustDesk quirk: on Android Flutter, PointerUpEvent can report stale buttons == _pressedMask
    final hasStaleButtonsOnUp = _pressedMask != 0 && buttonsMask == _pressedMask;
    final effectiveMask = hasStaleButtonsOnUp ? 0 : buttonsMask;
    final released = _pressedMask & ~effectiveMask;
    final activeBits = released != 0 ? released : _pressedMask;
    _pressedMask = effectiveMask;

    final out = <Map<String, String>>[];
    if (activeBits != 0) {
      for (final bit in _orderedButtons) {
        if ((activeBits & bit) != 0) {
          out.add({
            'type': 'up',
            'buttons': HardwareInputMapper.buttonNameFromBit(bit),
            'x': x,
            'y': y,
          });
        }
      }
    }
    if (out.isEmpty) {
      out.add({
        'type': 'up',
        'buttons': 'left',
        'x': x,
        'y': y,
      });
    }
    return out;
  }

  /// Releases every currently held mouse button (used on PointerCancelEvent & window blur).
  List<Map<String, String>> releaseAll({required Offset remotePos}) {
    if (_pressedMask == 0) return const <Map<String, String>>[];
    final x = remotePos.dx.round().toString();
    final y = remotePos.dy.round().toString();
    final held = _pressedMask;
    _pressedMask = 0;
    final out = <Map<String, String>>[];
    for (final bit in _orderedButtons) {
      if ((held & bit) != 0) {
        out.add({
          'type': 'up',
          'buttons': HardwareInputMapper.buttonNameFromBit(bit),
          'x': x,
          'y': y,
        });
      }
    }
    return out;
  }
}

class TrackpadScrollMapper {
  static const double _axisNoiseThreshold = 0.2;
  static const double _axisLockRatio = 1.6;

  /// Touchscreen 2-finger natural scroll:
  /// Default (`reverseScroll == false`):
  /// - Two fingers DOWN (`fingerDeltaDy > 0`) -> `ticks > 0` (Windows +WHEEL_DELTA = 往列表上方翻)
  /// - Two fingers UP (`fingerDeltaDy < 0`) -> `ticks < 0` (Windows -WHEEL_DELTA = 往列表下方翻)
  static ({int ticks, double carryOut}) mapTouchScrollTicks({
    required double fingerDeltaDy,
    double carryIn = 0.0,
    double stepPx = 18.0,
    bool reverseScroll = false,
  }) {
    final sign = reverseScroll ? -1.0 : 1.0;
    final delta = fingerDeltaDy * sign;
    var baseCarry = carryIn;
    if (delta != 0.0 && baseCarry != 0.0 && (delta > 0.0) != (baseCarry > 0.0)) {
      baseCarry = 0.0;
    }
    var nextCarry = baseCarry + delta;
    final ticks = (nextCarry / stepPx).truncate();
    if (ticks != 0) {
      nextCarry -= ticks * stepPx;
    }
    return (ticks: ticks, carryOut: nextCarry);
  }

  /// External physical trackpad `PointerPanZoomUpdateEvent` -> Windows `MOUSEEVENTF_WHEEL` detents:
  /// Default (`reverseScroll == false`):
  /// - Two fingers DOWN (`panDelta.dy > 0`) -> `wheelDy > 0` (Windows +WHEEL_DELTA = 往列表上方翻)
  /// - Two fingers UP (`panDelta.dy < 0`) -> `wheelDy < 0` (Windows -WHEEL_DELTA = 往列表下方翻)
  static ({int wheelDx, int wheelDy, Offset remainderOut}) mapTrackpadPan({
    required Offset panDelta,
    required Offset remainder,
    double stepPx = 18.0,
    bool reverseScroll = false,
  }) {
    var filtered = panDelta;
    final absDx = filtered.dx.abs();
    final absDy = filtered.dy.abs();
    if (absDx >= _axisNoiseThreshold || absDy >= _axisNoiseThreshold) {
      if (absDy >= absDx * _axisLockRatio) {
        filtered = Offset(0, filtered.dy);
      } else if (absDx >= absDy * _axisLockRatio) {
        filtered = Offset(filtered.dx, 0);
      }
    }

    final signY = reverseScroll ? -1.0 : 1.0;
    final signX = reverseScroll ? 1.0 : -1.0;
    final effStep = stepPx <= 1.0 ? 18.0 : stepPx;
    final deltaX = filtered.dx * signX;
    final deltaY = filtered.dy * signY;
    var remX = remainder.dx;
    var remY = remainder.dy;
    // Reset stale carry immediately when scroll direction reverses so scrolling feels instant.
    if (deltaX != 0 && remX != 0 && deltaX.sign != remX.sign) remX = 0.0;
    if (deltaY != 0 && remY != 0 && deltaY.sign != remY.sign) remY = 0.0;
    var accum = Offset(remX + deltaX, remY + deltaY);
    final wheelDx = (accum.dx / effStep).truncate();
    final wheelDy = (accum.dy / effStep).truncate();
    if (wheelDx != 0 || wheelDy != 0) {
      accum -= Offset(wheelDx * effStep, wheelDy * effStep);
    }
    return (wheelDx: wheelDx, wheelDy: wheelDy, remainderOut: accum);
  }

  static ({int wheelDx, int wheelDy, Offset remainderOut}) mapPointerScrollWithCarry({
    required Offset scrollDelta,
    required Offset remainderIn,
    required bool isTrackpadKind,
    bool reverseScroll = false,
  }) {
    if (!isTrackpadKind) {
      final res = mapPointerScroll(
        scrollDelta: scrollDelta,
        isTrackpadKind: false,
        reverseScroll: reverseScroll,
      );
      return (wheelDx: res.wheelDx, wheelDy: res.wheelDy, remainderOut: Offset.zero);
    }
    var carryX = (scrollDelta.dx != 0 && remainderIn.dx != 0 && (scrollDelta.dx > 0) != (remainderIn.dx > 0))
        ? 0.0
        : remainderIn.dx;
    var carryY = (scrollDelta.dy != 0 && remainderIn.dy != 0 && (scrollDelta.dy > 0) != (remainderIn.dy > 0))
        ? 0.0
        : remainderIn.dy;
    final accX = carryX + scrollDelta.dx;
    final accY = carryY + scrollDelta.dy;
    const step = 28.0;
    var dx = 0;
    var dy = 0;
    var remX = accX;
    var remY = accY;
    if (accX.abs() >= accY.abs()) {
      final ticks = (accX / step).truncate().clamp(-4, 4);
      if (ticks != 0) {
        dx = ticks;
        remX = accX - ticks * step;
      }
      remY = 0.0;
    } else {
      final ticks = (accY / step).truncate().clamp(-4, 4);
      if (ticks != 0) {
        dy = ticks;
        remY = accY - ticks * step;
      }
      remX = 0.0;
    }
    final mult = -1 * (reverseScroll ? -1 : 1);
    return (wheelDx: dx * mult, wheelDy: dy * mult, remainderOut: Offset(remX, remY));
  }

  /// `PointerScrollEvent` from external keyboard-trackpad (`kind: mouse` or `kind: trackpad`) or wheel:
  /// Default (`reverseScroll == false`):
  /// - Two fingers DOWN -> `wheelDy > 0` (往列表上方翻)
  /// - Two fingers UP -> `wheelDy < 0` (往列表下方翻)
  static ({int wheelDx, int wheelDy}) mapPointerScroll({
    required Offset scrollDelta,
    required bool isTrackpadKind,
    bool reverseScroll = false,
  }) {
    final rawDx = scrollDelta.dx;
    final rawDy = scrollDelta.dy;
    int scaleDetent(double mag, double sign) {
      if (mag <= 0.001) return 0;
      if (!isTrackpadKind) {
        // Physical mouse wheels emit ~100-120px per notch -> emit crisp 1 detent (max 2 for fast spin).
        final steps = (mag / 100.0).round().clamp(1, 2);
        return sign > 0 ? steps : -steps;
      }
      // Trackpad micro-deltas need >= 8px before stepping, scaling smoothly up to 4 detents.
      if (mag < 8.0) return 0;
      final scaled = (mag / 32.0).round().clamp(1, 4);
      return sign > 0 ? scaled : -scaled;
    }
    int dx = 0;
    int dy = 0;
    if (rawDx.abs() > rawDy.abs()) {
      dx = scaleDetent(rawDx.abs(), rawDx > 0 ? 1.0 : -1.0);
    } else {
      dy = scaleDetent(rawDy.abs(), rawDy > 0 ? 1.0 : -1.0);
    }
    // Android TouchpadInputMapper (kind: trackpad) emits AXIS_VSCROLL > 0 (Flutter rawDy < 0) on 2-finger down,
    // whereas HID combo keyboard-trackpads (kind: mouse) emit AXIS_VSCROLL < 0 (Flutter rawDy > 0) on 2-finger down.
    final flipForDevice = isTrackpadKind ? -1 : 1;
    final flipForUser = reverseScroll ? -1 : 1;
    final mult = flipForDevice * flipForUser;
    return (wheelDx: dx * mult, wheelDy: dy * mult);
  }
}

class StreamQualityPlan {
  final String protocolMode;
  final int customQuality;
  final int customFps;

  const StreamQualityPlan({
    required this.protocolMode,
    required this.customQuality,
    required this.customFps,
  });
}

/// RustDesk scales `custom_image_quality` as `ratio = q / 50.0` (`BR_SPEED = 0.50`, `BR_BALANCED = 0.67`).
/// With Android NDK `AMediaCodec` hardware zero-copy decoding (< 2.5ms/frame), we can drive crisp
/// high-FPS bitrates over both the 200M cloud relay (`q = 22..65`) and LAN direct (`q = 28..80`).
class StreamQualityPlanner {
  static StreamQualityPlan resolve({
    required String preset,
    required int targetFps,
    bool isLanDirect = false,
  }) {
    final clampedFps = targetFps.clamp(30, 144);
    final quality = isLanDirect
        ? switch (preset) {
            'best' => 80,
            'low' => 28,
            _ => 52,
          }
        : switch (preset) {
            'best' => 65,
            'low' => 22,
            _ => 38,
          };
    return StreamQualityPlan(
      protocolMode: 'custom',
      customQuality: quality,
      customFps: clampedFps,
    );
  }
}
