import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remotedesk_viewer/bridge/rustdesk_bridge.dart';
import 'package:remotedesk_viewer/core/clipboard_codec.dart';
import 'package:remotedesk_viewer/core/cursor_shape_cache.dart';
import 'package:remotedesk_viewer/core/hardware_input_mapper.dart';
import 'package:remotedesk_viewer/core/input_math.dart';
import 'package:remotedesk_viewer/core/lan_hint_cipher.dart';
import 'package:remotedesk_viewer/core/loopback_relay_guard.dart';
import 'package:remotedesk_viewer/core/pairing_parser.dart';
import 'package:remotedesk_viewer/core/peer_store.dart';
import 'package:remotedesk_viewer/core/remote_inbox_resolver.dart';
import 'package:remotedesk_viewer/session/remote_session_controller.dart';
import 'package:remotedesk_viewer/ui/home_screen.dart';
import 'package:uuid/uuid.dart';

class _SessionRouteBridge implements RustDeskNativeBridge {
  String host = 'beijing.test';
  final dialedHosts = <String>[];
  final events = StreamController<RdUiEvent>.broadcast();

  @override
  String mainGetOptionSync(String key) => host;

  @override
  Future<void> mainSetOption(String key, String value) async {}

  @override
  String mainSupportedHwdecodingsSync() => '{}';

  @override
  String sessionAddSync({
    required UuidValue sessionId,
    required String peerId,
    required String password,
    bool isFileTransfer = false,
    bool forceRelay = false,
  }) {
    dialedHosts.add(host);
    return '';
  }

  @override
  Future<void> sessionPeerOption(UuidValue sessionId, String name, String value) async {}

  @override
  Stream<RdUiEvent> sessionStart(UuidValue sessionId, String peerId) => events.stream;

  @override
  Future<void> sessionClose(UuidValue sessionId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('PairingConfigParser', () {
    test('parses unified one-scan config= payload with server and peer credentials', () {
      final raw = 'config=${jsonEncode({
        'host': '203.0.113.10',
        'relay': '203.0.113.10',
        'key': 'TestEd25519PubKey0123456789ABCDEF+/=========',
        'id': '160102674',
        'pw': 'FixtureOnlyPass42',
        'name': 'Kang-RTX5060',
      })}';

      final parsed = PairingConfigParser.parse(raw);
      expect(parsed, isNotNull);
      expect(parsed!.host, '203.0.113.10');
      expect(parsed.relay, '203.0.113.10');
      expect(parsed.publicKey, 'TestEd25519PubKey0123456789ABCDEF+/=========');
      expect(parsed.peerId, '160102674');
      expect(parsed.password, 'FixtureOnlyPass42');
      expect(parsed.peerName, 'Kang-RTX5060');
      expect(parsed.hasPeerCredentials, isTrue);
    });

    test('parses legacy server-only config= payload gracefully', () {
      const raw =
          'config={"host":"203.0.113.10","relay":"203.0.113.10","key":"AbCdEfGhIjKlMnOpQrStUvWxYz=="}';
      final parsed = PairingConfigParser.parse(raw);
      expect(parsed, isNotNull);
      expect(parsed!.host, '203.0.113.10');
      expect(parsed.hasPeerCredentials, isFalse);
    });

