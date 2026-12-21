import 'collapsible_session_toolbar.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../core/hardware_input_mapper.dart';
import '../core/input_math.dart';
import '../core/peer_store.dart';
import '../session/remote_session_controller.dart';
import 'file_transfer_sheet.dart';
import 'glass_widgets.dart';

class RemoteSessionScreen extends StatefulWidget {
  final RemoteDeskAppStore store;
  final String peerId;
  final String initialPassword;
  final String peerTitle;
  final Future<bool> Function(String failedHost)? recoverPeerRoute;

  const RemoteSessionScreen({
    super.key,
    required this.store,
    required this.peerId,
    required this.initialPassword,
    required this.peerTitle,
    this.recoverPeerRoute,
  });

  @override
  State<RemoteSessionScreen> createState() => _RemoteSessionScreenState();
}

class _RemoteSessionScreenState extends State<RemoteSessionScreen>
    with WidgetsBindingObserver {
  late final RemoteSessionController ctl;

  // Dedicated focus nodes so external physical keyboard goes straight to PC
  final FocusNode _canvasFocusNode = FocusNode(debugLabel: 'RemoteCanvasFocus');
  final FocusNode _imeFocusNode = FocusNode(debugLabel: 'SoftImeFocus');
  final FocusNode _pwFocusNode = FocusNode(debugLabel: 'PasswordFocus');

  // Viewport Zoom & Pan
  double _zoom = 1.0;
  Offset _pan = Offset.zero;
  double _baseScaleStart = 1.0;
  Offset _lastFocalPoint = Offset.zero;

  // Multi-touch & Trackpad Drag Tracking (finger touch only)
  int _activeTouchPointers = 0;
  int _maxTouchPointersInGesture = 0;
  DateTime _gestureDownAt = DateTime.now();
  double _gestureTravel = 0.0;
  double _wheelCarry = 0.0;
  DateTime _lastSingleTapAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _trackpadDraggingLeft = false;

  // Floating UI & Keyboard Dock (scoped notifiers avoid full-screen rebuilds on drag/dim/pinch)
  final ValueNotifier<Offset> _pillOffsetNotifier = ValueNotifier<Offset>(const Offset(14, 12));
  final ValueNotifier<bool> _pillIdleNotifier = ValueNotifier<bool>(false);
  Timer? _idleTimer;
  bool _showKeyboardDock = false;
  bool _showFnRow = false;
  double _kbScale = 1.0;
  double _kbPosX = 0.5;
  double _kbPosY = 1.0;
  final GlobalKey _kbDockKey = GlobalKey();
  Size _kbLastRenderedSize = const Size(620, 180);
  double _trackpadBaseZoom = 1.0;
  String _dismissedSpectatorSig = '';
  bool _reauthPwVisible = false;
  String _orientationMode = 'landscape';
  DateTime _lastBackPressAt = DateTime.fromMillisecondsSinceEpoch(0);
  final TextEditingController _imeTextCtl = TextEditingController();
  final TextEditingController _reauthPwCtl = TextEditingController();

  // Scheme B: In-Session Hub Unread Badge & Floating PC->Tablet Incoming Banner
  bool _hubBaselineReady = false;
  bool _isHubSheetOpen = false;
  double _lastSeenHubTs = 0.0;
  double _lastAnnouncedHubTs = 0.0;
  PeerHubMessage? _incomingPcHubBanner;
  Timer? _hubBannerHideTimer;
  bool _forceClosingHandled = false;
  bool _exitingSession = false;
  ModalRoute<dynamic>? _ownRoute;

  @override
  void initState() {
    super.initState();
    _kbScale = widget.store.keyboardDockScale;
    _kbPosX = widget.store.keyboardDockPosX;
    _kbPosY = widget.store.keyboardDockPosY;
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    RemoteSessionController.hostChannel.invokeMethod('setOrientation', 'landscape');
    final savedPeer = widget.store.computers
        .where((c) => c.id == widget.peerId)
        .firstOrNull;
    ctl = RemoteSessionController(
      bridge: widget.store.bridge,
      peerId: widget.peerId,
      password: widget.initialPassword,
      savedLanIp: savedPeer?.lanIp ?? '',
      mobileAccessCode: widget.store.mobileAccessCode,
      mobileClientUid: widget.store.clientUid,
      mobileDeviceName: widget.store.deviceModelName,
      initialInputMode: widget.store.inputMode,
      trackpadSensitivity: widget.store.trackpadSensitivity,
      mouseSensitivity: widget.store.mouseSensitivity,
      preferredCodec: widget.store.preferredCodec,
      targetFps: widget.store.targetFps,
      reverseScroll: widget.store.reverseScroll,
      ensureServerReady: widget.store.syncAllEngineOptions,
      recoverPeerRoute: widget.recoverPeerRoute,
      refreshNodeAuthorization: (host) async =>
          (await widget.store.authorizeRemoteNode(
            host,
            appVer: RemoteSessionController.installedAppVersion,
          ))
              .ok,
      onUiNotice: _showToast,
      onMobileAuthRevoked: (reason) {
        unawaited(widget.store.markMobileAccessRevoked(reason));
      },
      onSessionForceClosed: _handleCoordinatorForceClose,
      onLanIpDiscovered: (ip) async {
        await widget.store.upsertComputer(
          id: widget.peerId,
          password: ctl.password.isNotEmpty ? ctl.password : widget.initialPassword,
          name: widget.peerTitle,
          lanIp: ip,
        );
      },
    );
    HardwareKeyboard.instance.addHandler(_onGlobalHardwareKeyEvent);
    ctl.hubVersionNotifier.addListener(_onSessionHubCheck);
    ctl.start();
    unawaited(
      ctl.fetchHubMessages(silent: true).then((ok) {
        if (!mounted || !ok) return;
        _hubBaselineReady = true;
        if (ctl.hubMessages.isNotEmpty) {
          _lastSeenHubTs = ctl.hubMessages.last.ts;
          _lastAnnouncedHubTs = _lastSeenHubTs;
        }
      }),
    );
    _bumpPillActivity();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !ctl.waitingPassword) {
        _canvasFocusNode.requestFocus();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ownRoute ??= ModalRoute.of(context);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onGlobalHardwareKeyEvent);
    ctl.hubVersionNotifier.removeListener(_onSessionHubCheck);
    _idleTimer?.cancel();
    _hubBannerHideTimer?.cancel();
    _pillOffsetNotifier.dispose();
    _pillIdleNotifier.dispose();
    _canvasFocusNode.dispose();
    _imeFocusNode.dispose();
    _pwFocusNode.dispose();
    _imeTextCtl.dispose();
    _reauthPwCtl.dispose();
    ctl.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      ctl.onAppPaused();
    } else if (state == AppLifecycleState.resumed) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      unawaited(ctl.onAppResumed());
    }
  }

  bool _onGlobalHardwareKeyEvent(KeyEvent event) {
    if (!mounted) return false;
    if (ctl.waitingPassword || _pwFocusNode.hasFocus) {
      if (event is KeyUpEvent && ctl.isRemoteHardwareKeyPressed(event)) {
        ctl.handleHardwareKeyEvent(event);
      }
      return false;
    }
    if (_imeFocusNode.hasFocus) {
      final imeIdle = _imeTextCtl.text.isEmpty && !_imeTextCtl.value.composing.isValid;
      if (imeIdle &&
          HardwareInputMapper.isRemoteNavigationKey(
            usbHidUsage: event.physicalKey.usbHidUsage,
            logicalKeyId: event.logicalKey.keyId,
            keyLabel: event.logicalKey.keyLabel,
          )) {
        final navRes = ctl.handleHardwareKeyEvent(event);
        return navRes == KeyEventResult.handled;
      }
      if (event is KeyUpEvent && ctl.isRemoteHardwareKeyPressed(event)) {
        ctl.handleHardwareKeyEvent(event);
      }
      return false;
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
      return false;
    }
    final res = ctl.handleHardwareKeyEvent(event);
    return res == KeyEventResult.handled;
  }

  void _ensureCanvasFocus() {
    if (_imeFocusNode.hasFocus) {
      _imeFocusNode.unfocus();
    }
    if (!ctl.waitingPassword && !_canvasFocusNode.hasFocus) {
      _canvasFocusNode.requestFocus();
    }
    if (ctl.connected && ctl.pointerCapturePausedForUi) {
      unawaited(ctl.resumePointerCaptureAfterUi());
    }
  }

  void _bumpPillActivity() {
    _idleTimer?.cancel();
    if (_pillIdleNotifier.value && mounted) {
      _pillIdleNotifier.value = false;
    }
    _idleTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && !_showKeyboardDock) {
        _pillIdleNotifier.value = true;
      }
    });
  }

  void _showToast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(
            msg,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xF20D1F36),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Color(0x665EEAD4)),
          ),
          duration: const Duration(milliseconds: 1800),
        ),
      );
  }

  bool _isHardwarePointer(PointerEvent e) {
    return e.kind == ui.PointerDeviceKind.mouse ||
        e.kind == ui.PointerDeviceKind.trackpad ||
        e.kind == ui.PointerDeviceKind.stylus;
  }

  void _onPointerHover(PointerHoverEvent e, RemoteCanvasLayout layout) {
    if (!_isHardwarePointer(e) && e.kind == ui.PointerDeviceKind.touch) return;
    final pos = layout.viewportToRemote(e.localPosition);
    ctl.onHardwarePointerHoverOrMove(pos, e.buttons);
  }

  void _onPointerDown(PointerDownEvent e, RemoteCanvasLayout layout) {
    _ensureCanvasFocus();
    if (_isHardwarePointer(e)) {
      final pos = layout.viewportToRemote(e.localPosition);
      ctl.onHardwarePointerDown(pos, e.buttons);
      return;
    }

    ctl.onTouchActivated();
    _activeTouchPointers++;
    if (_activeTouchPointers > _maxTouchPointersInGesture) {
      _maxTouchPointersInGesture = _activeTouchPointers;
    }
    if (_activeTouchPointers == 1) {
      _gestureDownAt = DateTime.now();
      _gestureTravel = 0.0;
      if (!ctl.directTouchMode) {
        final sinceLastTap = DateTime.now().difference(_lastSingleTapAt).inMilliseconds;
        if (sinceLastTap < 280) {
          _trackpadDraggingLeft = true;
          HapticFeedback.selectionClick();
          ctl.mouseDown('left');
        }
      }
    }
  }

  void _onPointerMove(PointerMoveEvent e, RemoteCanvasLayout layout) {
    if (_isHardwarePointer(e)) {
      final pos = layout.viewportToRemote(e.localPosition);
      ctl.onHardwarePointerHoverOrMove(pos, e.buttons);
    }
  }

  void _onPointerUp(PointerUpEvent e, RemoteCanvasLayout layout) {
    if (_isHardwarePointer(e)) {
      final pos = layout.viewportToRemote(e.localPosition);
      ctl.onHardwarePointerUp(pos, e.buttons);
      return;
    }

    _activeTouchPointers = (_activeTouchPointers - 1).clamp(0, 10);
    if (_activeTouchPointers == 0) {
      final elapsedMs = DateTime.now().difference(_gestureDownAt).inMilliseconds;
      if (_trackpadDraggingLeft) {
        _trackpadDraggingLeft = false;
        ctl.mouseUp('left');
      } else if (_maxTouchPointersInGesture == 2 &&
          elapsedMs < 280 &&
          _gestureTravel < 24.0 &&
          !ctl.directTouchMode) {
        HapticFeedback.mediumImpact();
        ctl.clickAt(ctl.cursorPosition, button: 'right');
      } else if (_maxTouchPointersInGesture == 1 &&
          elapsedMs < 240 &&
          _gestureTravel < 12.0) {
        if (ctl.directTouchMode) {
          final pos = layout.viewportToRemote(e.localPosition);
          ctl.clickAt(pos, button: 'left');
        } else {
          _lastSingleTapAt = DateTime.now();
          ctl.clickAt(ctl.cursorPosition, button: 'left');
        }
      }
      _maxTouchPointersInGesture = 0;
    }
  }

  void _onPointerCancel(PointerCancelEvent e, RemoteCanvasLayout layout) {
    if (_isHardwarePointer(e)) {
      final pos = layout.viewportToRemote(e.localPosition);
      ctl.onHardwarePointerCancel(pos);
      return;
    }
    _activeTouchPointers = (_activeTouchPointers - 1).clamp(0, 10);
    if (_activeTouchPointers == 0) {
      if (_trackpadDraggingLeft) {
        _trackpadDraggingLeft = false;
        ctl.mouseUp('left');
      }
      _maxTouchPointersInGesture = 0;
    }
  }

  void _onScaleStart(ScaleStartDetails d) {
    _baseScaleStart = _zoom;
    _lastFocalPoint = d.localFocalPoint;
    _wheelCarry = 0.0;
  }

  Offset _clampPanForZoom(Offset rawPan, Size viewport, double zoom) {
    if (zoom <= 1.01) return Offset.zero;
    final maxPanX = (viewport.width * (zoom - 1.0) * 0.55).clamp(0.0, 4096.0);
    final maxPanY = (viewport.height * (zoom - 1.0) * 0.55).clamp(0.0, 4096.0);
    return Offset(
      rawPan.dx.clamp(-maxPanX, maxPanX),
      rawPan.dy.clamp(-maxPanY, maxPanY),
    );
  }

  void _onScaleUpdate(ScaleUpdateDetails d, RemoteCanvasLayout layout) {
    final focalDelta = d.localFocalPoint - _lastFocalPoint;
    _lastFocalPoint = d.localFocalPoint;
    _gestureTravel += focalDelta.distance;

    if (d.pointerCount >= 2) {
      if (_trackpadDraggingLeft) {
        _trackpadDraggingLeft = false;
        ctl.mouseUp('left');
      }
      if ((d.scale - 1.0).abs() > 0.06) {
        setState(() {
          final prevZoom = _zoom;
          final nextZoom = (_baseScaleStart * d.scale).clamp(1.0, 4.5);
          if (nextZoom <= 1.01) {
            _zoom = 1.0;
            _pan = Offset.zero;
          } else {
            final center = Offset(layout.viewport.width / 2.0, layout.viewport.height / 2.0);
            final ratio = prevZoom > 0.001 ? (nextZoom / prevZoom) : 1.0;
            final focalFromCenter = d.localFocalPoint - center;
            final anchored = focalFromCenter - (focalFromCenter - _pan) * ratio + focalDelta;
            _zoom = nextZoom;
            _pan = _clampPanForZoom(anchored, layout.viewport, nextZoom);
          }
        });
      } else if (!ctl.directTouchMode) {
        final scrollRes = TrackpadScrollMapper.mapTouchScrollTicks(
          fingerDeltaDy: focalDelta.dy,
          carryIn: _wheelCarry,
          stepPx: 18.0,
          reverseScroll: ctl.reverseScroll,
        );
        _wheelCarry = scrollRes.carryOut;
        if (scrollRes.ticks != 0) {
          ctl.scrollWheel(scrollRes.ticks);
        }
      } else {
        setState(() => _pan = _clampPanForZoom(_pan + focalDelta, layout.viewport, _zoom));
      }
      return;
    }

    if (ctl.directTouchMode) {
      if (_zoom > 1.02) {
        setState(() => _pan = _clampPanForZoom(_pan + focalDelta, layout.viewport, _zoom));
      } else {
        final pos = layout.viewportToRemote(d.localFocalPoint);
        ctl.moveCursorTo(pos);
      }
    } else {
      final nextPos = RemoteInputMath.applyTrackpadDelta(
        current: ctl.cursorPosition,
        fingerDelta: focalDelta / math.max(1.0, _zoom),
        remoteSize: ctl.currentRemoteSize,
        sensitivity: ctl.trackpadSensitivity,
      );
      ctl.moveCursorTo(nextPos);

      if (_zoom > 1.02) {
        final viewCur = layout.remoteToViewport(nextPos);
        const margin = 48.0;
        double dx = 0, dy = 0;
        if (viewCur.dx < margin) dx = margin - viewCur.dx;
        if (viewCur.dx > layout.viewport.width - margin) {
          dx = (layout.viewport.width - margin) - viewCur.dx;
        }
        if (viewCur.dy < margin) dy = margin - viewCur.dy;
        if (viewCur.dy > layout.viewport.height - margin) {
          dy = (layout.viewport.height - margin) - viewCur.dy;
        }
        if (dx != 0 || dy != 0) {
          setState(() => _pan = _clampPanForZoom(_pan + Offset(dx * 0.5, dy * 0.5), layout.viewport, _zoom));
        }
      }
    }
  }

  Future<void> _quickManualRefresh() async {
    _bumpPillActivity();
    ctl.releaseAllRemoteInputs();
    _showToast('正在秒刷重建画面与操控通道...');
    await ctl.reconnect(reason: '正在秒刷画面与操控通道...');
    if (mounted) {
      _ensureCanvasFocus();
    }
  }

  Future<void> _quickImportPhoneFiles() async {
    _bumpPillActivity();
    ctl.releaseAllRemoteInputs();
    await ctl.pausePointerCaptureForUi();
    if (!mounted) return;

    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        decoration: const BoxDecoration(
          color: Color(0xF507101E),
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
          border: Border(top: BorderSide(color: GlacierColors.glassBorder)),
        ),
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '发送到电脑桌面『RemoteDesk文件收发』',
                style: TextStyle(color: GlacierColors.ink, fontSize: 15, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              const Text(
                '像 U 盘一样支持任意格式文件、压缩包 (.zip/.rar/.7z) 或整个文件夹递归发送',
                style: TextStyle(color: GlacierColors.muted, fontSize: 12),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: GlacierColors.accent,
                        foregroundColor: GlacierColors.accentInk,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      onPressed: () => safePopRoute(ctx, 'files'),
                      icon: const Icon(Icons.file_present_rounded, size: 18),
                      label: const Text('选文件 / 压缩包（可多选）', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF38BDF8),
                        foregroundColor: const Color(0xFF041322),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      onPressed: () => safePopRoute(ctx, 'folder'),
                      icon: const Icon(Icons.drive_folder_upload_rounded, size: 18),
                      label: const Text('选整个文件夹发送', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (!mounted) return;
    if (choice == 'files') {
      final count = await ctl.importPhoneFilesToPcInbox();
      if (mounted && count > 0) {
        _showToast('正在发送 $count 个文件到电脑『RemoteDesk文件收发』...');
      }
    } else if (choice == 'folder') {
      final ok = await ctl.importPhoneFolderToPcInbox();
      if (mounted && ok) {
        _showToast('正在发送整个文件夹到电脑『RemoteDesk文件收发』...');
      }
    }
    _ensureCanvasFocus();
  }

  Future<void> _requestExitSession({String? forceCloseReason}) async {
    if (_exitingSession) return;
    _exitingSession = true;
    _forceClosingHandled = true;
    _idleTimer?.cancel();
    _hubBannerHideTimer?.cancel();
    _imeFocusNode.unfocus();
    _pwFocusNode.unfocus();
    _canvasFocusNode.unfocus();

    final messenger = mounted ? ScaffoldMessenger.maybeOf(context) : null;
    final nav = mounted ? Navigator.maybeOf(context) : null;
    final targetRoute = _ownRoute ?? (mounted ? ModalRoute.of(context) : null);

    // Unmount Texture(textureId) on a rendered frame BEFORE native SurfaceTexture/CVPixelBuffer releases.
    ctl.detachVideoSurfaceFromUi();
    if (mounted) {
      setState(() {
        _showKeyboardDock = false;
      });
      SchedulerBinding.instance.ensureVisualUpdate();
      await SchedulerBinding.instance.endOfFrame.timeout(
        const Duration(milliseconds: 48),
        onTimeout: () {},
      );
    }

    try {
      await ctl.disconnect().timeout(
        const Duration(milliseconds: 2200),
        onTimeout: () {},
      );
    } catch (_) {}

    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));

    if (nav != null) {
      if (targetRoute != null) {
        if (targetRoute.isActive) {
          var poppedTarget = false;
          nav.popUntil((route) {
            if (poppedTarget || route.isFirst) {
              return true;
            }
            if (identical(route, targetRoute)) {
              poppedTarget = true;
            }
            return false;
          });
        }
      } else if (nav.canPop()) {
        nav.pop();
      }
    }

    SchedulerBinding.instance.scheduleForcedFrame();

    if (forceCloseReason != null && forceCloseReason.isNotEmpty && messenger != null) {
      messenger
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(
              '⚠️ $forceCloseReason',
              style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w700),
            ),
            backgroundColor: const Color(0xF24C0519),
            duration: const Duration(seconds: 4),
          ),
        );
    }
  }

  Future<void> _handleCoordinatorForceClose(String reason) async {
    if (_forceClosingHandled || _exitingSession || !mounted) return;
    await _requestExitSession(forceCloseReason: reason);
  }

  Future<void> _quickTogglePrivacyMode() async {
    _bumpPillActivity();
    final turnedOn = await ctl.togglePrivacyMode();
    if (!mounted || turnedOn == null) return;
    _showToast(
      turnedOn
          ? '已开启隐私黑屏：电脑物理屏幕已纯黑防偷看（不影响多设备协同）'
          : '已关闭隐私黑屏，电脑物理屏幕已恢复显示',
    );
    _ensureCanvasFocus();
  }

  Future<void> _quickToggleExclusiveMode() async {
    _bumpPillActivity();
    final turnedOn = await ctl.toggleExclusiveMode();
    if (!mounted || turnedOn == null) return;
    _showToast(
      turnedOn
          ? '已开启独占防窥保护：其他设备暂不可连入（已自动移出旁观设备）'
          : '已关闭独占防窥保护，允许其他设备同时连入',
    );
    _ensureCanvasFocus();
  }

  Future<void> _handleKickSpectators({required bool enableExclusive}) async {
    _bumpPillActivity();
    final count = await ctl.kickSpectators(
      targetViewerId: 'all',
      alsoEnableExclusive: enableExclusive,
    );
    if (!mounted) return;
    if (count <= 0 && !enableExclusive) {
      _showToast('暂未移出旁观设备，请确认网络后重试');
    } else {
      _showToast(
        enableExclusive
            ? '已踢出旁观设备（$count 台）并开启独占防窥保护'
            : '已将旁观设备（$count 台）移出当前远控会话',
      );
    }
    _ensureCanvasFocus();
  }

  Future<void> _cyclePointerMode() async {
    _bumpPillActivity();
    final next = switch (ctl.inputMode) {
      PointerInputMode.mouse => PointerInputMode.trackpad,
      PointerInputMode.trackpad => PointerInputMode.touch,
      PointerInputMode.touch => PointerInputMode.mouse,
    };
    await widget.store.setInputMode(next);
    await ctl.setInputMode(next);
    if (!mounted) return;
    setState(() {});
    final tip = switch (next) {
      PointerInputMode.mouse =>
        '已开启鼠标模式（右键/滚轮/侧键全生效 · 按 Ctrl+Alt+M 可临时释放指针）',
      PointerInputMode.trackpad => '已切换为精准触控板模式',
      PointerInputMode.touch => '已切换为手指直触点按模式',
    };
    _showToast(tip);
    _ensureCanvasFocus();
  }

  Future<void> _handleLockOrUnlockTap() async {
    _bumpPillActivity();
    if (!ctl.remoteScreenLocked) {
      await ctl.lockRemoteWindows();
      if (!mounted) return;
      _showToast('已锁定电脑屏幕（再次点击绿键可远程解锁）');
      _ensureCanvasFocus();
      return;
    }
    await _quickUnlockWindows();
  }

  Future<void> _handleRemotePowerScreenTap() async {
    _bumpPillActivity();
    final turningOff = !ctl.remoteDisplayOff;
    final ok = await ctl.toggleRemoteDisplayPower();
    if (!mounted) return;
    if (turningOff) {
      _showToast(
        ok
            ? '已发送息屏指令'
            : '息屏指令未送达，请确认电脑在线后重试',
      );
    } else {
      _showToast(ok ? '已发送亮屏指令' : '亮屏指令未确认，正在尝试通过当前会话唤醒');
    }
    _ensureCanvasFocus();
  }

  Future<void> _quickUnlockWindows() async {
    _bumpPillActivity();
    final savedPin = widget.store.getComputerUnlockPin(widget.peerId);
    if (savedPin.isNotEmpty) {
      _showToast('正在唤醒电脑屏幕并自动输入锁屏密码...');
      await ctl.wakeAndUnlockWindows(pin: savedPin);
      _ensureCanvasFocus();
      return;
    }
    await _openWindowsUnlockDialog();
  }

  Future<void> _openWindowsUnlockDialog() async {
    _bumpPillActivity();
    ctl.releaseAllRemoteInputs();
    await ctl.pausePointerCaptureForUi();
    if (!mounted) return;

    final existingPin = widget.store.getComputerUnlockPin(widget.peerId);
    final pinCtl = TextEditingController(text: existingPin);
    var saveLocally = true;
    var obscure = true;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          backgroundColor: const Color(0xF5081222),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: const BorderSide(color: GlacierColors.glassBorder),
          ),
          title: const Row(
            children: [
              Icon(Icons.lock_open_rounded, color: GlacierColors.accent, size: 20),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  '一键唤醒并解锁电脑锁屏',
                  style: TextStyle(color: GlacierColors.ink, fontSize: 15.5, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '无论电脑锁屏后是否已息屏，均可远程点亮唤醒并自动输入电脑开机 PIN 或密码（需电脑端已开启「锁屏不断连服务」）。',
                  style: TextStyle(color: GlacierColors.muted, fontSize: 12, height: 1.4),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: pinCtl,
                  obscureText: obscure,
                  autofocus: existingPin.isEmpty,
                  style: const TextStyle(color: GlacierColors.ink, fontSize: 14),
                  decoration: InputDecoration(
                    labelText: '电脑锁屏 PIN 或登录密码',
                    labelStyle: const TextStyle(color: GlacierColors.muted, fontSize: 12.5),
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        color: GlacierColors.sub,
                        size: 18,
                      ),
                      onPressed: () => setDialogState(() => obscure = !obscure),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                InkWell(
                  onTap: () => setDialogState(() => saveLocally = !saveLocally),
                  child: Row(
                    children: [
                      Checkbox(
                        value: saveLocally,
                        activeColor: GlacierColors.accent,
                        checkColor: GlacierColors.accentInk,
                        onChanged: (v) => setDialogState(() => saveLocally = v ?? true),
                      ),
                      const Expanded(
                        child: Text(
                          '加密保存在本平板，下次锁屏时点绿色「解锁屏幕」直接秒开',
                          style: TextStyle(color: GlacierColors.sub, fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            if (existingPin.isNotEmpty)
              TextButton(
                onPressed: () async {
                  await widget.store.saveComputerUnlockPin(widget.peerId, '');
                  if (ctx.mounted) safePopRoute(ctx);
                  _showToast('已清除保存的电脑锁屏密码');
                },
                child: const Text('清除已存密码', style: TextStyle(color: GlacierColors.danger)),
              ),
            TextButton(
              onPressed: () async {
                safePopRoute(ctx);
                _showToast('已发送屏幕唤醒与 Ctrl+Alt+Del');
                await ctl.wakeAndUnlockWindows();
              },
              child: const Text('仅唤醒锁屏框'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: GlacierColors.accent,
                foregroundColor: GlacierColors.accentInk,
              ),
              onPressed: () async {
                final pin = pinCtl.text;
                if (saveLocally && pin.isNotEmpty) {
                  await widget.store.saveComputerUnlockPin(widget.peerId, pin);
                }
                if (ctx.mounted) safePopRoute(ctx);
                _showToast(
                  pin.isNotEmpty ? '正在唤醒屏幕并自动输入电脑锁屏密码...' : '已发送屏幕唤醒信号',
                );
                await ctl.wakeAndUnlockWindows(pin: pin);
              },
              child: const Text('立即唤醒并解锁', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.delayed(const Duration(milliseconds: 300), pinCtl.dispose);
    });
    _ensureCanvasFocus();
  }

  void _openControlsSheet() {
    _bumpPillActivity();
    ctl.releaseAllRemoteInputs();
    unawaited(ctl.pausePointerCaptureForUi());
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => ListenableBuilder(
          listenable: ctl,
          builder: (ctx, _) => Container(
            decoration: const BoxDecoration(
              color: Color(0xF507101E),
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
              border: Border(top: BorderSide(color: GlacierColors.glassBorder)),
            ),
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            child: SafeArea(
              top: false,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.tune_rounded,
                            color: GlacierColors.accent, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            ctl.peerHostname.isEmpty
                                ? widget.peerTitle
                                : '${ctl.peerHostname} · 高帧硬解与操控设置',
                            style: const TextStyle(
                              color: GlacierColors.ink,
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        GlacierPill(
                          text: [
                            ctl.connectionRoute,
                            '${ctl.currentFps} FPS',
                            if (ctl.activeCodecName.isNotEmpty) ctl.activeCodecName,
                            if (ctl.delayText.isNotEmpty) '${ctl.delayText}ms',
                          ].join(' · '),
                          active: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '硬件视频解码（本机能力：${ctl.hwDecodeSummary.isEmpty ? "检测中" : ctl.hwDecodeSummary} · 屏幕最高 ${ctl.deviceMaxRefreshHz}Hz）',
                      style: const TextStyle(color: GlacierColors.muted, fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: 'H.264 极速防掉帧 (推荐)',
                            selected: ctl.preferredCodec == 'h264',
                            onTap: () async {
                              await widget.store.setPreferredCodec('h264');
                              await ctl.setPreferredCodec('h264');
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: 'H.265 超清省流',
                            selected: ctl.preferredCodec == 'h265',
                            onTap: () async {
                              await widget.store.setPreferredCodec('h265');
                              await ctl.setPreferredCodec('h265');
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: 'VP9 多核',
                            selected: ctl.preferredCodec == 'vp9',
                            onTap: () async {
                              await widget.store.setPreferredCodec('vp9');
                              await ctl.setPreferredCodec('vp9');
                              setSheetState(() {});
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    const Text('画质档位（底层零拷贝直刷 GPU 纹理）',
                        style: TextStyle(color: GlacierColors.muted, fontSize: 12)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '流畅高帧',
                            selected: ctl.imageQuality == 'balanced',
                            onTap: () {
                              ctl.setQuality('balanced');
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '高清原画',
                            selected: ctl.imageQuality == 'best',
                            onTap: () {
                              ctl.setQuality('best');
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '极速省流',
                            selected: ctl.imageQuality == 'low',
                            onTap: () {
                              ctl.setQuality('low');
                              setSheetState(() {});
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    const Text('目标帧率上限（需屏幕高刷与电脑刷新率支持）',
                        style: TextStyle(color: GlacierColors.muted, fontSize: 12)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        for (final fps in const [60, 90, 120, 144]) ...[
                          if (fps != 60) const SizedBox(width: 6),
                          Expanded(
                            child: _ChoiceChipBtn(
                              label: '$fps 帧',
                              selected: ctl.targetFps == fps,
                              onTap: () async {
                                await widget.store.setTargetFps(fps);
                                await ctl.setTargetFps(fps);
                                setSheetState(() {});
                              },
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 12),
                    const Text('操控模式与滚轮方向（鼠标模式彻底锁定防误退）',
                        style: TextStyle(color: GlacierColors.muted, fontSize: 12)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '鼠标模式',
                            selected: ctl.inputMode == PointerInputMode.mouse,
                            onTap: () async {
                              await widget.store.setInputMode(PointerInputMode.mouse);
                              await ctl.setInputMode(PointerInputMode.mouse);
                              await ctl.pausePointerCaptureForUi();
                              if (mounted) setState(() {});
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '精准触控板',
                            selected: ctl.inputMode == PointerInputMode.trackpad,
                            onTap: () async {
                              await widget.store.setInputMode(PointerInputMode.trackpad);
                              await ctl.setInputMode(PointerInputMode.trackpad);
                              if (mounted) setState(() {});
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '手指直触',
                            selected: ctl.inputMode == PointerInputMode.touch,
                            onTap: () async {
                              await widget.store.setInputMode(PointerInputMode.touch);
                              await ctl.setInputMode(PointerInputMode.touch);
                              if (mounted) setState(() {});
                              setSheetState(() {});
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '双指下滑 = 往列表上方翻（自然）',
                            selected: !ctl.reverseScroll,
                            onTap: () async {
                              setState(() => ctl.reverseScroll = false);
                              await widget.store.setReverseScroll(false);
                              setSheetState(() {});
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _ChoiceChipBtn(
                            label: '双指下滑 = 往列表下方翻（反转）',
                            selected: ctl.reverseScroll,
                            onTap: () async {
                              setState(() => ctl.reverseScroll = true);
                              await widget.store.setReverseScroll(true);
                              setSheetState(() {});
                            },
                          ),
                        ),
                      ],
                    ),
                    if (ctl.inputMode == PointerInputMode.mouse)
                      Row(
                        children: [
                          const Text('外接鼠标灵敏度',
                              style: TextStyle(color: GlacierColors.sub, fontSize: 12.5)),
                          Expanded(
                            child: Slider(
                              value: ctl.mouseSensitivity,
                              min: 0.4,
                              max: 2.4,
                              activeColor: GlacierColors.accent,
                              onChanged: (v) {
                                ctl.mouseSensitivity = v;
                                setSheetState(() {});
                              },
                              onChangeEnd: (v) {
                                widget.store.setMouseSensitivity(v);
                              },
                            ),
                          ),
                        ],
                      ),
                    if (ctl.inputMode == PointerInputMode.trackpad)
                      Row(
                        children: [
                          const Text('手指触控速度',
                              style: TextStyle(color: GlacierColors.sub, fontSize: 12.5)),
                          Expanded(
                            child: Slider(
                              value: ctl.trackpadSensitivity,
                              min: 0.6,
                              max: 2.6,
                              activeColor: GlacierColors.accent,
                              onChanged: (v) {
                                ctl.trackpadSensitivity = v;
                                setSheetState(() {});
                              },
                              onChangeEnd: (v) {
                                widget.store.setTrackpadSensitivity(v);
                              },
                            ),
                          ),
                        ],
                      ),
                    const SizedBox(height: 10),
                    const Text('隐私防窥与快捷功能',
                        style: TextStyle(color: GlacierColors.muted, fontSize: 12)),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _ChoiceChipBtn(
                          label: ctl.physicalPrivacyBlack
                              ? '👁️ 隐私黑屏：已开启（仅物理显示器变黑防偷看）'
                              : '👁️ 开启隐私黑屏（仅物理显示器变黑防偷看）',
                          selected: ctl.physicalPrivacyBlack,
                          onTap: () async {
                            await ctl.togglePrivacyMode();
                            setSheetState(() {});
                          },
                        ),
                        _ChoiceChipBtn(
                          label: ctl.exclusiveModeEnabled
                              ? '🛡️ 独占防窥保护：已开启（禁止他人同时连入）'
                              : '🛡️ 开启独占防窥保护（禁止其他设备同时连入）',
                          selected: ctl.exclusiveModeEnabled,
                          onTap: () async {
                            await ctl.toggleExclusiveMode();
                            setSheetState(() {});
                          },
                        ),
                        _ChoiceChipBtn(
                          label: ctl.audioMuted ? '电脑声音：已静音' : '电脑声音：开启中',
                          selected: !ctl.audioMuted,
                          onTap: () async {
                            await ctl.toggleAudioMute();
                            setSheetState(() {});
                          },
                        ),
                        _ChoiceChipBtn(
                          label: '立即同步手机剪贴板',
                          selected: false,
                          onTap: () async {
                            await ctl.pushClipboardToRemote(force: true);
                            if (ctx.mounted) safePopRoute(ctx);
                            _showToast('已同步手机剪贴板至电脑（可直接 Ctrl+V）');
                          },
                        ),
                        _ChoiceChipBtn(
                          label: _orientationMode == 'landscape' ? '切换竖屏显示' : '切换横屏全屏',
                          selected: false,
                          onTap: () {
                            final next =
                                _orientationMode == 'landscape' ? 'portrait' : 'landscape';
                            setState(() => _orientationMode = next);
                            RemoteSessionController.hostChannel
                                .invokeMethod('setOrientation', next);
                            safePopRoute(ctx);
                          },
                        ),
                        _ChoiceChipBtn(
                          label: '重置画面缩放 100%',
                          selected: false,
                          onTap: () {
                            setState(() {
                              _zoom = 1.0;
                              _pan = Offset.zero;
                            });
                            safePopRoute(ctx);
                          },
                        ),
                        _ChoiceChipBtn(
                          label: widget.store.hasComputerUnlockPin(widget.peerId)
                              ? '电脑锁屏解锁密码：已加密保存（点击修改）'
                              : '设置电脑锁屏一键解锁密码',
                          selected: widget.store.hasComputerUnlockPin(widget.peerId),
                          onTap: () {
                            safePopRoute(ctx);
                            unawaited(_openWindowsUnlockDialog());
                          },
                        ),
                        _ChoiceChipBtn(
                          label: '发送 Ctrl+Alt+Del',
                          selected: false,
                          onTap: () {
                            ctl.sendCtrlAltDel();
                            safePopRoute(ctx);
                            _showToast('已发送 Ctrl+Alt+Del');
                          },
                        ),
                        _ChoiceChipBtn(
                          label: '锁定电脑屏幕',
                          selected: false,
                          onTap: () {
                            safePopRoute(ctx);
                            unawaited(ctl.lockRemoteWindows());
                            _showToast('已锁定电脑屏幕');
                          },
                        ),
                      ],
                    ),
                    if (ctl.supportedResolutions.length > 1) ...[
                      const SizedBox(height: 12),
                      Text(
                        '远控画面分辨率（当前 ${ctl.currentRemoteSize.width.toInt()}×${ctl.currentRemoteSize.height.toInt()} · 调至 1920 宽窗口动画更丝滑）',
                        style: const TextStyle(color: GlacierColors.muted, fontSize: 12),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final res in _pickDisplayResolutions(ctl))
                            _ChoiceChipBtn(
                              label: res.width == 1920
                                  ? '${res.width}×${res.height} (高帧推荐)'
                                  : '${res.width}×${res.height}',
                              selected: ctl.currentRemoteSize.width.toInt() == res.width &&
                                  ctl.currentRemoteSize.height.toInt() == res.height,
                              onTap: () async {
                                await ctl.changeRemoteResolution(res.width, res.height);
                                setSheetState(() {});
                              },
                            ),
                        ],
                      ),
                    ],
                    if (ctl.displays.length > 1) ...[
                      const SizedBox(height: 12),
                      const Text('切换电脑显示器',
                          style: TextStyle(color: GlacierColors.muted, fontSize: 12)),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final d in ctl.displays)
                            _ChoiceChipBtn(
                              label: '屏幕 ${d.index + 1} (${d.width}×${d.height})',
                              selected: ctl.currentDisplay == d.index,
                              onTap: () {
                                ctl.switchMonitor(d.index);
                                setSheetState(() {});
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ).whenComplete(_ensureCanvasFocus);
  }

  void _onSessionHubCheck() {
    if (!mounted || !_hubBaselineReady || ctl.hubMessages.isEmpty) return;
    if (_isHubSheetOpen) {
      _lastSeenHubTs = ctl.hubMessages.last.ts;
      _lastAnnouncedHubTs = _lastSeenHubTs;
      return;
    }
    final freshFromPc = ctl.hubMessages
        .where((m) => m.sender == 'pc' && m.ts > _lastAnnouncedHubTs)
        .toList();
    if (freshFromPc.isNotEmpty) {
      final latest = freshFromPc.last;
      _lastAnnouncedHubTs = latest.ts;
      _hubBannerHideTimer?.cancel();
      setState(() => _incomingPcHubBanner = latest);
      _hubBannerHideTimer = Timer(const Duration(seconds: 6), () {
        if (mounted) {
          setState(() => _incomingPcHubBanner = null);
        }
      });
    }
  }

  int get _sessionHubUnreadCount {
    if (!_hubBaselineReady || _isHubSheetOpen) return 0;
    return ctl.hubMessages
        .where((m) => m.sender == 'pc' && m.ts > _lastSeenHubTs)
        .length;
  }

  void _openFileSheet() {
    _bumpPillActivity();
    ctl.releaseAllRemoteInputs();
    unawaited(ctl.pausePointerCaptureForUi());
    _hubBannerHideTimer?.cancel();
    setState(() {
      _isHubSheetOpen = true;
      _incomingPcHubBanner = null;
      if (ctl.hubMessages.isNotEmpty) {
        _lastSeenHubTs = ctl.hubMessages.last.ts;
        _lastAnnouncedHubTs = _lastSeenHubTs;
      }
    });
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => FileTransferSheet(
        controller: ctl,
        peerTitle: ctl.peerHostname.isNotEmpty ? ctl.peerHostname : widget.peerTitle,
        onMarkReadTs: (ts) {
          if (ts > _lastSeenHubTs) {
            _lastSeenHubTs = ts;
            _lastAnnouncedHubTs = ts;
          }
        },
      ),
    ).whenComplete(() {
      if (mounted) {
        setState(() {
          _isHubSheetOpen = false;
          if (ctl.hubMessages.isNotEmpty) {
            _lastSeenHubTs = ctl.hubMessages.last.ts;
            _lastAnnouncedHubTs = _lastSeenHubTs;
          }
        });
      }
      _ensureCanvasFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || _exitingSession) return;
        if (_showKeyboardDock) {
          _imeFocusNode.unfocus();
          setState(() => _showKeyboardDock = false);
          _ensureCanvasFocus();
          return;
        }
        if (ctl.connected) {
          final now = DateTime.now();
          if (now.difference(_lastBackPressAt) > const Duration(seconds: 2)) {
            _lastBackPressAt = now;
            _showToast('再按一次返回退出远程桌面（也可点顶部「断开」）');
            return;
          }
        }
        await _requestExitSession();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: true,
        body: Focus(
          focusNode: _canvasFocusNode,
          autofocus: true,
          onKeyEvent: (_, __) =>
              (!_pwFocusNode.hasFocus && !_imeFocusNode.hasFocus && ctl.connected && !ctl.waitingPassword)
                  ? KeyEventResult.handled
                  : KeyEventResult.ignored,
          child: ListenableBuilder(
            listenable: ctl,
            builder: (context, _) {
              return LayoutBuilder(
                builder: (context, constraints) {
                  final viewport = Size(constraints.maxWidth, constraints.maxHeight);
                  final safePad = MediaQuery.paddingOf(context);
                  final kbInset = MediaQuery.viewInsetsOf(context).bottom;
                  final layout = RemoteCanvasLayout.compute(
                    viewport: viewport,
                    remoteSize: ctl.currentRemoteSize,
                    zoom: _zoom,
                    pan: _pan,
                  );
                  final minPillX = safePad.left + 8.0;
                  final maxPillX = (viewport.width - safePad.right - 180.0).clamp(minPillX, 9999.0);
                  final minPillY = safePad.top + 8.0;
                  final maxPillY = (viewport.height - safePad.bottom - 52.0).clamp(minPillY, 9999.0);
                  final useNativeTexture = !_exitingSession &&
                      ctl.videoTextureId != null &&
                      ctl.hasReceivedVideoFrame &&
                      !ctl.usingDartImageFallback;
                  final spectatorSig = ctl.spectators.map((s) => s.viewerId).join(',');
                  final showSpectatorBanner =
                      ctl.connected && ctl.spectators.isNotEmpty && spectatorSig != _dismissedSpectatorSig;

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      // 1. Zero-Copy GPU SurfaceTexture Video + Synchronized Windows Cursor Overlay + Touch/Trackpad Input
                      MouseRegion(
                        cursor: ctl.connected
                            ? SystemMouseCursors.none
                            : MouseCursor.defer,
                        onEnter: (_) {
                          if (ctl.connected && !ctl.pointerCapturePausedForUi) {
                            unawaited(ctl.setSystemPointerHidden(true));
                          }
                        },
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerHover: (e) => _onPointerHover(e, layout),
                          onPointerMove: (e) => _onPointerMove(e, layout),
                          onPointerDown: (e) => _onPointerDown(e, layout),
                          onPointerUp: (e) => _onPointerUp(e, layout),
                          onPointerCancel: (e) => _onPointerCancel(e, layout),
                          onPointerSignal: (e) {
                            if (e is PointerScrollEvent) {
                              ctl.onHardwareScroll(
                                e.scrollDelta,
                                isTrackpadKind: e.kind == ui.PointerDeviceKind.trackpad,
                              );
                            }
                          },
                          onPointerPanZoomStart: (_) {
                            _trackpadBaseZoom = _zoom;
                          },
                          onPointerPanZoomUpdate: (e) {
                            if ((e.scale - 1.0).abs() > 0.04) {
                              setState(() {
                                final nextZoom = (_trackpadBaseZoom * e.scale).clamp(1.0, 4.5);
                                _zoom = nextZoom <= 1.01 ? 1.0 : nextZoom;
                                _pan = _clampPanForZoom(_pan, layout.viewport, _zoom);
                              });
                            } else {
                              ctl.onHardwareTrackpadPan(e.panDelta);
                            }
                          },
                          onPointerPanZoomEnd: (_) {
                            _trackpadBaseZoom = _zoom;
                          },
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            supportedDevices: const <ui.PointerDeviceKind>{
                              ui.PointerDeviceKind.touch,
                            },
                            onLongPressStart: ctl.directTouchMode
                                ? (d) {
                                    HapticFeedback.mediumImpact();
                                    final pos = layout.viewportToRemote(d.localPosition);
                                    ctl.clickAt(pos, button: 'right');
                                  }
                                : null,
                            onScaleStart: _onScaleStart,
                            onScaleUpdate: (d) => _onScaleUpdate(d, layout),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                if (useNativeTexture)
                                  Positioned.fromRect(
                                    rect: layout.destRect,
                                    child: RepaintBoundary(
                                      child: Texture(
                                        textureId: ctl.videoTextureId!,
                                        filterQuality:
                                            (layout.effectiveScale - 1.0).abs() < 0.01
                                                ? FilterQuality.none
                                                : FilterQuality.low,
                                      ),
                                    ),
                                  ),
                                IgnorePointer(
                                  child: RepaintBoundary(
                                    child: CustomPaint(
                                      painter: _RemoteCursorAndFallbackPainter(
                                        ctl: ctl,
                                        layout: layout,
                                        paintFallbackVideo: !useNativeTexture,
                                        showCursor:
                                            !ctl.directTouchMode || ctl.usingHardwarePointer,
                                      ),
                                      size: Size.infinite,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),

                      // 2. Connecting / Disconnecting / Password / Error Overlay
                      if (_exitingSession || !ctl.connected || ctl.waitingPassword || ctl.errorText.isNotEmpty)
                        _buildStatusOverlay()
                      else if (ctl.remoteDisplayOff)
                        Positioned.fill(
                          child: Container(
                            color: const Color(0xEC030711),
                            alignment: Alignment.center,
                            child: SafeArea(
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 420),
                                  child: Container(
                                    padding: const EdgeInsets.all(24),
                                    decoration: BoxDecoration(
                                      color: const Color(0xF2081324),
                                      borderRadius: BorderRadius.circular(22),
                                      border: Border.all(color: const Color(0x66FBBF24)),
                                      boxShadow: const [
                                        BoxShadow(
                                          color: Color(0x88000000),
                                          blurRadius: 24,
                                          offset: Offset(0, 8),
                                        ),
                                      ],
                                    ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(
                                          Icons.bedtime_rounded,
                                          color: Color(0xFFFBBF24),
                                          size: 38,
                                    ),
                                    const SizedBox(height: 12),
                                    const Text(
                                      '电脑已进入电源息屏待机',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: GlacierColors.ink,
                                        fontSize: 16.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    const Text(
                                      '「电源待机」会彻底关闭电脑物理显示器电源（0W 息屏省电，后台网络保持在线；若边控制边防偷看请用「隐私黑屏」）。\n点击「退出并保持待机」后电脑继续息屏待命，下次点「立即远控」将自动唤醒屏幕。',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: GlacierColors.muted,
                                        fontSize: 12.6,
                                        height: 1.48,
                                      ),
                                    ),
                                    const SizedBox(height: 18),
                                    Wrap(
                                      spacing: 12,
                                      runSpacing: 10,
                                      alignment: WrapAlignment.center,
                                      children: [
                                        OutlinedButton(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: GlacierColors.sub,
                                            side: const BorderSide(color: GlacierColors.glassBorder),
                                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                                          ),
                                          onPressed: _exitingSession
                                              ? null
                                              : () => unawaited(_requestExitSession()),
                                          child: const Text('退出并保持待机'),
                                        ),
                                        FilledButton.icon(
                                          style: FilledButton.styleFrom(
                                            backgroundColor: const Color(0xFFFBBF24),
                                            foregroundColor: const Color(0xFF1C1300),
                                            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
                                          ),
                                          onPressed: _handleRemotePowerScreenTap,
                                          icon: const Icon(Icons.wb_sunny_rounded, size: 18),
                                          label: const Text(
                                            '点亮屏幕恢复控制',
                                            style: TextStyle(fontWeight: FontWeight.w700),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                              ),
                            ),
                          ),
                        ),

                      // 2b. Unified Non-Overlapping Banner Stack (flips above pill when pill is in lower half)
                      ValueListenableBuilder<Offset>(
                        valueListenable: _pillOffsetNotifier,
                        builder: (context, pillOff, _) {
                          final clampedPillY = pillOff.dy.clamp(minPillY, maxPillY);
                          final placeAbove = clampedPillY > viewport.height * 0.5;
                          return Positioned(
                            top: placeAbove
                                ? null
                                : (clampedPillY + 48).clamp(minPillY + 44, (viewport.height - 96).clamp(minPillY + 44, 9999.0)),
                            bottom: placeAbove
                                ? (viewport.height - clampedPillY + 8).clamp(safePad.bottom + 54, viewport.height - minPillY)
                                : null,
                            left: safePad.left + 14,
                            right: safePad.right + 14,
                            child: RepaintBoundary(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  ValueListenableBuilder<int>(
                                    valueListenable: ctl.transferNotifier,
                                    builder: (context, _, __) {
                                      final tr = ctl.activeTransfer;
                                      if (tr == null) return const SizedBox.shrink();
                                      return Align(
                                        alignment: Alignment.topRight,
                                        child: ConstrainedBox(
                                          constraints: const BoxConstraints(maxWidth: 340),
                                          child: Material(
                                            color: Colors.transparent,
                                            child: InkWell(
                                              borderRadius: BorderRadius.circular(12),
                                              onTap: _openFileSheet,
                                              child: Container(
                                                margin: const EdgeInsets.only(bottom: 8),
                                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                                decoration: BoxDecoration(
                                                  color: const Color(0xEB071222),
                                                  borderRadius: BorderRadius.circular(12),
                                                  border: Border.all(
                                                    color: tr.error.isNotEmpty
                                                        ? const Color(0x99F43F5E)
                                                        : const Color(0x885EEAD4),
                                                  ),
                                                ),
                                                child: Column(
                                                  mainAxisSize: MainAxisSize.min,
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Row(
                                                      children: [
                                                        Expanded(
                                                          child: Text(
                                                            tr.error.isNotEmpty
                                                                ? '传输失败：${tr.error}'
                                                                : [
                                                                    tr.label,
                                                                    if (tr.speedText.isNotEmpty) tr.speedText,
                                                                  ].join(' · '),
                                                            maxLines: 2,
                                                            overflow: TextOverflow.ellipsis,
                                                            style: TextStyle(
                                                              color: tr.error.isNotEmpty
                                                                  ? const Color(0xFFFDA4AF)
                                                                  : GlacierColors.ink,
                                                              fontSize: 12,
                                                              fontWeight: FontWeight.w600,
                                                            ),
                                                          ),
                                                        ),
                                                        if (!tr.done && tr.error.isEmpty && tr.jobId > 0)
                                                          InkWell(
                                                            borderRadius: BorderRadius.circular(6),
                                                            onTap: () => unawaited(ctl.cancelActiveTransfer()),
                                                            child: const Padding(
                                                              padding: EdgeInsets.only(left: 8),
                                                              child: Icon(Icons.close_rounded, size: 16, color: Color(0xFFFDA4AF)),
                                                            ),
                                                          ),
                                                      ],
                                                    ),
                                                    if (!tr.done && tr.error.isEmpty) ...[
                                                      const SizedBox(height: 5),
                                                      LinearProgressIndicator(
                                                        value: tr.progress > 0 ? tr.progress : null,
                                                        backgroundColor: const Color(0x33FFFFFF),
                                                        color: GlacierColors.accent,
                                                        minHeight: 3.5,
                                                        borderRadius: BorderRadius.circular(3),
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                  if (_incomingPcHubBanner != null)
                                    Align(
                                      alignment: Alignment.topLeft,
                                      child: ConstrainedBox(
                                        constraints: BoxConstraints(
                                          maxWidth: (viewport.width - 32).clamp(240.0, 460.0),
                                        ),
                                        child: Container(
                                          margin: const EdgeInsets.only(bottom: 8),
                                          child: Material(
                                            color: Colors.transparent,
                                            child: InkWell(
                                              borderRadius: BorderRadius.circular(14),
                                              onTap: _openFileSheet,
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                                                decoration: BoxDecoration(
                                                  color: const Color(0xF20D1F36),
                                                  borderRadius: BorderRadius.circular(14),
                                                  border: Border.all(color: const Color(0xAA5EEAD4)),
                                                  boxShadow: const [
                                                    BoxShadow(
                                                      color: Color(0x77000000),
                                                      blurRadius: 14,
                                                      offset: Offset(0, 5),
                                                    ),
                                                  ],
                                                ),
                                                child: Row(
                                                  mainAxisSize: MainAxisSize.min,
                                                  children: [
                                                    const Icon(Icons.mark_chat_unread_rounded,
                                                        color: GlacierColors.accent, size: 19),
                                                    const SizedBox(width: 9),
                                                    Flexible(
                                                      child: Text(
                                                        _incomingPcHubBanner!.kind == 'text'
                                                            ? '电脑发来消息：${_incomingPcHubBanner!.text}'
                                                            : '电脑发来${_incomingPcHubBanner!.kind == "folder" ? "文件夹" : "文件"}：${_incomingPcHubBanner!.fileName}（点击收发夹查看）',
                                                        maxLines: 2,
                                                        overflow: TextOverflow.ellipsis,
                                                        style: const TextStyle(
                                                          color: Colors.white,
                                                          fontSize: 12.5,
                                                          fontWeight: FontWeight.w600,
                                                        ),
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    const Text(
                                                      '打开',
                                                      style: TextStyle(
                                                        color: GlacierColors.accent,
                                                        fontSize: 12,
                                                        fontWeight: FontWeight.w700,
                                                      ),
                                                    ),
                                                    InkWell(
                                                      borderRadius: BorderRadius.circular(99),
                                                      onTap: () {
                                                        _hubBannerHideTimer?.cancel();
                                                        setState(() => _incomingPcHubBanner = null);
                                                      },
                                                      child: const Padding(
                                                        padding: EdgeInsets.only(left: 6),
                                                        child: Icon(Icons.close_rounded, color: GlacierColors.muted, size: 16),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  if (showSpectatorBanner)
                                    Align(
                                      alignment: Alignment.topLeft,
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 640),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
                                          decoration: BoxDecoration(
                                            color: const Color(0xF5291504),
                                            borderRadius: BorderRadius.circular(14),
                                            border: Border.all(color: const Color(0xCCF59E0B), width: 1.2),
                                            boxShadow: const [
                                              BoxShadow(
                                                color: Color(0x88000000),
                                                blurRadius: 16,
                                                offset: Offset(0, 6),
                                              ),
                                            ],
                                          ),
                                          child: Wrap(
                                            spacing: 10,
                                            runSpacing: 8,
                                            crossAxisAlignment: WrapCrossAlignment.center,
                                            children: [
                                              Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  const Icon(Icons.visibility_rounded,
                                                      color: Color(0xFFFBBF24), size: 19),
                                                  const SizedBox(width: 8),
                                                  Flexible(
                                                    child: Text(
                                                      '👀 有人正在旁观你的屏幕（${ctl.spectators.length} 台：${ctl.spectators.map((s) => s.deviceName).join("、")}）',
                                                      style: const TextStyle(
                                                        color: Colors.white,
                                                        fontSize: 12.6,
                                                        fontWeight: FontWeight.w700,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  FilledButton.tonal(
                                                    style: FilledButton.styleFrom(
                                                      backgroundColor: const Color(0x44EF4444),
                                                      foregroundColor: Colors.white,
                                                      visualDensity: VisualDensity.compact,
                                                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                                                    ),
                                                    onPressed: () => _handleKickSpectators(enableExclusive: false),
                                                    child: const Text(
                                                      '踢出设备',
                                                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 7),
                                                  FilledButton(
                                                    style: FilledButton.styleFrom(
                                                      backgroundColor: const Color(0xFFF59E0B),
                                                      foregroundColor: const Color(0xFF1C1000),
                                                      visualDensity: VisualDensity.compact,
                                                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                                                    ),
                                                    onPressed: () => _handleKickSpectators(enableExclusive: true),
                                                    child: const Text(
                                                      '踢出并开启独占',
                                                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                                                    ),
                                                  ),
                                                  IconButton(
                                                    tooltip: '暂不提醒',
                                                    visualDensity: VisualDensity.compact,
                                                    padding: const EdgeInsets.only(left: 4),
                                                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                                    onPressed: () => setState(() => _dismissedSpectatorSig = spectatorSig),
                                                    icon: const Icon(Icons.close_rounded, color: Color(0xFFFDE68A), size: 17),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),

                      // 3. Draggable & Resizable Floating PC Shortcut & Chinese Input Dock
                      if (_showKeyboardDock)
                        _buildPositionedKeyboardDock(viewport, safePad, kbInset),

                      // 4. Draggable Auto-Dimming Blur-Free High-Hz Floating Pill
                      ValueListenableBuilder<Offset>(
                        valueListenable: _pillOffsetNotifier,
                        builder: (context, pillOff, child) {
                          final clampedPillX = pillOff.dx.clamp(minPillX, maxPillX);
                          final clampedPillY = pillOff.dy.clamp(minPillY, maxPillY);
                          return Positioned(
                            left: clampedPillX,
                            top: clampedPillY,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: (viewport.width - safePad.left - safePad.right - 16).clamp(160.0, 9999.0),
                              ),
                              child: RepaintBoundary(
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: _pillIdleNotifier,
                                  builder: (context, isIdle, innerChild) => AnimatedOpacity(
                                    duration: const Duration(milliseconds: 220),
                                    opacity: isIdle ? 0.54 : 0.97,
                                    child: innerChild,
                                  ),
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    onEnter: (_) => unawaited(ctl.setSystemPointerHidden(false)),
                                    onExit: (_) {
                                      if (ctl.connected && !ctl.pointerCapturePausedForUi) {
                                        unawaited(ctl.setSystemPointerHidden(true));
                                      }
                                    },
                                    child: GestureDetector(
                                      onPanUpdate: (d) {
                                        _bumpPillActivity();
                                        final cur = _pillOffsetNotifier.value;
                                        _pillOffsetNotifier.value = Offset(
                                          (cur.dx.clamp(minPillX, maxPillX) + d.delta.dx).clamp(minPillX, maxPillX),
                                          (cur.dy.clamp(minPillY, maxPillY) + d.delta.dy).clamp(minPillY, maxPillY),
                                        );
                                      },
                                      child: child,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                        child: _buildFloatingPill(),
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }

  List<({int width, int height})> _pickDisplayResolutions(RemoteSessionController c) {
    final all = c.supportedResolutions;
    if (all.isEmpty) return const [];
    final curW = c.currentRemoteSize.width;
    final curH = c.currentRemoteSize.height;
    final curAspect = curH > 0 ? curW / curH : (16.0 / 10.0);
    final aspectMatched = all
        .where((r) => ((r.width / r.height) - curAspect).abs() < 0.08)
        .toList();
    final source = aspectMatched.length >= 2 ? aspectMatched : all;
    return source.take(5).toList();
  }

  Widget _buildFloatingPill() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xE8071120),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: GlacierColors.glassBorder),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: CollapsibleSessionToolbar(
        child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.only(right: 2),
              child: Icon(Icons.drag_indicator_rounded, size: 14, color: GlacierColors.muted),
            ),
            InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: () {
                _bumpPillActivity();
                if (ctl.connected) {
                  _showToast('正在刷新画面...');
                  unawaited(ctl.refreshVideo());
                } else {
                  unawaited(ctl.reconnect(reason: '正在重新连接...'));
                }
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: ctl.connected ? GlacierColors.accent : GlacierColors.warn,
                      ),
                    ),
                    const SizedBox(width: 6),
                    ValueListenableBuilder<int>(
                      valueListenable: ctl.telemetryNotifier,
                      builder: (context, _, __) {
                        final routeTag = '${ctl.connectionRoute}·';
                        final fpsBadge = ctl.connected
                            ? (ctl.activeCodecName.isNotEmpty
                                ? '$routeTag${ctl.currentFps}帧·${ctl.activeCodecName}'
                                : '$routeTag${ctl.currentFps}帧')
                            : '连接中';
                        return Text(
                          fpsBadge,
                          style: const TextStyle(
                            color: GlacierColors.ink,
                            fontSize: 11.2,
                            fontWeight: FontWeight.w700,
                            fontFamily: 'monospace',
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),
            _PillIconBtn(
              icon: Icons.refresh_rounded,
              label: '刷新',
              onTap: _quickManualRefresh,
            ),
            _PillIconBtn(
              icon: switch (ctl.inputMode) {
                PointerInputMode.mouse => Icons.mouse_rounded,
                PointerInputMode.trackpad => Icons.touch_app_outlined,
                PointerInputMode.touch => Icons.pan_tool_alt_rounded,
              },
              label: switch (ctl.inputMode) {
                PointerInputMode.mouse => '鼠标模式',
                PointerInputMode.trackpad => '触控板',
                PointerInputMode.touch => '直触',
              },
              active: ctl.inputMode == PointerInputMode.mouse,
              onTap: _cyclePointerMode,
            ),
            _PillIconBtn(
              icon: ctl.remoteScreenLocked
                  ? Icons.lock_open_rounded
                  : Icons.lock_outline_rounded,
              label: ctl.remoteScreenLocked ? '解锁屏幕' : '锁屏',
              customColor: ctl.remoteScreenLocked
                  ? const Color(0xFF34D399)
                  : Colors.white,
              onTap: _handleLockOrUnlockTap,
              onLongPress: _openWindowsUnlockDialog,
            ),
            _PillIconBtn(
              icon: ctl.remoteDisplayOff
                  ? Icons.wb_sunny_rounded
                  : Icons.bedtime_outlined,
              label: ctl.remoteDisplayOff ? '电源唤醒' : '电源待机',
              customColor: ctl.remoteDisplayOff
                  ? const Color(0xFFFBBF24)
                  : Colors.white,
              onTap: _handleRemotePowerScreenTap,
            ),
            _PillIconBtn(
              icon: ctl.physicalPrivacyBlack
                  ? Icons.visibility_off_rounded
                  : Icons.visibility_outlined,
              label: '隐私黑屏',
              active: ctl.physicalPrivacyBlack,
              onTap: _quickTogglePrivacyMode,
            ),
            _PillIconBtn(
              icon: ctl.exclusiveModeEnabled
                  ? Icons.shield_rounded
                  : Icons.shield_outlined,
              label: '独占防窥',
              active: ctl.exclusiveModeEnabled,
              onTap: _quickToggleExclusiveMode,
            ),
            _PillIconBtn(
              icon: Icons.send_to_mobile_rounded,
              label: '发文件',
              onTap: _quickImportPhoneFiles,
            ),
            _PillIconBtn(
              icon: _sessionHubUnreadCount > 0
                  ? Icons.mark_chat_unread_rounded
                  : Icons.folder_open_rounded,
              label: _sessionHubUnreadCount > 0
                  ? '收发夹($_sessionHubUnreadCount)'
                  : '收发夹',
              active: _sessionHubUnreadCount > 0,
              badgeDot: _sessionHubUnreadCount > 0,
              onTap: _openFileSheet,
            ),
            _PillIconBtn(
              icon: Icons.keyboard_alt_outlined,
              label: '键盘',
              active: _showKeyboardDock,
              onTap: () {
                _bumpPillActivity();
                setState(() => _showKeyboardDock = !_showKeyboardDock);
                if (!_showKeyboardDock) _ensureCanvasFocus();
              },
            ),
            _PillIconBtn(
              icon: Icons.tune_rounded,
              label: '设置',
              onTap: _openControlsSheet,
            ),
            _PillIconBtn(
              icon: Icons.power_settings_new_rounded,
              label: _exitingSession ? '断开中' : '断开',
              danger: true,
              onTap: () {
                if (!_exitingSession) {
                  unawaited(_requestExitSession());
                }
              },
            ),
          ],
        ),
      ),
      ),
    );
  }

  void _persistKeyboardDockLayout() {
    unawaited(widget.store.setKeyboardDockLayout(
      scale: _kbScale,
      posX: _kbPosX,
      posY: _kbPosY,
    ));
  }

  void _resetKeyboardDock() {
    setState(() {
      _kbScale = 1.0;
      _kbPosX = 0.5;
      _kbPosY = 1.0;
    });
    _persistKeyboardDockLayout();
  }

  Widget _buildPositionedKeyboardDock(Size viewport, EdgeInsets safePad, double kbInset) {
    final maxAvailW = (viewport.width - safePad.left - safePad.right - 12.0).clamp(240.0, 1100.0);
    final baseW = math.min(maxAvailW, 680.0);
    final dockW = (baseW * _kbScale).clamp(math.min(250.0, maxAvailW), maxAvailW);
    final bottomInset = math.max(safePad.bottom, kbInset);
    final maxAvailH = (viewport.height - safePad.top - bottomInset - 12.0).clamp(110.0, 620.0);
    final estH = _kbLastRenderedSize.height.clamp(math.min(120.0, maxAvailH), maxAvailH);
    final minLeft = safePad.left + 6.0;
    final maxLeft = (viewport.width - safePad.right - 6.0 - dockW).clamp(minLeft, 9999.0);
    final minTop = safePad.top + 6.0;
    final maxTop = (viewport.height - bottomInset - 6.0 - estH).clamp(minTop, 9999.0);
    final left = minLeft + (maxLeft - minLeft) * _kbPosX;
    final top = minTop + (maxTop - minTop) * _kbPosY;

    return Positioned(
      left: left,
      top: top,
      width: dockW.toDouble(),
      child: RepaintBoundary(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxAvailH),
          child: NotificationListener<SizeChangedLayoutNotification>(
            onNotification: (_) {
              final sz = _kbDockKey.currentContext?.size;
              if (mounted &&
                  _showKeyboardDock &&
                  sz != null &&
                  sz.height > 0 &&
                  (sz.height - _kbLastRenderedSize.height).abs() > 2.0) {
                scheduleMicrotask(() {
                  if (mounted && _showKeyboardDock) {
                    setState(() => _kbLastRenderedSize = sz);
                  }
                });
              }
              return true;
            },
            child: SizeChangedLayoutNotifier(
              child: _buildKeyboardDock(
          uiScale: _kbScale.clamp(0.70, 1.40),
          onMoveDelta: (delta) {
            setState(() {
              final curL = minLeft + (maxLeft - minLeft) * _kbPosX;
              final curT = minTop + (maxTop - minTop) * _kbPosY;
              final nextLeft = (curL + delta.dx).clamp(minLeft, maxLeft);
              final nextTop = (curT + delta.dy).clamp(minTop, maxTop);
              _kbPosX = (maxLeft - minLeft) > 0.5 ? (nextLeft - minLeft) / (maxLeft - minLeft) : 0.5;
              _kbPosY = (maxTop - minTop) > 0.5 ? (nextTop - minTop) / (maxTop - minTop) : 1.0;
            });
          },
          onResizeDelta: (delta, {required bool fromLeft}) {
            final dxEff = fromLeft ? -delta.dx : delta.dx;
            final scaleDelta = (dxEff / math.max(baseW, 300.0)) * 0.85 + (delta.dy / 360.0) * 0.35;
            setState(() {
              final prevLeft = minLeft + (maxLeft - minLeft) * _kbPosX;
              _kbScale = (_kbScale + scaleDelta).clamp(0.65, 1.50);
              final newDockW = (baseW * _kbScale).clamp(math.min(250.0, maxAvailW), maxAvailW);
              final newMaxLeft = (viewport.width - safePad.right - 6.0 - newDockW).clamp(minLeft, 9999.0);
              if (!fromLeft && (newMaxLeft - minLeft) > 0.5) {
                // Anchor top-left corner during bottom-right drag resize so the dock feels glued to the screen.
                _kbPosX = (prevLeft.clamp(minLeft, newMaxLeft) - minLeft) / (newMaxLeft - minLeft);
              }
            });
          },
          onGestureEnd: _persistKeyboardDockLayout,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildKeyboardDock({
    required double uiScale,
    required ValueChanged<Offset> onMoveDelta,
    required void Function(Offset delta, {required bool fromLeft}) onResizeDelta,
    required VoidCallback onGestureEnd,
  }) {
    final gap = (6.0 * uiScale).clamp(3.5, 8.5);
    final padH = (10.0 * uiScale).clamp(6.0, 14.0);
    final padV = (6.0 * uiScale).clamp(4.0, 10.0);
    final fontSize = (12.5 * uiScale).clamp(10.0, 15.5);
    final pct = (_kbScale * 100).round();

    Widget miniCtrlBtn({
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
    }) {
      return Tooltip(
        message: tooltip,
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () {
            HapticFeedback.selectionClick();
            onTap();
          },
          child: Padding(
            padding: EdgeInsets.all((4.0 * uiScale).clamp(2.5, 6.0)),
            child: Icon(icon, color: GlacierColors.sub, size: (15.5 * uiScale).clamp(13.0, 19.0)),
          ),
        ),
      );
    }

    return Container(
      key: _kbDockKey,
      decoration: BoxDecoration(
        color: const Color(0xED071120),
        borderRadius: BorderRadius.circular((16.0 * uiScale).clamp(11.0, 20.0)),
        border: Border.all(color: const Color(0x665EEAD4)),
        boxShadow: const [
          BoxShadow(color: Color(0x99000000), blurRadius: 18, offset: Offset(0, 6)),
        ],
      ),
      child: Stack(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(padH, 3, padH, padV),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                // Draggable Top Handle Bar with Scale Controls & Reset
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanUpdate: (d) => onMoveDelta(d.delta),
                  onPanEnd: (_) => onGestureEnd(),
                  onDoubleTap: _resetKeyboardDock,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 3, bottom: 5),
                    child: Row(
                      children: [
                        Icon(Icons.drag_indicator_rounded,
                            color: GlacierColors.muted, size: (15 * uiScale).clamp(12.5, 18.0)),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Row(
                            children: [
                              Container(
                                width: 32,
                                height: 3.5,
                                decoration: BoxDecoration(
                                  color: const Color(0x6694A3B8),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                              ),
                              const SizedBox(width: 7),
                              Flexible(
                                child: Text(
                                  '拖动移动 · $pct%',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: GlacierColors.muted,
                                    fontSize: (10.5 * uiScale).clamp(9.0, 12.5),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        miniCtrlBtn(
                          icon: Icons.remove_rounded,
                          tooltip: '缩小软键盘',
                          onTap: () {
                            setState(() => _kbScale = (_kbScale - 0.1).clamp(0.65, 1.50));
                            _persistKeyboardDockLayout();
                          },
                        ),
                        miniCtrlBtn(
                          icon: Icons.add_rounded,
                          tooltip: '放大软键盘',
                          onTap: () {
                            setState(() => _kbScale = (_kbScale + 0.1).clamp(0.65, 1.50));
                            _persistKeyboardDockLayout();
                          },
                        ),
                        miniCtrlBtn(
                          icon: Icons.restart_alt_rounded,
                          tooltip: '重置位置与大小',
                          onTap: _resetKeyboardDock,
                        ),
                        miniCtrlBtn(
                          icon: Icons.keyboard_hide_rounded,
                          tooltip: '收起软键盘',
                          onTap: () {
                            _imeFocusNode.unfocus();
                            setState(() => _showKeyboardDock = false);
                            _ensureCanvasFocus();
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                ValueListenableBuilder<int>(
                  valueListenable: ctl.modifiersNotifier,
                  builder: (context, _, __) => SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _KeyBtn('Ctrl', scale: uiScale, active: ctl.ctrlLocked, onTap: () => ctl.toggleModifier('ctrl')),
                        _KeyBtn('Alt', scale: uiScale, active: ctl.altLocked, onTap: () => ctl.toggleModifier('alt')),
                        _KeyBtn('Shift', scale: uiScale, active: ctl.shiftLocked, onTap: () => ctl.toggleModifier('shift')),
                        _KeyBtn('Win', scale: uiScale, active: ctl.winLocked, onTap: () => ctl.toggleModifier('win')),
                        _KeyBtn('Esc', scale: uiScale, onTap: () => ctl.tapKey('VK_ESCAPE')),
                        _KeyBtn('Tab', scale: uiScale, onTap: () => ctl.tapKey('VK_TAB')),
                        _KeyBtn('复制', scale: uiScale, onTap: () => ctl.tapKey('VK_C', forceCtrl: true)),
                        _KeyBtn('粘贴', scale: uiScale, onTap: () => ctl.tapKey('VK_V', forceCtrl: true)),
                        _KeyBtn('撤回', scale: uiScale, onTap: () => ctl.tapKey('VK_Z', forceCtrl: true)),
                        _KeyBtn('切窗口', scale: uiScale, onTap: () => ctl.tapKey('VK_TAB', forceAlt: true)),
                        _KeyBtn('显示桌面', scale: uiScale, onTap: () => ctl.tapKey('VK_D', forceWin: true)),
                        _KeyBtn('任务管理器', scale: uiScale,
                            onTap: () => ctl.tapKey('VK_ESCAPE', forceCtrl: true, forceShift: true)),
                      ],
                    ),
                  ),
                ),
                SizedBox(height: gap),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _KeyBtn('←', scale: uiScale, onTap: () => ctl.tapKey('VK_LEFT')),
                      _KeyBtn('↑', scale: uiScale, onTap: () => ctl.tapKey('VK_UP')),
                      _KeyBtn('↓', scale: uiScale, onTap: () => ctl.tapKey('VK_DOWN')),
                      _KeyBtn('→', scale: uiScale, onTap: () => ctl.tapKey('VK_RIGHT')),
                      _KeyBtn('退格', scale: uiScale, onTap: () => ctl.tapKey('VK_BACK')),
                      _KeyBtn('Del', scale: uiScale, onTap: () => ctl.tapKey('VK_DELETE')),
                      _KeyBtn('回车', scale: uiScale, onTap: () => ctl.tapKey('VK_RETURN')),
                      _KeyBtn('空格', scale: uiScale, onTap: () => ctl.tapKey('VK_SPACE')),
                      _KeyBtn('PgUp', scale: uiScale, onTap: () => ctl.tapKey('VK_PRIOR')),
                      _KeyBtn('PgDn', scale: uiScale, onTap: () => ctl.tapKey('VK_NEXT')),
                      _KeyBtn('Fn',
                          scale: uiScale,
                          active: _showFnRow,
                          onTap: () => setState(() => _showFnRow = !_showFnRow)),
                    ],
                  ),
                ),
                if (_showFnRow) ...[
                  SizedBox(height: gap),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 1; i <= 12; i++)
                          _KeyBtn('F$i', scale: uiScale, onTap: () => ctl.tapKey('VK_F$i')),
                      ],
                    ),
                  ),
                ],
                SizedBox(height: gap),
                Padding(
                  padding: const EdgeInsets.only(right: 32),
                  child: Row(
                    children: [
                      Expanded(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(minHeight: (34.0 * uiScale).clamp(28.0, 44.0)),
                          child: TextField(
                            controller: _imeTextCtl,
                            focusNode: _imeFocusNode,
                            textInputAction: TextInputAction.send,
                            style: TextStyle(color: GlacierColors.ink, fontSize: fontSize),
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: '软键盘输入中文（外接键盘可直接打字）',
                              hintStyle: TextStyle(
                                  color: GlacierColors.muted,
                                  fontSize: (11.2 * uiScale).clamp(9.2, 13.0)),
                              contentPadding: EdgeInsets.symmetric(
                                horizontal: (11.0 * uiScale).clamp(8.0, 14.0),
                                vertical: (8.0 * uiScale).clamp(6.0, 11.0),
                              ),
                              filled: true,
                              fillColor: const Color(0x88030812),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: const BorderSide(color: Color(0x28FFFFFF)),
                              ),
                            ),
                            onSubmitted: (val) {
                              if (val.isNotEmpty) {
                                ctl.sendText(val);
                                _imeTextCtl.clear();
                              } else {
                                ctl.tapKey('VK_RETURN');
                              }
                            },
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: GlacierColors.accent,
                          foregroundColor: GlacierColors.accentInk,
                          minimumSize: Size((52.0 * uiScale).clamp(44.0, 74.0), (34.0 * uiScale).clamp(28.0, 44.0)),
                          padding: EdgeInsets.symmetric(horizontal: (10.0 * uiScale).clamp(8.0, 16.0)),
                        ),
                        onPressed: () {
                          final text = _imeTextCtl.text;
                          if (text.isNotEmpty) {
                            ctl.sendText(text);
                            _imeTextCtl.clear();
                          } else {
                            ctl.tapKey('VK_RETURN');
                          }
                        },
                        child: Text('发送',
                            style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: (12.0 * uiScale).clamp(10.0, 14.5))),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            ),
          ),
          // Bottom-Right Corner Diagonal Resize Handle (>=40x40dp touch target)
          Positioned(
            right: 0,
            bottom: 0,
            child: Tooltip(
              message: '拖拽缩放软键盘',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (d) => onResizeDelta(d.delta, fromLeft: false),
                onPanEnd: (_) => onGestureEnd(),
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: Align(
                    alignment: Alignment.bottomRight,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6, bottom: 6),
                      child: Icon(
                        Icons.open_in_full_rounded,
                        color: const Color(0xCC5EEAD4),
                        size: (14.5 * uiScale).clamp(12.5, 18.0),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusOverlay() {
    return Container(
      color: const Color(0xB8030812),
      alignment: Alignment.center,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: GlacierGlassCard(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_exitingSession) ...[
                const Icon(
                  Icons.link_off_rounded,
                  color: GlacierColors.accent,
                  size: 30,
                ),
                const SizedBox(height: 12),
                const Text(
                  '正在安全断开远控并返回主界面...',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: GlacierColors.ink,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ] else if (ctl.waitingPassword) ...[
                const Icon(Icons.lock_outline_rounded,
                    color: GlacierColors.accent, size: 32),
                const SizedBox(height: 10),
                Text(
                  '输入电脑连接密码 (${widget.peerId})',
                  style: const TextStyle(
                    color: GlacierColors.ink,
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (ctl.errorText.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(ctl.errorText,
                      style: const TextStyle(
                          color: Color(0xFFFDA4AF), fontSize: 12.5)),
                ],
                const SizedBox(height: 12),
                TextField(
                  controller: _reauthPwCtl,
                  focusNode: _pwFocusNode,
                  obscureText: !_reauthPwVisible,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) {
                    final pw = _reauthPwCtl.text.trim();
                    if (pw.isNotEmpty) {
                      _pwFocusNode.unfocus();
                      widget.store.upsertComputer(
                        id: widget.peerId,
                        password: pw,
                        name: widget.peerTitle,
                      );
                      ctl.submitPassword(pw);
                      _ensureCanvasFocus();
                    }
                  },
                  style: const TextStyle(color: GlacierColors.ink),
                  decoration: InputDecoration(
                    hintText: '输入电脑端显示的固定密码',
                    hintStyle: const TextStyle(color: GlacierColors.muted),
                    filled: true,
                    fillColor: const Color(0x88030812),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _reauthPwVisible ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                        color: GlacierColors.muted,
                        size: 20,
                      ),
                      onPressed: () => setState(() => _reauthPwVisible = !_reauthPwVisible),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _exitingSession ? null : () => unawaited(_requestExitSession()),
                      child: const Text('返回'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: GlacierColors.accent,
                        foregroundColor: GlacierColors.accentInk,
                      ),
                      onPressed: () {
                        final pw = _reauthPwCtl.text.trim();
                        if (pw.isNotEmpty) {
                          _pwFocusNode.unfocus();
                          widget.store.upsertComputer(
                            id: widget.peerId,
                            password: pw,
                            name: widget.peerTitle,
                          );
                          ctl.submitPassword(pw);
                          _ensureCanvasFocus();
                        }
                      },
                      child: const Text('确认连接',
                          style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ],
                ),
              ] else if (ctl.errorText.isNotEmpty) ...[
                const Icon(Icons.error_outline_rounded,
                    color: GlacierColors.danger, size: 34),
                const SizedBox(height: 10),
                Text(
                  ctl.errorText,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: GlacierColors.ink,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    OutlinedButton(
                      onPressed: _exitingSession ? null : () => unawaited(_requestExitSession()),
                      child: const Text('退出会话'),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: GlacierColors.accent,
                        foregroundColor: GlacierColors.accentInk,
                      ),
                      onPressed: ctl.reconnect,
                      child: const Text('立即重试',
                          style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ],
                ),
              ] else ...[
                const RepaintBoundary(
                  child: SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.6,
                      color: GlacierColors.accent,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  ctl.statusText,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: GlacierColors.ink,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '目标设备 ${widget.peerId}',
                  style: const TextStyle(
                    color: GlacierColors.muted,
                    fontSize: 12,
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      ),
      ),
    );
  }
}

class _RemoteCursorAndFallbackPainter extends CustomPainter {
  final RemoteSessionController ctl;
  final RemoteCanvasLayout layout;
  final bool paintFallbackVideo;
  final bool showCursor;

  _RemoteCursorAndFallbackPainter({
    required this.ctl,
    required this.layout,
    required this.paintFallbackVideo,
    required this.showCursor,
  }) : super(repaint: ctl.canvasRepaint);

  static final Paint _videoPaint = Paint();
  static final Paint _cursorImgPaint = Paint()..filterQuality = FilterQuality.medium;
  static final Paint _cursorFillPaint = Paint()
    ..color = Colors.white
    ..style = PaintingStyle.fill;
  static final Paint _cursorStrokePaint = Paint()
    ..color = Colors.black87
    ..strokeWidth = 1.2
    ..style = PaintingStyle.stroke;
  static final Path _cursorPath = Path();

  @override
  void paint(Canvas canvas, Size size) {
    if (paintFallbackVideo) {
      final img = ctl.desktopFrame;
      if (img != null) {
        final src = Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble());
        _videoPaint.filterQuality =
            (layout.effectiveScale - 1.0).abs() < 0.01 ? FilterQuality.none : FilterQuality.low;
        canvas.drawImageRect(img, src, layout.destRect, _videoPaint);
      }
    }

    if (!ctl.connected || !showCursor) return;

    final curViewPos = layout.remoteToViewport(ctl.cursorPosition);
    final cImg = ctl.cursorImage;
    if (cImg != null) {
      // Scale Windows cursor proportionally 1:1 with the remote desktop scale
      final scale = layout.effectiveScale.clamp(0.38, 2.5);
      final dst = Rect.fromLTWH(
        curViewPos.dx - ctl.cursorHotspot.dx * scale,
        curViewPos.dy - ctl.cursorHotspot.dy * scale,
        cImg.width * scale,
        cImg.height * scale,
      );
      canvas.drawImageRect(
        cImg,
        Rect.fromLTWH(0, 0, cImg.width.toDouble(), cImg.height.toDouble()),
        dst,
        _cursorImgPaint,
      );
    } else {
      _cursorPath
        ..reset()
        ..moveTo(curViewPos.dx, curViewPos.dy)
        ..lineTo(curViewPos.dx, curViewPos.dy + 16)
        ..lineTo(curViewPos.dx + 4.3, curViewPos.dy + 12.2)
        ..lineTo(curViewPos.dx + 7.6, curViewPos.dy + 18.6)
        ..lineTo(curViewPos.dx + 10.0, curViewPos.dy + 17.4)
        ..lineTo(curViewPos.dx + 6.7, curViewPos.dy + 11.0)
        ..lineTo(curViewPos.dx + 11.8, curViewPos.dy + 11.0)
        ..close();
      canvas.drawPath(_cursorPath, _cursorFillPaint);
      canvas.drawPath(_cursorPath, _cursorStrokePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _RemoteCursorAndFallbackPainter oldDelegate) {
    return oldDelegate.layout.destRect != layout.destRect ||
        oldDelegate.paintFallbackVideo != paintFallbackVideo ||
        oldDelegate.showCursor != showCursor;
  }
}

class _PillIconBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final bool danger;
  final bool badgeDot;
  final Color? customColor;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const _PillIconBtn({
    required this.icon,
    required this.label,
    this.active = false,
    this.danger = false,
    this.badgeDot = false,
    this.customColor,
    required this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final fg = customColor ??
        (danger
            ? const Color(0xFFFDA4AF)
            : active
                ? GlacierColors.accent
                : GlacierColors.sub);
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(icon, size: 15, color: fg),
                if (badgeDot)
                  Positioned(
                    right: -3,
                    top: -3,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: const BoxDecoration(
                        color: Color(0xFFF43F5E),
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 3),
            Text(label,
                style: TextStyle(
                    color: fg, fontSize: 11.5, fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }
}

class _KeyBtn extends StatelessWidget {
  final String label;
  final bool active;
  final double scale;
  final VoidCallback onTap;

  const _KeyBtn(this.label, {this.active = false, this.scale = 1.0, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final s = scale.clamp(0.70, 1.40);
    final radius = BorderRadius.circular((8.0 * s).clamp(6.0, 11.0));
    return Padding(
      padding: EdgeInsets.only(right: (5.0 * s).clamp(3.0, 7.0)),
      child: Semantics(
        button: true,
        selected: active,
        label: label,
        child: Material(
          color: active ? GlacierColors.accent : const Color(0x22FFFFFF),
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              HapticFeedback.lightImpact();
              onTap();
            },
            borderRadius: radius,
            splashColor: active ? const Color(0x33042420) : const Color(0x335EEAD4),
            highlightColor: active ? const Color(0x22042420) : const Color(0x1E5EEAD4),
            child: Container(
              constraints: BoxConstraints(minHeight: (34.0 * s).clamp(30.0, 42.0)),
              alignment: Alignment.center,
              padding: EdgeInsets.symmetric(
                horizontal: (10.5 * s).clamp(7.0, 15.0),
                vertical: (7.0 * s).clamp(5.0, 10.5),
              ),
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(
                  color: active ? GlacierColors.accent : const Color(0x28FFFFFF),
                ),
              ),
              child: Text(
                label,
                style: TextStyle(
                  color: active ? GlacierColors.accentInk : GlacierColors.ink,
                  fontSize: (12.0 * s).clamp(9.8, 15.5),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ChoiceChipBtn extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ChoiceChipBtn({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? GlacierColors.accent : const Color(0x16FFFFFF),
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: selected ? GlacierColors.accent : const Color(0x26FFFFFF),
          ),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: selected ? GlacierColors.accentInk : GlacierColors.ink,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