    test('returns null on unrelated text', () {
      expect(PairingConfigParser.parse('https://example.com/hello'), isNull);
    });
  });

  group('RemoteInputMath', () {
    test('maps direct touch inside letterboxed viewport to exact remote pixel', () {
      // 1920x1080 remote desktop inside 1000x1000 square viewport -> scaled 1000x562.5 centered vertically (y offset = 218.75)
      final layout = RemoteCanvasLayout.compute(
        viewport: const Size(1000, 1000),
        remoteSize: const Size(1920, 1080),
        zoom: 1.0,
        pan: Offset.zero,
      );
      final centerHit = layout.viewportToRemote(const Offset(500, 500));
      expect(centerHit.dx, closeTo(960, 1.5));
      expect(centerHit.dy, closeTo(540, 1.5));
    });

    test('clamps trackpad ballistic cursor movement within remote screen bounds', () {
      final moved = RemoteInputMath.applyTrackpadDelta(
        current: const Offset(1915, 1075),
        fingerDelta: const Offset(40, 40),
        remoteSize: const Size(1920, 1080),
        sensitivity: 1.2,
      );
      expect(moved.dx, 1919);
      expect(moved.dy, 1079);
    });
  });

  group('RdClipboardCodec', () {
    test('roundtrips UTF-8 Chinese and ASCII clipboard frame with client flag', () {
      const sample = '你好 RemoteDesk 60FPS! #160102674';
      final framed = RdClipboardCodec.encodeClientFrame(sample);
      expect(framed[0], 1); // client flag = 1
      final decoded = RdClipboardCodec.decodeMultiClipboards(
        Uint8List.sublistView(framed, 1),
      );
      expect(decoded, sample);
    });
  });

  group('HardwareInputMapper (External Keyboard & Trackpad/Mouse)', () {
    test('maps external physical keyboard letters, Enter/Backspace, and Chinese IME commits', () {
      final letterPlan = HardwareInputMapper.planKeyEvent(
        usbHidUsage: PhysicalKeyboardKey.keyA.usbHidUsage,
        logicalKeyId: LogicalKeyboardKey.keyA.keyId,
        keyLabel: 'A',
        character: 'a',
        isDown: true,
        isRepeat: false,
        ctrlPressed: false,
      );
      expect(letterPlan.mode, HardwareKeyMode.usbHidMap);
      expect(letterPlan.usbHid16, PhysicalKeyboardKey.keyA.usbHidUsage & 0xFFFF);
      expect(letterPlan.character, 'a');

      final enterPlan = HardwareInputMapper.planKeyEvent(
        usbHidUsage: PhysicalKeyboardKey.enter.usbHidUsage,
        logicalKeyId: LogicalKeyboardKey.enter.keyId,
        keyLabel: 'Enter',
        character: '\n',
        isDown: true,
        isRepeat: false,
        ctrlPressed: false,
      );
      expect(enterPlan.mode, HardwareKeyMode.legacyVk);
      expect(enterPlan.vkName, 'VK_RETURN');

      final cjkPlan = HardwareInputMapper.planKeyEvent(
        usbHidUsage: 0x1100000042,
        logicalKeyId: 0x1100000042,
        keyLabel: '',
        character: '远程桌面',
        isDown: true,
        isRepeat: false,
        ctrlPressed: false,
      );
      expect(cjkPlan.mode, HardwareKeyMode.textCommit);
      expect(cjkPlan.character, '远程桌面');

      final pastePlan = HardwareInputMapper.planKeyEvent(
        usbHidUsage: PhysicalKeyboardKey.keyV.usbHidUsage,
        logicalKeyId: LogicalKeyboardKey.keyV.keyId,
        keyLabel: 'V',
        character: null,
        isDown: true,
        isRepeat: false,
        ctrlPressed: true,
      );
      expect(pastePlan.syncClipboardBeforeSend, isTrue);
    });

    test('tracks external mouse/trackpad hover, prevents stuck buttons on stale-up, and self-heals on hover', () {
      final tracker = HardwarePointerTracker();
      // Hover move (buttons = 0) -> pure move event
      final hoverMsgs = tracker.onHoverOrMove(
        remotePos: const Offset(640, 360),
        buttonsMask: 0,
      );
      expect(hoverMsgs.length, 1);
      expect(hoverMsgs.first['x'], '640');
      expect(hoverMsgs.first['y'], '360');
      expect(hoverMsgs.first.containsKey('type'), isFalse);

      // Right button click on external trackpad/mouse (kSecondaryMouseButton = 2)
      final downMsgs = tracker.onButtonDown(
        remotePos: const Offset(640, 360),
        buttonsMask: kSecondaryMouseButton,
      );
      expect(downMsgs.last['type'], 'down');
      expect(downMsgs.last['buttons'], 'right');
      expect(tracker.pressedMask, kSecondaryMouseButton);

      final upMsgs = tracker.onButtonUp(
        remotePos: const Offset(640, 360),
        buttonsMask: 0,
      );
      expect(upMsgs.single['type'], 'up');
      expect(upMsgs.single['buttons'], 'right');
      expect(tracker.pressedMask, 0);

      // Flutter Android stale-button quirk: PointerUpEvent arrives with buttonsMask == pressedMask!
      tracker.onButtonDown(
        remotePos: const Offset(500, 400),
        buttonsMask: kPrimaryMouseButton,
      );
      expect(tracker.pressedMask, kPrimaryMouseButton);
      final staleUpMsgs = tracker.onButtonUp(
        remotePos: const Offset(500, 400),
        buttonsMask: kPrimaryMouseButton,
      );
      expect(staleUpMsgs.single['type'], 'up');
      expect(staleUpMsgs.single['buttons'], 'left');
      expect(tracker.pressedMask, 0);

      // Self-healing guard: if a button remained pressed (missed PointerUp) and user moves trackpad with buttonsMask == 0
      tracker.onButtonDown(
        remotePos: const Offset(700, 500),
        buttonsMask: kPrimaryMouseButton,
      );
      expect(tracker.pressedMask, kPrimaryMouseButton);
      final healedMsgs = tracker.onHoverOrMove(
        remotePos: const Offset(710, 505),
        buttonsMask: 0,
      );
      expect(healedMsgs.first['type'], 'up');
      expect(healedMsgs.first['buttons'], 'left');
      expect(tracker.pressedMask, 0);
    });

    test('maps two-finger scroll DOWN to natural scroll UP-list (wheel y > 0) and UP to DOWN-list (wheel y < 0)', () {
      // 1. Touchscreen 2-finger DOWN (dy > 0) -> natural scroll toward top of list (wheel y > 0)
      final downTouchTicks = TrackpadScrollMapper.mapTouchScrollTicks(
        fingerDeltaDy: 36.0,
        stepPx: 18.0,
        reverseScroll: false,
      );
      expect(downTouchTicks.ticks, greaterThan(0));

      // Touchscreen 2-finger UP (dy < 0) -> natural scroll toward bottom of list (wheel y < 0)
      final upTouchTicks = TrackpadScrollMapper.mapTouchScrollTicks(
        fingerDeltaDy: -36.0,
        stepPx: 18.0,
        reverseScroll: false,
      );
      expect(upTouchTicks.ticks, lessThan(0));

      // 2. External physical trackpad PointerPanZoomUpdateEvent: panDelta.dy > 0 on 2-finger down -> wheel y > 0
      final extDown = TrackpadScrollMapper.mapTrackpadPan(
        panDelta: const Offset(0.5, 24.0),
        remainder: Offset.zero,
        stepPx: 18.0,
        reverseScroll: false,
      );
      expect(extDown.wheelDy, greaterThan(0));
      expect(extDown.wheelDx, 0); // dominant-axis lock filters tiny X noise

      final extUp = TrackpadScrollMapper.mapTrackpadPan(
        panDelta: const Offset(0.2, -24.0),
        remainder: Offset.zero,
        stepPx: 18.0,
        reverseScroll: false,
      );
      expect(extUp.wheelDy, lessThan(0));

      // 3. External USB/BT combo keyboard-trackpad reporting as PointerScrollEvent(kind: mouse):
      // 2-finger DOWN -> scrollDelta.dy > 0 -> wheelDy > 0
      final comboDown = TrackpadScrollMapper.mapPointerScroll(
        scrollDelta: const Offset(0, 20.0),
        isTrackpadKind: false,
        reverseScroll: false,
      );
      expect(comboDown.wheelDy, greaterThan(0));

      // 4. Android TouchpadInputMapper ACTION_SCROLL (kind: trackpad):
      // 2-finger DOWN -> AXIS_VSCROLL > 0 -> Flutter scrollDelta.dy < 0 -> wheelDy > 0
      final tpScrollDown = TrackpadScrollMapper.mapPointerScroll(
        scrollDelta: const Offset(0, -20.0),
        isTrackpadKind: true,
        reverseScroll: false,
      );
      expect(tpScrollDown.wheelDy, greaterThan(0));

      // 5. User toggle reverseScroll = true flips polarity cleanly across all paths
      final reversed = TrackpadScrollMapper.mapTrackpadPan(
        panDelta: const Offset(0, 24.0),
        remainder: Offset.zero,
        stepPx: 18.0,
        reverseScroll: true,
      );
      expect(reversed.wheelDy, lessThan(0));
    });
  });

  group('CursorShapeCache & StreamQualityPlanner', () {
    test('retains cursor shapes across cursor_id switches and only disposes on LRU eviction', () {
      final disposed = <String>[];
      final cache = CursorShapeCache<String>(
        maxEntries: 3,
        onDispose: disposed.add,
      );

      cache.put(id: 'arrow', image: 'img_arrow', hotspot: const Offset(0, 0));
      cache.put(id: 'ibeam', image: 'img_ibeam', hotspot: const Offset(4, 9));
      cache.put(id: 'hand', image: 'img_hand', hotspot: const Offset(6, 1));
      expect(disposed, isEmpty);
      expect(cache.activeEntry?.image, 'img_hand');

      // Windows sends {"name": "cursor_id", "id": "arrow"} when moving back to desktop
      final restored = cache.activate('arrow');
      expect(restored, isNotNull);
      expect(restored!.image, 'img_arrow');
      expect(restored.hotspot, const Offset(0, 0));
      expect(disposed, isEmpty);

      // Adding 4th shape evicts LRU ('ibeam'), never active ('arrow')
      cache.put(id: 'resize_ew', image: 'img_resize', hotspot: const Offset(8, 8));
      expect(disposed, ['img_ibeam']);
      expect(cache.contains('arrow'), isTrue);
    });

    test('drives hardware AMediaCodec bitrates over 200M cloud relay and LAN direct', () {
      final cloud60 = StreamQualityPlanner.resolve(
        preset: 'balanced',
        targetFps: 60,
        isLanDirect: false,
      );
      expect(cloud60.protocolMode, 'custom');
      expect(cloud60.customQuality, 38);
      expect(cloud60.customFps, 60);

      final cloudBest = StreamQualityPlanner.resolve(
        preset: 'best',
        targetFps: 90,
        isLanDirect: false,
      );
      expect(cloudBest.customQuality, 65);
      expect(cloudBest.customFps, 90);

      final lan120 = StreamQualityPlanner.resolve(
        preset: 'balanced',
        targetFps: 120,
        isLanDirect: true,
      );
      expect(lan120.protocolMode, 'custom');
      expect(lan120.customQuality, 52);
      expect(lan120.customFps, 120);

      final lan144 = StreamQualityPlanner.resolve(
        preset: 'balanced',
        targetFps: 144,
        isLanDirect: true,
      );
      expect(lan144.protocolMode, 'custom');
      expect(lan144.customQuality, 52);
      expect(lan144.customFps, 144);

      final lanClamped = StreamQualityPlanner.resolve(
        preset: 'balanced',
        targetFps: 240,
        isLanDirect: true,
      );
      expect(lanClamped.customFps, 144);

      final lanBest = StreamQualityPlanner.resolve(
        preset: 'best',
        targetFps: 90,
        isLanDirect: true,
      );
      expect(lanBest.customQuality, 80);
      expect(lanBest.customFps, 90);
    });

    test('decrypts Python-sealed zero-knowledge LAN direct hint and rejects wrong passwords', () {
      const pythonVector =
          'v1.0102030405060708.88c8c7e0bbf852712e1142cc6e0d6d8b2ce89a.5fb280d806917dd8ce1be0ce4251d3a6';
      final opened = LanHintCipher.open(
        blob: pythonVector,
        peerId: '160102674',
        password: 'FixtureOnlyPass42',
      );
      expect(opened, isNotNull);
      expect(opened!.host, '192.168.50.42');
      expect(opened.port, 21118);

      final wrongPw = LanHintCipher.open(
        blob: pythonVector,
        peerId: '160102674',
        password: 'WrongPassword',
      );
      expect(wrongPw, isNull);
    });
  });

  group('RemoteInboxResolver (One-Click Phone -> PC RemoteDesk文件收发)', () {
    test('resolves Desktop\\RemoteDesk文件收发 when Desktop exists and falls back to Home', () {
      final withDesktop = RemoteInboxResolver.resolveInboxDir(
        remoteHomePath: r'C:\Users\Kang',
        homeDirEntryNames: const ['Contacts', 'Desktop', 'Documents', 'Downloads'],
      );
      expect(withDesktop, r'C:\Users\Kang\Desktop\RemoteDesk文件收发');

      final withoutDesktop = RemoteInboxResolver.resolveInboxDir(
        remoteHomePath: r'C:\Users\Kang',
        homeDirEntryNames: const ['Documents', 'Downloads'],
      );
      expect(withoutDesktop, r'C:\Users\Kang\RemoteDesk文件收发');

      expect(
        RemoteInboxResolver.buildTargetFilePath(withDesktop, 'report.pdf'),
        r'C:\Users\Kang\Desktop\RemoteDesk文件收发\report.pdf',
      );

      // Regression: RustDesk sessionSendFiles uses isRemote == isRemoteToLocal!
      // Upload (Phone -> PC) MUST set isRemote: false; Download (PC -> Phone) MUST set isRemote: true!
      final uploadPlan = RemoteInboxResolver.planUploadToPc(
        localPhonePath: '/data/user/0/com.remotedesk.viewer/files/uploads/photo.jpg',
        remotePcFilePath: r'C:\Users\Kang\Desktop\RemoteDesk文件收发\photo.jpg',
      );
      expect(uploadPlan.isRemote, isFalse);
      expect(uploadPlan.path, '/data/user/0/com.remotedesk.viewer/files/uploads/photo.jpg');
      expect(uploadPlan.to, r'C:\Users\Kang\Desktop\RemoteDesk文件收发\photo.jpg');

      final downloadPlan = RemoteInboxResolver.planDownloadToPhone(
        remotePcFilePath: r'C:\Users\Kang\Desktop\RemoteDesk文件收发\notes.txt',
        localPhonePath: '/data/user/0/com.remotedesk.viewer/cache/notes.txt',
      );
      expect(downloadPlan.isRemote, isTrue);
      expect(downloadPlan.isDir, isFalse);
      expect(downloadPlan.path, r'C:\Users\Kang\Desktop\RemoteDesk文件收发\notes.txt');
      expect(downloadPlan.to, '/data/user/0/com.remotedesk.viewer/cache/notes.txt');

      final folderUploadPlan = RemoteInboxResolver.planUploadToPc(
        localPhonePath: '/data/user/0/com.remotedesk.viewer/files/uploads_dir/STM32Project',
        remotePcFilePath: r'C:\Users\Kang\Desktop\RemoteDesk文件收发\STM32Project',
        isDir: true,
      );
      expect(folderUploadPlan.isRemote, isFalse);
      expect(folderUploadPlan.isDir, isTrue);

      final folderDownloadPlan = RemoteInboxResolver.planDownloadToPhone(
        remotePcFilePath: r'C:\Users\Kang\Desktop\KeilWorkspace',
        localPhonePath: '/data/user/0/com.remotedesk.viewer/cache/rd_dir_101/KeilWorkspace',
        isDir: true,
      );
      expect(folderDownloadPlan.isRemote, isTrue);
      expect(folderDownloadPlan.isDir, isTrue);

      // Regression: uploading while viewing virtual drive root ('/' or '') routes safely into RemoteDesk文件收发
      final driveRootTarget = RemoteInboxResolver.resolveUploadTargetDir(
        currentDir: '/',
        remoteHomePath: r'C:\Users\Kang',
        homeDirEntryNames: const ['Desktop', 'Downloads'],
      );
      expect(driveRootTarget.dir, r'C:\Users\Kang\Desktop\RemoteDesk文件收发');
      expect(driveRootTarget.needsCreateDir, isTrue);
    });
  });

  group('EngineOptionsPlanner (Regression: never wipe custom server config)', () {
    test('builds per-key mainSetOption map preserving custom-rendezvous-server, relay-server, and key', () {
      final entries = RemoteDeskAppStore.buildEngineOptionEntries(
        serverHost: '203.0.113.10',
        serverRelay: '',
        serverKey: 'TestEd25519PubKey0123456789ABCDEF+/=========',
        preferredCodec: 'h265',
      );
      expect(entries['custom-rendezvous-server'], '203.0.113.10');
      expect(entries['relay-server'], '203.0.113.10');
      expect(entries['key'], 'TestEd25519PubKey0123456789ABCDEF+/=========');
      expect(entries['enable-hwcodec'], 'Y');
      expect(entries['codec-preference'], 'h265');
      expect(entries['stop-service'], 'Y');
    });

    testWidgets('retry after a missing peer ID dials the recovered node', (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, (_) async => null);
      final bridge = _SessionRouteBridge();
      final failedHosts = <String>[];
      final controller = RemoteSessionController(
        bridge: bridge,
        peerId: '123456789',
        password: '',
        trackpadSensitivity: 1,
        recoverPeerRoute: (failedHost) async {
          failedHosts.add(failedHost);
          bridge.host = 'shanghai.test';
          return true;
        },
      );
      try {
        await controller.start();
        bridge.events.add(const RdEventJson(
          '{"name":"msgbox","type":"error","title":"Connection Error","text":"ID does not exist"}',
        ));
        await tester.pump();
        expect(controller.errorText, contains('当前节点'));
        await controller.reconnect();
        await controller.reconnect();
        expect(failedHosts, ['beijing.test']);
        expect(bridge.dialedHosts, ['beijing.test', 'shanghai.test', 'shanghai.test']);
      } finally {
        await controller.disconnect();
        controller.dispose();
        await bridge.events.close();
        messenger.setMockMethodCallHandler(RemoteSessionController.hostChannel, null);
      }
    });

    test('translates rendezvous TCP connect errors into clear VPN/campus-portal Chinese guidance', () {
      final vpnMsg = RemoteSessionController.translateSessionError(
        'Failed to connect to 203.0.113.10:21116: Please try later',
        hasInternet: true,
        vpnActive: true,
      );
      expect(vpnMsg, contains('Clash'));
      expect(vpnMsg, contains('将当前云节点设为直连'));

      final campusNoVpnMsg = RemoteSessionController.translateSessionError(
        'Failed to connect to relay server',
        hasInternet: true,
        vpnActive: false,
      );
      expect(campusNoVpnMsg, isNot(contains('Clash')));
      expect(campusNoVpnMsg, contains('校园网'));

      final offlineMsg = RemoteSessionController.translateSessionError(
        'Failed to connect to 203.0.113.10:21116: Please try later',
        hasInternet: false,
      );
      expect(offlineMsg, contains('网页登录认证'));
    });
  });

  group('Exclusive Mouse Mode & Encrypted Windows Unlock Vault (v3.8)', () {
    test('CapturedMouseMapper maps relative motion, 5-button parity, and mouse wheel detents', () {
      const remote = Size(1920, 1200);
      final moved = CapturedMouseMapper.applyRelativeDelta(
        current: const Offset(960, 600),
        delta: const Offset(120, -50),
        remoteSize: remote,
        sensitivity: 1.5,
      );
      expect(moved, const Offset(1140, 525));

      final clamped = CapturedMouseMapper.applyRelativeDelta(
        current: const Offset(1915, 5),
        delta: const Offset(50, -50),
        remoteSize: remote,
        sensitivity: 1.0,
      );
      expect(clamped, const Offset(1919, 0));

      // Physical mouse wheel DOWN (vscroll < 0) -> page scrolls DOWN (wheelDy < 0)
      final downStep = CapturedMouseMapper.mapCapturedScroll(vscroll: -1.0, hscroll: 0.0);
      expect(downStep.wheelDy, -1);

      // High-res micro-steps accumulate smoothly and reset carry immediately on direction reversal
      final micro1 = CapturedMouseMapper.mapCapturedScroll(vscroll: 0.6, hscroll: 0.0);
      expect(micro1.wheelDy, 0);
      final micro2 = CapturedMouseMapper.mapCapturedScroll(
        vscroll: 0.6,
        hscroll: 0.0,
        carryY: micro1.carryYOut,
      );
      expect(micro2.wheelDy, 1);

      final reversed = CapturedMouseMapper.mapCapturedScroll(
        vscroll: -1.0,
        hscroll: 0.0,
        carryY: 0.8,
      );
      expect(reversed.wheelDy, -1);

      // Uncaptured Flutter scroll in Mouse mode: rawDy > 0 (wheel down) -> wheelDy = -1
      final flutterDown = CapturedMouseMapper.mapPhysicalMouseFlutterScroll(
        scrollDelta: const Offset(0, 48),
      );
      expect(flutterDown.wheelDy, -1);

      expect(
        HardwareInputMapper.isToggleMouseCaptureShortcut(
          usbHidUsage: 0x00070010,
          logicalKeyId: 0x6d,
          keyLabel: 'M',
          isDown: true,
          isRepeat: false,
          ctrlPressed: true,
          altPressed: true,
        ),
        isTrue,
      );
      expect(PointerInputMode.fromKey('mouse'), PointerInputMode.mouse);
    });

    test('LocalPinVault seals Windows lock-screen PIN/password without plaintext and rejects tampering', () {
      final secret = LocalPinVault.generateSecretHex();
      const pin = 'Win@2026#解锁';
      final token = LocalPinVault.seal(
        plainPin: pin,
        peerId: '160102674',
        vaultSecretHex: secret,
        nonceHex: 'aabbccddeeff001122334455',
      );
      expect(token.startsWith('v1:'), isTrue);
      expect(token.contains('Win@2026'), isFalse);

      final opened = LocalPinVault.open(
        token: token,
        peerId: '160102674',
        vaultSecretHex: secret,
      );
      expect(opened, pin);

      expect(
        LocalPinVault.open(
          token: token,
          peerId: '999999999',
          vaultSecretHex: secret,
        ),
        isEmpty,
      );
      expect(
        LocalPinVault.open(
          token: '${token.substring(0, token.length - 2)}ff',
          peerId: '160102674',
          vaultSecretHex: secret,
        ),
        isEmpty,
      );
    });

    test('parseGateAuthority normalizes URLs, ports, and IPv6 literals cleanly', () {
      expect(
        RemoteDeskAppStore.parseGateAuthority('203.0.113.10'),
        '203.0.113.10:21120',
      );
      expect(
        RemoteDeskAppStore.parseGateAuthority('http://203.0.113.10:21116/api'),
        '203.0.113.10:21120',
      );
      expect(
        RemoteDeskAppStore.parseGateAuthority('https://[2408:8207::1]:21116', gatePort: 21130),
        '[2408:8207::1]:21130',
      );
      expect(
        RemoteDeskAppStore.parseGateAuthority('2408:8207::1'),
        '[2408:8207::1]:21120',
      );

      final proof = RemoteSessionController.computePeerPowerProof(
        peerId: '511-222-333',
        password: 'TufSecret99',
        action: 'screen_off',
        tsSec: 1796626800,
      );
      expect(proof.length, 64);
      expect(
        proof,
        RemoteSessionController.computePeerPowerProof(
          peerId: '511222333',
          password: 'TufSecret99',
          action: 'SCREEN_OFF',
          tsSec: 1796626800,
        ),
      );

      // v4.0 Peer Hub HMAC proof & semantic version comparison tests
      final hubProof = RemoteSessionController.computePeerHubProof(
        peerId: '622-333-444',
        password: 'HubPass88',
        tsSec: 1796650000,
      );
      expect(hubProof.length, 64);
      expect(
        hubProof,
        RemoteSessionController.computePeerHubProof(
          peerId: '622333444',
          password: 'HubPass88',
          tsSec: 1796650000,
        ),
      );
      expect(RemoteSessionController.isNewerVersion('4.0.1', '4.0.0'), isTrue);
      expect(RemoteSessionController.isNewerVersion('v4.1.0', '4.0.0'), isTrue);
      expect(RemoteSessionController.isNewerVersion('4.0.0', '4.0.0'), isFalse);
      expect(RemoteSessionController.isNewerVersion('3.9.4', '4.0.0'), isFalse);

      // Verify dynamic PackageManager installedAppVersion immediately suppresses update prompt when up to date
      final prevInstalled = RemoteSessionController.installedAppVersion;
      try {
        RemoteSessionController.installedAppVersion = '4.0.1';
        expect(RemoteSessionController.isNewerVersion('4.0.2'), isTrue);
        RemoteSessionController.installedAppVersion = '4.0.2';
        expect(RemoteSessionController.isNewerVersion('4.0.2'), isFalse);
        expect(RemoteSessionController.isNewerVersion('4.0.1'), isFalse);
      } finally {
        RemoteSessionController.installedAppVersion = prevInstalled;
      }

      final parsedMsg = PeerHubMessage.fromJson({
        'id': 'm_1',
        'sender': 'pc',
        'sender_name': 'LAPTOP',
        'kind': 'archive',
        'file_name': 'demo.zip',
        'file_size': 2048,
        'rel_path': 'demo.zip',
        'ts': 1796650001.5,
      });
      expect(parsedMsg.kind, 'archive');
      expect(parsedMsg.fileName, 'demo.zip');
      expect(parsedMsg.fileSize, 2048);

      // Domestic 200M IPA URL derivation from domestic APK token URL
      expect(
        HomeScreen.deriveDomesticIpaUrl(
          apkUrl: 'http://198.51.100.20:21120/download/mobile/4.3.2/RemoteDesk.apk?t=abcdef0123456789abcdef01',
          ipaUrl: 'https://github.com/kang333666/remotedesk-ipad/releases/download/v4.3.2/RemoteDesk.ipa',
        ),
        'http://198.51.100.20:21120/download/RemoteDesk.ipa?t=abcdef0123456789abcdef01',
      );
      expect(
        HomeScreen.deriveDomesticIpaUrl(
          apkUrl: 'http://203.0.113.30:21120/download/RemoteDesk.apk?t=11223344556677889900aabb',
          ipaUrl: '',
        ),
        'http://203.0.113.30:21120/download/RemoteDesk.ipa?t=11223344556677889900aabb',
      );
    });

    test('v4.3.4 scroll scaling, direction reversal, sticky vkName, lanIp query, and normalizeServerHost', () {
      // Mouse wheel notch (120px) stays crisp (1 detent), while trackpad flicks scale proportionally
      final wheelNotch = TrackpadScrollMapper.mapPointerScroll(
        scrollDelta: const Offset(0, 120.0),
        isTrackpadKind: false,
      );
      expect(wheelNotch.wheelDy, 1);
      final tpMicro = TrackpadScrollMapper.mapPointerScroll(
        scrollDelta: const Offset(0, 4.0),
        isTrackpadKind: true,
      );
      final tpSmall = TrackpadScrollMapper.mapPointerScroll(
        scrollDelta: const Offset(0, 32.0),
        isTrackpadKind: true,
      );
      final tpFast = TrackpadScrollMapper.mapPointerScroll(
        scrollDelta: const Offset(0, 128.0),
        isTrackpadKind: true,
      );
      expect(tpMicro.wheelDy, 0);
      expect(tpSmall.wheelDy, -1);
      expect(tpFast.wheelDy.abs(), greaterThan(tpSmall.wheelDy.abs()));

      // v5.0.0 pre-release semver sorting + scoped proof_v2
      expect(RemoteSessionController.isNewerVersion('5.0.0', '5.0.0-beta.1'), isTrue);
      expect(RemoteSessionController.isNewerVersion('5.0.0-beta.1', '5.0.0'), isFalse);
      expect(RemoteSessionController.isNewerVersion('5.0.0.0', '5.0.0'), isFalse);
      final pList = RemoteSessionController.computePeerHubProofV2(
        peerId: '123456789',
        password: 'pw',
        actionScope: 'hub_list',
        tsSec: 1700000000,
      );
      final pClear = RemoteSessionController.computePeerHubProofV2(
        peerId: '123456789',
        password: 'pw',
        actionScope: 'hub_clear',
        tsSec: 1700000000,
      );
      expect(pList, isNot(equals(pClear)));

      // Direction reversal discards stale carry immediately
      final reversedCarry = TrackpadScrollMapper.mapTrackpadPan(
        panDelta: const Offset(0, -10.0),
        remainder: const Offset(0, 17.0),
        stepPx: 18.0,
      );
      expect(reversedCarry.remainderOut.dy, lessThan(0));

      // Sticky modifiers require vkName on usbHidMap plans
      final keyA = HardwareInputMapper.planKeyEvent(
        usbHidUsage: 0x00070004,
        logicalKeyId: 0x00000061,
        keyLabel: 'A',
        character: 'a',
        isDown: true,
        isRepeat: false,
        ctrlPressed: false,
      );
      expect(keyA.mode, HardwareKeyMode.usbHidMap);
      expect(keyA.vkName, isNotEmpty);

      // rdpair:// query branch preserves lan IP
      final parsed = PairingConfigParser.parse(
        'rdpair://connect?host=198.51.100.10&key=PUBKEY&id=123456789&pw=abc&lan=192.168.1.25',
      );
      expect(parsed?.lanIp, '192.168.1.25');

      // normalizeServerHost strips userinfo, query, and fragment
      expect(
        RemoteDeskAppStore.normalizeServerHost('https://user:pass@198.51.100.10:21120/path?x=1#frag'),
        '198.51.100.10:21120',
      );

      // Negative protobuf varint length never crashes RdClipboardCodec
      expect(
        () => RdClipboardCodec.decodeMultiClipboards(
          Uint8List.fromList([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F]),
        ),
        returnsNormally,
      );
    });

    test('v5.0.0 scroll carry reversal, mouse wheel scaling, and pointer scroll carry', () {
      // Touch scroll direction reversal resets carry immediately
      final touchRev = TrackpadScrollMapper.mapTouchScrollTicks(
        fingerDeltaDy: -6.0,
        carryIn: 17.0,
        stepPx: 18.0,
      );
      expect(touchRev.ticks, 0);
      expect(touchRev.carryOut, closeTo(-6.0, 0.001));

      // Physical mouse fast spin scales smoothly up to 2 detents
      final mouseSlow = CapturedMouseMapper.mapPhysicalMouseFlutterScroll(
        scrollDelta: const Offset(0, 100),
      );
      expect(mouseSlow.wheelDy, -1);
      final mouseFast = CapturedMouseMapper.mapPhysicalMouseFlutterScroll(
        scrollDelta: const Offset(0, 220),
      );
      expect(mouseFast.wheelDy, -2);

      // Trackpad micro-deltas accumulate across calls without dropping
      final s1 = TrackpadScrollMapper.mapPointerScrollWithCarry(
        scrollDelta: const Offset(0, -16),
        remainderIn: Offset.zero,
        isTrackpadKind: true,
      );
      expect(s1.wheelDy, 0);
      final s2 = TrackpadScrollMapper.mapPointerScrollWithCarry(
        scrollDelta: const Offset(0, -16),
        remainderIn: s1.remainderOut,
        isTrackpadKind: true,
      );
      expect(s2.wheelDy, 1);

      // Direction reversal discards stale carry immediately
      final sRev = TrackpadScrollMapper.mapPointerScrollWithCarry(
        scrollDelta: const Offset(0, 10),
        remainderIn: const Offset(0, -25),
        isTrackpadKind: true,
      );
      expect(sRev.wheelDy, 0);
      expect(sRev.remainderOut.dy, closeTo(10.0, 0.001));
    });

    test('v5.0.1 LoopbackRelayGuard forwards 127.0.0.1 relay traffic for same-NAT campus hosts', () async {
      expect(LoopbackRelayGuard.extractUpstreamHost('http://198.51.100.20:21120/api'), '198.51.100.20');
      expect(LoopbackRelayGuard.extractUpstreamHost('[2408:8207::1]:21116'), '2408:8207::1');
      expect(LoopbackRelayGuard.extractUpstreamHost('127.0.0.1:21116'), isEmpty);
      expect(LoopbackRelayGuard.extractUpstreamHost('localhost'), isEmpty);

      final upstreamEcho = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      upstreamEcho.listen((sock) {
        sock.listen((data) async {
          sock.add(utf8.encode('HBBR_OK:${utf8.decode(data)}'));
          await sock.flush();
          await sock.close();
        }, onError: (_) {}, onDone: () => sock.destroy());
      });

      final guard = LoopbackRelayGuard(
        localHbbsPort: 0,
        localHbbrPort: 0,
        allowLoopbackUpstreamForTest: true,
      );
      try {
        await guard.pointToServer(
          '127.0.0.1',
          upstreamHbbsPort: upstreamEcho.port,
          upstreamHbbrPort: upstreamEcho.port,
        );
        expect(guard.boundHbbrPort, greaterThan(0));

        final client = await Socket.connect(InternetAddress.loopbackIPv4, guard.boundHbbrPort);
        client.add(utf8.encode('UUID_RELAY_HANDSHAKE'));
        final echoed = await utf8.decoder.bind(client).join().timeout(const Duration(seconds: 3));
        expect(echoed, 'HBBR_OK:UUID_RELAY_HANDSHAKE');
        client.destroy();
      } finally {
        await guard.stop();
        await upstreamEcho.close();
      }
    });
  });
}
