import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../bridge/native_surface_bridge.dart';
import '../bridge/rustdesk_bridge.dart';
import '../core/cursor_shape_cache.dart';
import '../core/hardware_input_mapper.dart';
import '../core/lan_hint_cipher.dart';
import '../core/loopback_relay_guard.dart';
import '../core/peer_store.dart';
import '../core/remote_input_queue.dart';
import '../core/remote_inbox_resolver.dart';

class RemoteDisplayInfo {
  final int index;
  final int width;
  final int height;

  const RemoteDisplayInfo({
    required this.index,
    required this.width,
    required this.height,
  });
}

class RemoteFileItem {
  final String name;
  final bool isDir;
  final int size;
  final int modifiedSec;

  const RemoteFileItem({
    required this.name,
    required this.isDir,
    required this.size,
    required this.modifiedSec,
  });
}

class TransferStatus {
  final int jobId;
  final String label;
  final double progress;
  final String speedText;
  final bool done;
  final String error;

  const TransferStatus({
    required this.jobId,
    required this.label,
    this.progress = 0.0,
    this.speedText = '',
    this.done = false,
    this.error = '',
  });
}

class PrivacyModeOption {
  final String key;
  final String label;

  const PrivacyModeOption({required this.key, required this.label});
}

class SpectatorDevice {
  final String viewerId;
  final String deviceName;
  final double joinedAt;

  const SpectatorDevice({
    required this.viewerId,
    required this.deviceName,
    required this.joinedAt,
  });

  factory SpectatorDevice.fromJson(Map<dynamic, dynamic> map) {
    return SpectatorDevice(
      viewerId: map['viewer_id']?.toString() ?? '',
      deviceName: map['device_name']?.toString() ?? '远控设备',
      joinedAt: (map['joined_at'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class PeerHubMessage {
  final String id;
  final String sender; // 'pc' | 'tablet'
  final String senderName;
  final String kind; // 'text' | 'file' | 'folder' | 'archive'
  final String text;
  final String fileName;
  final int fileSize;
  final String relPath;
  final double ts;

  const PeerHubMessage({
    required this.id,
    required this.sender,
    required this.senderName,
    required this.kind,
    this.text = '',
    this.fileName = '',
    this.fileSize = 0,
    this.relPath = '',
    required this.ts,
  });

  factory PeerHubMessage.fromJson(Map<dynamic, dynamic> map) {
    return PeerHubMessage(
      id: map['id']?.toString() ?? '',
      sender: map['sender']?.toString() ?? 'pc',
      senderName: map['sender_name']?.toString() ?? '',
      kind: map['kind']?.toString() ?? 'text',
      text: map['text']?.toString() ?? '',
      fileName: map['file_name']?.toString() ?? '',
      fileSize: (map['file_size'] as num?)?.toInt() ?? 0,
      relPath: map['rel_path']?.toString() ?? '',
      ts: (map['ts'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class _QueuedUploadItem {
  final String localPath;
  final String remoteDest;
  final String fileName;
  final String targetDir;
  final bool isDir;
  final int index;
  final int total;

  const _QueuedUploadItem({
    required this.localPath,
    required this.remoteDest,
    required this.fileName,
    required this.targetDir,
    this.isDir = false,
    required this.index,
    required this.total,
  });
}

class RemoteSessionController extends ChangeNotifier {
  static const hostChannel = MethodChannel('remotedesk/host');
  static const String appVersion = '5.0.2';
  static String installedAppVersion = appVersion;

  static Future<String> refreshInstalledAppVersion() async {
    try {
      final raw = await hostChannel.invokeMethod<String>('getAppVersion');
      if (raw != null && raw.trim().isNotEmpty) {
        installedAppVersion = raw.trim();
      }
    } catch (_) {}
    return installedAppVersion;
  }

  static List<int> parseVersionTuple(String ver) {
    final raw = ver.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first;
    final dashIdx = raw.indexOf('-');
    final core = dashIdx >= 0 ? raw.substring(0, dashIdx) : raw;
    final pre = dashIdx >= 0 ? raw.substring(dashIdx + 1) : '';
    final out = <int>[];
    for (final seg in core.split('.')) {
      final digits = seg.replaceAll(RegExp(r'[^0-9]'), '');
      out.add(digits.isEmpty ? 0 : (int.tryParse(digits) ?? 0));
    }
    while (out.length < 4) {
      out.add(0);
    }
    return [...out.take(4), pre.isNotEmpty ? 0 : 1];
  }

  static bool isNewerVersion(String remoteVer, [String? localVer]) {
    if (remoteVer.trim().isEmpty) return false;
    final effLocal = (localVer != null && localVer.trim().isNotEmpty)
        ? localVer
        : installedAppVersion;
    final r = parseVersionTuple(remoteVer);
    final l = parseVersionTuple(effLocal);
    for (var i = 0; i < 5; i++) {
      if (r[i] != l[i]) return r[i] > l[i];
    }
    return false;
  }

  final RustDeskNativeBridge bridge;
  final NativeSurfaceBridge? _surfaceBridge = NativeSurfaceBridge.tryOpen();
  final String peerId;
  String password;
  String savedLanIp;
  final String mobileAccessCode;
  final String mobileClientUid;
  final String mobileDeviceName;
  final Future<void> Function()? ensureServerReady;
  final Future<bool> Function(String failedHost)? recoverPeerRoute;
  final Future<bool> Function(String serverHost)? refreshNodeAuthorization;
  final Future<void> Function(String lanIp)? onLanIpDiscovered;
  final void Function(String message)? onUiNotice;
  final void Function(String reason)? onMobileAuthRevoked;
  final void Function(String reason)? onSessionForceClosed;
  final String viewerSessionId = const Uuid().v4();
  UuidValue sessionId = UuidValue.fromByteList(const Uuid().v4obj().toBytes());
  UuidValue? _fileSessionId;

  /// Dedicated repaint notifier for the lightweight cursor overlay (and software fallback).
  /// Zero-copy `SurfaceTexture` frames bypass CustomPaint completely on the GPU raster thread.
  final ValueNotifier<int> canvasRepaint = ValueNotifier<int>(0);
  /// High-frequency scoped notifiers so FPS/delay ticks, transfer progress bars, hub polls,
  /// and modifier toggles never rebuild the full remote video canvas or floating pill subtree.
  final ValueNotifier<int> telemetryNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> transferNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> hubVersionNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> modifiersNotifier = ValueNotifier<int>(0);
  String _cachedActiveServerHost = '';
  int _lastProgressNotifyMs = 0;
  _PendingMoveSlot? _trailingMoveSlot;
  int _trailingMoveEpoch = -1;
  UuidValue? _trailingMoveSessionId;

  void _emitTelemetry() {
    if (!_disposed) telemetryNotifier.value++;
  }

  void _emitTransfer() {
    if (!_disposed) transferNotifier.value++;
  }

  void _emitHubVersion() {
    if (!_disposed) hubVersionNotifier.value++;
  }

  void _emitModifiers() {
    if (!_disposed) modifiersNotifier.value++;
  }

  void _resetUploadQueue() {
    for (final q in _uploadQueue) {
      _cleanupStagedPath(q.localPath);
    }
    _uploadQueue.clear();
    _activeUploadBatchTotal = 0;
    _activeUploadTargetDir = '';
  }

  String _getCachedActiveServer() {
    final cached = _cachedActiveServerHost.trim();
    if (cached.isNotEmpty) return cached;
    final fresh = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
    if (fresh.isNotEmpty) _cachedActiveServerHost = fresh;
    return fresh;
  }

  StreamSubscription<RdUiEvent>? _sub;
  StreamSubscription<RdUiEvent>? _fileSub;
  Timer? _fpsTimer;
  Timer? _peerStatusTimer;
  Timer? _sessionSyncTimer;
  Timer? _nodeAuthKeepaliveTimer;
  Timer? _hubPollTimer;
  bool _fetchingHub = false;
  int _hubClearEpoch = 0;
  bool _savingDownload = false;
  final List<({int id, String localTempPath, String fileName, bool isDir})> _downloadSaveQueue = [];
  Timer? _connectWatchdogTimer;
  Timer? _dirLoadTimer;
  Timer? _resumeProbeTimer;
  bool _disposed = false;
  Future<void>? _disconnectFuture;
  bool _headlessFileOnly = false;
  bool _inBackground = false;
  bool _needsReconnectOnResume = false;
  bool _reconnecting = false;
  String _missingPeerOnNode = '';
  bool _inFpsTick = false;
  bool _pollingLockStatus = false;
  bool _peerInfoReceived = false;
  int _sessionEpoch = 0;
  int _lastUrgentKeyframeMs = 0;
  int _firstFrameWaitTicks = 0;
  int _decodeStallHalfTicks = 0;
  int _systemUiDepth = 0;
  int _lastSystemUiClosedMs = 0;
  int _autoReconnectAttempts = 0;
  bool _decodingFallbackFrame = false;
  bool _fileSessionConnected = false;
  Future<bool>? _fileSessionStartFuture;
  Future<void>? _fileSessionCloseFuture;
  int _fileSessionGeneration = 0;
  Completer<bool>? _fileReadyCompleter;
  bool hwZeroCopyActive = false;
  bool usingDartImageFallback = false;
  bool remoteScreenLocked = false;
  bool remoteDisplayOff = false;
  bool _userRequestedStandbyInSession = false;
  bool _autoWakeStandbySent = false;
  int _lockStateGraceUntilMs = 0;
  int _displayPowerGraceUntilMs = 0;
  bool _manualLockHeld = false;
  bool _hostConfirmedLockCapable = false;
  late final HttpClient _gateHttpClient = HttpClient()
    ..connectionTimeout = const Duration(milliseconds: 800)
    ..idleTimeout = const Duration(seconds: 6);

  // Zero-Copy Native GPU SurfaceTexture State
  int? videoTextureId;
  int? _pendingDisposeTextureId;
  int _nativeWindowPtr = 0;
  int _lastSurfaceWidth = 0;
  int _lastSurfaceHeight = 0;
  bool hasReceivedVideoFrame = false;
  int deviceMaxRefreshHz = 60;

  // Connection & Video State
  String statusText = '正在连接云端 200M 专线...';
  bool connected = false;
  bool waitingPassword = false;
  String errorText = '';
  String peerHostname = '';
  String peerPlatform = 'Windows';

  ui.Image? desktopFrame;
  ui.Image? cursorImage;
  Offset cursorHotspot = Offset.zero;
  Offset cursorPosition = const Offset(960, 540);
  late final CursorShapeCache<ui.Image> _cursorCache = CursorShapeCache<ui.Image>(
    maxEntries: 64,
    onDispose: (img) => img.dispose(),
  );
  final Set<String> _fetchingCursorIds = <String>{};

  int currentDisplay = 0;
  List<RemoteDisplayInfo> displays = const [
    RemoteDisplayInfo(index: 0, width: 1920, height: 1080),
  ];
  List<({int width, int height})> supportedResolutions = const [];
  bool isLanDirect = false;
  bool _isPeerToPeer = false;
  String get connectionRoute => isLanDirect ? '局域网' : (_isPeerToPeer ? '点对点' : '中继');
  bool vpnBypassActive = false;
  bool deviceVpnActive = false;
  bool deviceHasInternet = true;
  String _activeDialTarget = '';
  bool _lanFallbackUsed = false;
  bool _vpnFallbackUsed = false;

  int _framesThisSecond = 0;
  int _hwFramesThisSecond = 0;
  final Stopwatch _fpsWindow = Stopwatch()..start();
  final Stopwatch _videoDeliveryAge = Stopwatch()..start();
  final Stopwatch _lastVideoRefresh = Stopwatch();
  int _hwWarmupPacketsThisSecond = 0;
  int _lastHwFrames = -1;
  int currentFps = 0;
  int targetFps;
  String preferredCodec; // 'auto', 'h265', 'h264', 'vp9'
  String activeCodecName = '';
  String delayText = '';
  String hwDecodeSummary = '';

  // Controls & Privacy Mode State
  PointerInputMode inputMode;
  double trackpadSensitivity;
  double mouseSensitivity;
  bool pointerCaptureActive = false;
  bool pointerCapturePausedForUi = false;
  double _capturedScrollCarryX = 0.0;
  double _capturedScrollCarryY = 0.0;
  bool reverseScroll;

  bool get directTouchMode => inputMode == PointerInputMode.touch;
  set directTouchMode(bool value) {
    inputMode = value ? PointerInputMode.touch : PointerInputMode.trackpad;
  }
  bool audioMuted = false;
  String imageQuality = 'balanced'; // 'best', 'balanced', 'low'
  bool privacyModeSupported = true;
  bool privacyModeEnabled = false;
  bool physicalPrivacyBlack = false;
  bool exclusiveModeEnabled = false;
  bool isPrimaryController = true;
  List<SpectatorDevice> spectators = const [];
  bool _syncingPeerSession = false;
  bool _exclusiveToggleBusy = false;
  bool _usingDwmPrivacyBlack = false;
  int _privacyBlackGraceUntilMs = 0;
  String activePrivacyImpl = '';
  List<PrivacyModeOption> privacyModeImpls = const [];
  bool _privacyToggleBusy = false;
  int _privacyTransitionGraceUntilMs = 0;

  // Virtual sticky modifiers (soft keyboard dock)
  bool ctrlLocked = false;
  bool altLocked = false;
  bool shiftLocked = false;
  bool winLocked = false;

  // Physical external keyboard & mouse/trackpad state
  bool _hwCtrl = false;
  bool _hwAlt = false;
  bool _hwShift = false;
  bool _hwMeta = false;
  bool _touchLeftButtonDown = false;
  final Set<int> _pressedUsbHid16 = <int>{};
  final Set<String> _pressedLegacyKeys = <String>{};
  bool usingHardwarePointer = false;
  final HardwarePointerTracker _hwPointer = HardwarePointerTracker();
  final RemoteInputQueue _inputQueue = RemoteInputQueue();
  int _lastHoverSendUs = 0;
  int _lastLocalPointerUs = 0;
  int _lastHardwareTypingUs = 0;
  Offset _cursorAtLastTyping = Offset.zero;
  Timer? _trailingHoverTimer;
  Offset? _pendingTrailingPos;
  int _pendingTrailingButtons = 0;
  Offset _trackpadPanRemainder = Offset.zero;
  Offset _pointerScrollRemainder = Offset.zero;

  // File Transfer & Dedicated PC Inbox State
  String remoteHomePath = '';
  String remoteCurrentPath = '';
  List<String> _homeEntryNames = const [];
  bool _probingHomeForInbox = false;
  Completer<void>? _homeProbeCompleter;
  List<RemoteFileItem> remoteEntries = const [];
  bool loadingRemoteDir = false;
  String fileErrorText = '';
  TransferStatus? activeTransfer;
  int _nextJobId = 100;
  final Set<int> _mkdirJobIds = <int>{};
  final List<_QueuedUploadItem> _uploadQueue = <_QueuedUploadItem>[];
  String _activeUploadTargetDir = '';
  int _activeUploadBatchTotal = 0;
  final Map<int, String> _stagedUploadCleanup = {};
  final Map<int, ({String fileName, bool isDir, int fileSize, bool toInbox})> _pendingInboxHubNotices = {};
  final Map<int, ({String localTempPath, String fileName, bool isDownload, bool isDir})> _pendingDownloads = {};

  // Visual Communication & File/Folder Hub State
  List<PeerHubMessage> hubMessages = const [];
  bool loadingHub = false;
  String latestServerVersion = '';
  String latestReleaseNotes = '';
  String latestApkDownloadUrl = '';

  RemoteSessionController({
    required this.bridge,
    required this.peerId,
    required this.password,
    bool directTouchMode = false,
    PointerInputMode? initialInputMode,
    required this.trackpadSensitivity,
    this.mouseSensitivity = 1.0,
    this.savedLanIp = '',
    this.mobileAccessCode = '',
    this.mobileClientUid = '',
    this.mobileDeviceName = '平板/手机端',
    this.preferredCodec = 'h264',
    this.targetFps = 60,
    this.reverseScroll = false,
    this.ensureServerReady,
    this.recoverPeerRoute,
    this.refreshNodeAuthorization,
    this.onLanIpDiscovered,
    this.onUiNotice,
    this.onMobileAuthRevoked,
    this.onSessionForceClosed,
  }) : inputMode = initialInputMode ??
            (directTouchMode ? PointerInputMode.touch : PointerInputMode.trackpad) {
    if (inputMode == PointerInputMode.mouse) {
      usingHardwarePointer = true;
    }
  }

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
    }
  }

  void _repaintCanvas() {
    if (!_disposed) {
      canvasRepaint.value++;
    }
  }

  Future<T?> _withSystemUiGuard<T>(Future<T?> Function() fn) async {
    _systemUiDepth++;
    try {
      return await fn();
    } finally {
      _systemUiDepth = (_systemUiDepth - 1).clamp(0, 100);
      _lastSystemUiClosedMs = DateTime.now().millisecondsSinceEpoch;
    }
  }

  Size get currentRemoteSize {
    if (currentDisplay >= 0 && currentDisplay < displays.length) {
      final d = displays[currentDisplay];
      return Size(d.width.toDouble(), d.height.toDouble());
    }
    return const Size(1920, 1080);
  }

  String get resolvedPcInboxDir => RemoteInboxResolver.resolveInboxDir(
        remoteHomePath: remoteHomePath,
        homeDirEntryNames: _homeEntryNames,
      );

  bool get shouldCaptureHardwareMouse =>
      connected &&
      !waitingPassword &&
      !remoteDisplayOff &&
      errorText.isEmpty &&
      inputMode == PointerInputMode.mouse &&
      !pointerCapturePausedForUi;

  Future<void> syncPointerCapture() async {
    if (_disposed) return;
    final wantCapture = shouldCaptureHardwareMouse;
    try {
      final res = await hostChannel.invokeMethod<bool>('setPointerCapture', wantCapture);
      pointerCaptureActive = res == true;
      if (wantCapture) {
        await setSystemPointerHidden(true);
      }
    } catch (_) {
      pointerCaptureActive = false;
    }
  }

  Future<void> setInputMode(PointerInputMode mode) async {
    releaseAllRemoteInputs();
    inputMode = mode;
    pointerCapturePausedForUi = false;
    if (mode == PointerInputMode.mouse) {
      usingHardwarePointer = true;
    }
    notifyListeners();
    await syncPointerCapture();
  }

  Future<void> pausePointerCaptureForUi() async {
    if (inputMode != PointerInputMode.mouse) {
      await setSystemPointerHidden(false);
      return;
    }
    pointerCapturePausedForUi = true;
    await syncPointerCapture();
    await setSystemPointerHidden(false);
    notifyListeners();
  }

  Future<void> resumePointerCaptureAfterUi() async {
    if (_disposed) return;
    pointerCapturePausedForUi = false;
    if (connected) {
      await setSystemPointerHidden(true);
    }
    await syncPointerCapture();
    notifyListeners();
  }

  Future<dynamic> _onHostMethodCall(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'onHostWindowBlur':
        releaseAllRemoteInputs();
      case 'onNetworkChanged':
        if (connected && !_inBackground && !_reconnecting) {
          final elapsedBefore = _videoDeliveryAge.elapsedMilliseconds;
          unawaited(refreshVideo());
          _resumeProbeTimer?.cancel();
          _resumeProbeTimer = Timer(const Duration(seconds: 4), () {
            if (_disposed || !connected || _inBackground || _reconnecting) return;
            // If no frame arrived within 4s of network transition, rebuild the session.
            if (_videoDeliveryAge.elapsedMilliseconds > elapsedBefore + 3500) {
              unawaited(reconnect(reason: '网络已切换，正在自动恢复远控连接...', manual: false));
            }
          });
        }
      case 'onCapturedPointerEvent':
        final args = call.arguments;
        if (args is Map) {
          onCapturedPointerEvent(
            action: (args['action'] as num?)?.toInt() ?? 2,
            buttons: (args['buttons'] as num?)?.toInt() ?? 0,
            actionButton: (args['actionButton'] as num?)?.toInt() ?? 0,
            dx: (args['dx'] as num?)?.toDouble() ?? 0.0,
            dy: (args['dy'] as num?)?.toDouble() ?? 0.0,
            vscroll: (args['vscroll'] as num?)?.toDouble() ?? 0.0,
            hscroll: (args['hscroll'] as num?)?.toDouble() ?? 0.0,
          );
        }
      case 'onSynthesizedMouseButton':
        final args = call.arguments;
        if (args is Map && connected && !waitingPassword) {
          final repeat = (args['repeat'] as num?)?.toInt() ?? 0;
          final down = args['down'] == true;
          // Emit atomic click (move -> down -> up) on initial key-down so swallowed ACTION_UP can NEVER stick a button on Windows!
          if (down && repeat == 0) {
            final btn = args['button']?.toString() ?? 'right';
            clickAt(cursorPosition, button: btn);
          }
        }
    }
    return null;
  }

  /// Native relative capture and the Android generic button/wheel fallback
  /// share one state machine, so duplicate DOWN/BUTTON_PRESS cannot double-click.
  void onCapturedPointerEvent({
    required int action,
    required int buttons,
    int actionButton = 0,
    double dx = 0.0,
    double dy = 0.0,
    double vscroll = 0.0,
    double hscroll = 0.0,
  }) {
    if (_disposed || !shouldCaptureHardwareMouse || remoteDisplayOff) return;
    final isMove = action == 2 || action == 7;
    final nextPos = isMove
        ? CapturedMouseMapper.applyRelativeDelta(
            current: cursorPosition,
            delta: Offset(dx, dy),
            remoteSize: currentRemoteSize,
            sensitivity: mouseSensitivity,
          )
        : cursorPosition;
    if (action == 3) {
      onHardwarePointerCancel(nextPos);
      return;
    }
    // ACTION_BUTTON_* identifies the changed button even on HID drivers with
    // an empty/stale buttonState. ACTION_UP ends the final held button.
    final changedButton = (actionButton & 0x1f) |
        ((actionButton & 0x40) != 0 ? kSecondaryMouseButton : 0);
    final mask = switch (action) {
      0 => buttons != 0 ? buttons : (changedButton != 0 ? changedButton : kPrimaryMouseButton),
      1 => 0,
      11 => _hwPointer.pressedMask | buttons | changedButton,
      12 => changedButton != 0
          ? (_hwPointer.pressedMask | buttons) & ~changedButton
          : buttons,
      _ => buttons,
    };
    onHardwarePointerHoverOrMove(nextPos, mask);

    if (action == 8) {
      final sc = CapturedMouseMapper.mapCapturedScroll(
        vscroll: vscroll,
        hscroll: hscroll,
        carryX: _capturedScrollCarryX,
        carryY: _capturedScrollCarryY,
      );
      _capturedScrollCarryX = sc.carryXOut;
      _capturedScrollCarryY = sc.carryYOut;
      if (sc.wheelDx != 0 || sc.wheelDy != 0) {
        scrollWheel(sc.wheelDy, deltaX: sc.wheelDx);
      }
    }
  }

  Future<void> setSystemPointerHidden(bool hide) async {
    try {
      await hostChannel.invokeMethod('setHideSystemPointer', hide);
    } catch (_) {}
  }

  Future<void> _recreateVideoSurface() async {
    if (_surfaceBridge == null || _disposed) return;
    final oldTex = _pendingDisposeTextureId ?? videoTextureId;
    _pendingDisposeTextureId = null;
    _nativeWindowPtr = 0;
    videoTextureId = null;
    hwZeroCopyActive = false;
    usingDartImageFallback = false;
    _lastHwFrames = -1;
    if (oldTex != null) {
      detachVideoSurfaceFromUi();
      try {
        await WidgetsBinding.instance.endOfFrame
            .timeout(const Duration(milliseconds: 48), onTimeout: () {});
      } catch (_) {}
      try {
        await hostChannel
            .invokeMethod('disposeVideoSurface', oldTex)
            .timeout(const Duration(seconds: 1), onTimeout: () => null);
      } catch (_) {}
    }
    if (_disposed) return;
    final recEpoch = _sessionEpoch;
    try {
      final sz = currentRemoteSize;
      final initW = sz.width > 0 ? sz.width.toInt() : 1920;
      final initH = sz.height > 0 ? sz.height.toInt() : 1080;
      final surf = await hostChannel.invokeMapMethod<String, dynamic>(
        'createVideoSurface',
        {'width': initW, 'height': initH},
      );
      final texId = (surf?['textureId'] as num?)?.toInt();
      final winPtr = (surf?['windowPtr'] as num?)?.toInt() ?? 0;
      if (_disposed || recEpoch != _sessionEpoch) {
        if (texId != null) {
          unawaited(_invokeHostCleanup('disposeVideoSurface', texId));
        }
        return;
      }
      if (texId != null && winPtr != 0) {
        videoTextureId = texId;
        _nativeWindowPtr = winPtr;
        _lastSurfaceWidth = initW;
        _lastSurfaceHeight = initH;
      }
    } catch (_) {}
  }

  Future<void> _preparePhysicalNetwork({bool resetVpnBypass = false}) async {
    try {
      final net = resetVpnBypass
          ? await hostChannel.invokeMapMethod<String, dynamic>(
              'prepareDirectNetwork',
              const {'resetVpnBypass': true},
            )
          : await hostChannel.invokeMapMethod<String, dynamic>('prepareDirectNetwork');
      if (net != null) {
        deviceVpnActive = net['vpnActive'] == true;
        vpnBypassActive = net['boundPhysical'] == true;
        deviceHasInternet = net['hasInternet'] != false;
      }
    } catch (_) {}
  }

  Future<void> _refreshNodeAuthorizationQuietly(String serverHost) async {
    if (_disposed || serverHost.trim().isEmpty || refreshNodeAuthorization == null) return;
    try {
      await refreshNodeAuthorization!(serverHost).timeout(
        const Duration(milliseconds: 1800),
        onTimeout: () => false,
      );
    } catch (_) {}
  }

  Future<void> start() async {
    final startEpoch = ++_sessionEpoch;
    _vpnFallbackUsed = false;
    hostChannel.setMethodCallHandler(_onHostMethodCall);
    await hostChannel.invokeMethod('setSessionActive', true);
    await hostChannel.invokeMethod('setKeepScreenOn', true);
    await _preparePhysicalNetwork(resetVpnBypass: true);
    try {
      final hz = await hostChannel.invokeMethod<int>('setHighRefreshRate', true);
      if (hz != null && hz >= 60) {
        deviceMaxRefreshHz = hz;
      }
    } catch (_) {}

    await _recreateVideoSurface();
    if (_disposed || startEpoch != _sessionEpoch) {
      if (videoTextureId != null) {
        final leakedTex = videoTextureId!;
        videoTextureId = null;
        _nativeWindowPtr = 0;
        unawaited(_invokeHostCleanup('disposeVideoSurface', leakedTex));
      }
      return;
    }

    try {
      await ensureServerReady?.call();
      await bridge.mainSetOption('enable-hwcodec', 'Y');
      await bridge.mainSetOption('codec-preference', preferredCodec);
      hwDecodeSummary = _summarizeHwDecode(bridge.mainSupportedHwdecodingsSync());
    } catch (_) {}

    final activeServer = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
    _cachedActiveServerHost = activeServer;
    if (activeServer.isEmpty) {
      errorText = '未检测到云端专线配置，请返回首页重新扫电脑二维码绑定';
      statusText = errorText;
      notifyListeners();
      return;
    }

    _resetFrameSampling();
    _startFpsTimer();
    await LoopbackRelayGuard.instance.pointToServer(activeServer);
    unawaited(_refreshNodeAuthorizationQuietly(activeServer));
    _nodeAuthKeepaliveTimer?.cancel();
    _nodeAuthKeepaliveTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (_disposed || _inBackground) return;
      final srv = _getCachedActiveServer();
      if (srv.isNotEmpty) {
        unawaited(_refreshNodeAuthorizationQuietly(srv));
      }
    });

    _peerStatusTimer?.cancel();
    unawaited(_pollRemoteLockStatusOnce(activeServer));
    _peerStatusTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_disposed || _inBackground) return;
      final srv = _getCachedActiveServer();
      if (srv.isNotEmpty) {
        unawaited(_pollRemoteLockStatusOnce(srv));
      }
    });

    // Pre-check mobile access code & exclusive anti-spectator lock on Cloud Gate before dialing
    if (password.trim().isNotEmpty) {
      final allowed = await _syncPeerSessionOnce(activeServer, preConnectCheck: true);
      if (_disposed || startEpoch != _sessionEpoch || !allowed) return;
    }

    _sessionSyncTimer?.cancel();
    _sessionSyncTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_disposed || _inBackground) return;
      final srv = _getCachedActiveServer();
      if (srv.isNotEmpty && password.trim().isNotEmpty) {
        unawaited(_syncPeerSessionOnce(srv));
      }
    });

    statusText = '正在探测局域网直连与云专线 ($activeServer) ...';
    notifyListeners();

    final dialTarget = await _resolveFastestDialTarget(activeServer);
    if (_disposed || startEpoch != _sessionEpoch) {
      if (videoTextureId != null) {
        final leakedTex = videoTextureId!;
        videoTextureId = null;
        _nativeWindowPtr = 0;
        unawaited(_invokeHostCleanup('disposeVideoSurface', leakedTex));
      }
      return;
    }
    await _openSessionWithTarget(dialTarget, activeServer: activeServer);
  }

  Future<void> _pollRemoteLockStatusOnce(String activeServer) async {
    if (_pollingLockStatus || _disposed) return;
    final authority = RemoteDeskAppStore.parseGateAuthority(activeServer);
    if (authority.isEmpty || peerId.isEmpty) return;
    _pollingLockStatus = true;
    try {
      final uri = Uri.http(
        authority,
        '/api/public/peer-status',
        {'peer_id': peerId},
      );
      final req = await _gateHttpClient.getUrl(uri).timeout(const Duration(milliseconds: 900));
      final resp = await req.close().timeout(const Duration(milliseconds: 900));
      if (resp.statusCode == 200) {
        final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 600));
        final map = jsonDecode(body);
        if (map is Map && map['ok'] == true && map['found'] == true && map['online'] == true) {
          final remoteHubTs = (map['hub_latest_ts'] as num?)?.toDouble() ?? 0.0;
          final localHubTs = hubMessages.isEmpty ? 0.0 : hubMessages.last.ts;
          if (remoteHubTs > localHubTs) {
            unawaited(fetchHubMessages());
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final lockedNow = map['screen_locked'] == true;
          final dispOffNow = map['display_off'] == true;
          final privBlackNow = map['privacy_black'] == true;
          if (lockedNow) {
            _hostConfirmedLockCapable = true;
          }

          var dirty = false;
          if (dispOffNow && !_userRequestedStandbyInSession && !hasReceivedVideoFrame && !_autoWakeStandbySent) {
            _autoWakeStandbySent = true;
            _displayPowerGraceUntilMs = nowMs + 4500;
            if (password.trim().isNotEmpty) {
              unawaited(sendPeerPowerCommand(
                client: _gateHttpClient,
                serverHost: activeServer,
                peerId: peerId,
                password: password,
                action: 'screen_on',
                mobileCode: mobileAccessCode,
                mobileUid: mobileClientUid,
              ));
            }
          }
          if (nowMs >= _displayPowerGraceUntilMs && remoteDisplayOff != dispOffNow) {
            remoteDisplayOff = dispOffNow;
            dirty = true;
          }
          if (remoteDisplayOff && _peerInfoReceived && !connected && !waitingPassword && errorText.isEmpty) {
            _connectWatchdogTimer?.cancel();
            connected = true;
            statusText = '已连接（电脑待机息屏中）';
            dirty = true;
          }
          if (nowMs >= _privacyBlackGraceUntilMs &&
              (_usingDwmPrivacyBlack || privBlackNow) &&
              physicalPrivacyBlack != privBlackNow) {
            _usingDwmPrivacyBlack = true;
            physicalPrivacyBlack = privBlackNow;
            privacyModeEnabled = privBlackNow;
            dirty = true;
          }

          if (nowMs >= _lockStateGraceUntilMs) {
            if (lockedNow) {
              _manualLockHeld = false;
              if (!remoteScreenLocked) {
                remoteScreenLocked = true;
                dirty = true;
              }
            } else {
              // Only clear remoteScreenLocked when the host has proven it supports WTSSessionInfoEx
              // (`_hostConfirmedLockCapable`) or when lock wasn't manually latched on a legacy host!
              if (_hostConfirmedLockCapable || !_manualLockHeld) {
                if (remoteScreenLocked) {
                  remoteScreenLocked = false;
                  dirty = true;
                }
              }
            }
          }

          if (!_disposed && dirty) {
            notifyListeners();
          }
        }
      }
    } catch (_) {
    } finally {
      _pollingLockStatus = false;
    }
  }

  void _requestUrgentKeyframe() {
    if (_disposed || !connected || remoteDisplayOff) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastUrgentKeyframeMs < 200) return;
    _lastUrgentKeyframeMs = nowMs;
    unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
  }

  Future<String> _resolveFastestDialTarget(String activeServer) async {
    final authority = RemoteDeskAppStore.parseGateAuthority(activeServer);
    final candidates = <LanDirectEndpoint>[];

    // 1. Fetch zero-knowledge encrypted LAN direct hint from Gate (:21120)
    if (authority.isNotEmpty && password.isNotEmpty) {
      try {
        final uri = Uri.http(
          authority,
          '/api/public/lan-hint',
          {
            'peer_id': peerId,
            if (mobileAccessCode.isNotEmpty) 'mcode': mobileAccessCode,
            if (mobileClientUid.isNotEmpty) 'muid': mobileClientUid,
          },
        );
        final req = await _gateHttpClient.getUrl(uri).timeout(const Duration(milliseconds: 800));
        final resp = await req.close().timeout(const Duration(milliseconds: 800));
        if (resp.statusCode == 200) {
          final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 550));
          final map = jsonDecode(body);
          if (map is Map && map['lan_hint'] != null) {
            final ep = LanHintCipher.open(
              blob: map['lan_hint'].toString(),
              peerId: peerId,
              password: password,
            );
            if (ep != null) {
              candidates.add(ep);
              if (ep.host != savedLanIp) {
                savedLanIp = ep.host;
                unawaited(onLanIpDiscovered?.call(ep.host));
              }
            }
          }
        }
      } catch (_) {}
    }

    // 2. Also include cached/QR LAN IP if not already added
    final cached = savedLanIp.trim();
    if (cached.isNotEmpty && !candidates.any((e) => e.host == cached)) {
      candidates.add(LanDirectEndpoint(host: cached, port: 21118));
    }

    // 3. Fast 360ms TCP reachability race on direct-server port (:21118)
    for (final ep in candidates) {
      Socket? probe;
      try {
        probe = await Socket.connect(
          ep.host,
          ep.port,
          timeout: const Duration(milliseconds: 360),
        );
        probe.destroy();
        isLanDirect = true;
        return ep.dialTarget;
      } catch (_) {
        probe?.destroy();
      }
    }

    isLanDirect = false;
    return peerId;
  }

  Future<void> _openSessionWithTarget(
    String dialTarget, {
    required String activeServer,
  }) async {
    _activeDialTarget = dialTarget;
    statusText = isLanDirect
        ? '已命中同网段局域网直连 ($dialTarget) ...'
        : '正在连接云专线 ($activeServer) ...';
    notifyListeners();

    final addErr = bridge.sessionAddSync(
      sessionId: sessionId,
      peerId: dialTarget,
      password: password,
      forceRelay: false,
    );
    if (addErr.isNotEmpty) {
      if (isLanDirect && !_lanFallbackUsed) {
        await _fallbackToCloudSession(activeServer);
        return;
      }
      errorText = addErr;
      statusText = '创建远控会话失败';
      notifyListeners();
      return;
    }

    try {
      await bridge.sessionPeerOption(sessionId, 'codec-preference', preferredCodec);
    } catch (_) {}

    _armConnectWatchdog(activeServer: activeServer);

    final epoch = _sessionEpoch;
    await _sub?.cancel();
    _sub = bridge.sessionStart(sessionId, dialTarget).listen(
      (evt) {
        if (_disposed || epoch != _sessionEpoch) return;
        _onUiEvent(evt);
      },
      onError: (Object err) {
        if (_disposed || epoch != _sessionEpoch) return;
        if (isLanDirect && !connected && !_lanFallbackUsed) {
          unawaited(_fallbackToCloudSession(activeServer));
          return;
        }
        _handleUnexpectedDisconnect(err.toString());
      },
      onDone: () {
        if (_disposed || epoch != _sessionEpoch) return;
        _handleUnexpectedDisconnect('远端会话已断开');
      },
    );
  }

  Future<void> _closeFileSession({bool cancelOpening = true}) {
    if (cancelOpening) {
      _fileSessionGeneration++;
      _fileSessionStartFuture = null;
    }
    return _fileSessionCloseFuture ??= _closeFileSessionNow().whenComplete(() {
      _fileSessionCloseFuture = null;
    });
  }

  Future<void> _closeFileSessionNow() async {
    _dirLoadTimer?.cancel();
    _dirLoadTimer = null;
    final fsub = _fileSub;
    _fileSub = null;
    final oldFid = _fileSessionId;
    _fileSessionId = null;
    _fileSessionConnected = false;
    final pending = _fileReadyCompleter;
    _fileReadyCompleter = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete(false);
    }
    if (fsub != null) {
      try {
        await fsub.cancel().timeout(const Duration(milliseconds: 1200), onTimeout: () {});
      } catch (_) {}
    }
    if (oldFid != null) {
      try {
        await bridge.sessionClose(oldFid).timeout(
          const Duration(milliseconds: 1500),
          onTimeout: () {},
        );
      } catch (_) {}
    }
    if (loadingRemoteDir) {
      loadingRemoteDir = false;
      notifyListeners();
    }
    _resetUploadQueue();
    if (activeTransfer != null && !activeTransfer!.done && activeTransfer!.error.isEmpty) {
      activeTransfer = TransferStatus(
        jobId: activeTransfer!.jobId,
        label: activeTransfer!.label,
        error: '文件通道已断开，请重试',
      );
      _emitTransfer();
    }
  }

  Future<bool> _ensureFileSessionReady() {
    if (_disposed) return Future.value(false);
    if (_fileSessionConnected && _fileSessionId != null) {
      return Future.value(true);
    }
    return _fileSessionStartFuture ??= _startFileSession(
      _sessionEpoch, _fileSessionGeneration,
    );
  }

  Future<bool> _startFileSession(int epoch, int generation) async {
    try {
      await _closeFileSession(cancelOpening: false);
      if (_disposed || epoch != _sessionEpoch || generation != _fileSessionGeneration) {
        return false;
      }
      final target = _activeDialTarget.isNotEmpty ? _activeDialTarget : peerId;
      final fid = UuidValue.fromByteList(const Uuid().v4obj().toBytes());
      final completer = Completer<bool>();
      _fileSessionId = fid;
      _fileReadyCompleter = completer;

      final err = bridge.sessionAddSync(
        sessionId: fid,
        peerId: target,
        password: password,
        isFileTransfer: true,
        forceRelay: false,
      );
      if (err.isNotEmpty) {
        if (_fileSessionId == fid) {
          _fileSessionId = null;
          _fileReadyCompleter = null;
        }
        if (!completer.isCompleted) completer.complete(false);
        return false;
      }

      _fileSub = bridge.sessionStart(fid, target).listen(
        (event) {
          if (_fileSessionId == fid) _onFileUiEvent(event);
        },
        onError: (_) {
          if (_fileSessionId != fid) return;
          _fileSessionConnected = false;
          _dirLoadTimer?.cancel();
          _dirLoadTimer = null;
          final wasLoadingDir = loadingRemoteDir;
          loadingRemoteDir = false;
          _resetUploadQueue();
          if (!completer.isCompleted) completer.complete(false);
          if (wasLoadingDir) notifyListeners();
          if (activeTransfer != null && !activeTransfer!.done && activeTransfer!.error.isEmpty) {
            activeTransfer = TransferStatus(
              jobId: activeTransfer!.jobId,
              label: activeTransfer!.label,
              error: '文件通道连接异常',
            );
            _emitTransfer();
          }
        },
        onDone: () {
          if (_fileSessionId != fid) return;
          _fileSessionConnected = false;
          _dirLoadTimer?.cancel();
          _dirLoadTimer = null;
          final wasLoadingDir = loadingRemoteDir;
          loadingRemoteDir = false;
          _resetUploadQueue();
          if (!completer.isCompleted) completer.complete(false);
          if (wasLoadingDir) notifyListeners();
          if (activeTransfer != null && !activeTransfer!.done && activeTransfer!.error.isEmpty) {
            activeTransfer = TransferStatus(
              jobId: activeTransfer!.jobId,
              label: activeTransfer!.label,
              error: '文件通道已关闭',
            );
            _emitTransfer();
          }
        },
      );

      final ok = await completer.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () => false,
      );
      if (!ok && _fileSessionId == fid) {
        unawaited(_closeFileSession(cancelOpening: false));
      }
      return ok && !_disposed && epoch == _sessionEpoch &&
          generation == _fileSessionGeneration && _fileSessionId == fid;
    } finally {
      if (generation == _fileSessionGeneration) _fileSessionStartFuture = null;
    }
  }

  void _onFileUiEvent(RdUiEvent event) {
    if (_disposed) return;
    final fid = _fileSessionId;
    if (fid == null) return;
    switch (event) {
      case RdEventRgba(:final display):
        bridge.sessionNextRgba(fid, display);
      case RdEventJson(:final jsonText):
        unawaited(_handleFileSessionJson(fid, jsonText));
      case RdEventCursor():
      case RdEventTexture():
        break;
    }
  }

  Future<void> _handleFileSessionJson(UuidValue fid, String rawJson) async {
    if (_disposed || _fileSessionId != fid) return;
    if (rawJson == 'close') {
      _fileSessionConnected = false;
      final pending = _fileReadyCompleter;
      if (pending != null && !pending.isCompleted) {
        pending.complete(false);
      }
      return;
    }
    Map<String, dynamic> evt;
    try {
      evt = Map<String, dynamic>.from(jsonDecode(rawJson) as Map);
    } catch (_) {
      return;
    }

    final name = evt['name']?.toString() ?? '';
    switch (name) {
      case 'peer_info':
        _fileSessionConnected = true;
        final pending = _fileReadyCompleter;
        if (pending != null && !pending.isCompleted) {
          pending.complete(true);
        }
        if (remoteHomePath.isEmpty && !_probingHomeForInbox && !loadingRemoteDir) {
          _probingHomeForInbox = true;
          _homeProbeCompleter = Completer<void>();
          unawaited(bridge.sessionReadRemoteDir(fid, ''));
        }
      case 'msgbox':
        final type = evt['type']?.toString() ?? '';
        if (type == 'input-password' && password.isNotEmpty) {
          unawaited(bridge.sessionLogin(fid, password));
        } else if (type == 're-input-password' || type.contains('error')) {
          _fileSessionConnected = false;
          final pending = _fileReadyCompleter;
          if (pending != null && !pending.isCompleted) {
            pending.complete(false);
          }
        }
      case 'file_dir':
        _onFileDir(evt);
      case 'job_progress':
        _onJobProgress(evt);
      case 'job_done':
        await _onJobDone(evt);
      case 'job_error':
        _onJobError(evt);
      case 'override_file_confirm':
        final id = int.tryParse(evt['id']?.toString() ?? '') ?? 0;
        final fileNum = int.tryParse(evt['file_num']?.toString() ?? '') ?? 0;
        final isUpload = evt['is_upload']?.toString() == 'true';
        if (id > 0) {
          await bridge.sessionConfirmOverrideFile(
            sessionId: fid,
            actId: id,
            fileNum: fileNum,
            needOverride: true,
            isUpload: isUpload,
          );
        }
    }
  }

  Future<void> _fallbackToCloudSession(String activeServer) async {
    if (_disposed || _reconnecting || _lanFallbackUsed) return;
    _lanFallbackUsed = true;
    final fbEpoch = ++_sessionEpoch;
    _connectWatchdogTimer?.cancel();
    _peerInfoReceived = false;
    await _closeFileSession();
    final oldSub = _sub;
    _sub = null;
    if (oldSub != null) {
      try {
        await oldSub.cancel().timeout(const Duration(milliseconds: 1000), onTimeout: () {});
      } catch (_) {}
    }
    final oldSid = sessionId;
    try {
      await bridge.sessionClose(oldSid).timeout(
        const Duration(milliseconds: 1500),
        onTimeout: () {},
      );
    } catch (_) {}
    if (_disposed || fbEpoch != _sessionEpoch) return;
    await LoopbackRelayGuard.instance.pointToServer(activeServer);
    unawaited(_refreshNodeAuthorizationQuietly(activeServer));
    sessionId = UuidValue.fromByteList(const Uuid().v4obj().toBytes());
    isLanDirect = false;
    errorText = '';
    await _openSessionWithTarget(peerId, activeServer: activeServer);
  }

  Future<void> _fallbackViaDefaultSystemRoute(String activeServer) async {
    if (_disposed || _reconnecting || _vpnFallbackUsed) return;
    _vpnFallbackUsed = true;
    final fbEpoch = ++_sessionEpoch;
    _connectWatchdogTimer?.cancel();
    _peerInfoReceived = false;
    statusText = '校园网/防火墙直连受阻，正在自动切换系统路由通道重试...';
    errorText = '';
    notifyListeners();

    await _closeFileSession();
    final oldSub = _sub;
    _sub = null;
    if (oldSub != null) {
      try {
        await oldSub.cancel().timeout(const Duration(milliseconds: 1000), onTimeout: () {});
      } catch (_) {}
    }
    final oldSid = sessionId;
    try {
      await bridge.sessionClose(oldSid).timeout(
        const Duration(milliseconds: 1500),
        onTimeout: () {},
      );
    } catch (_) {}

    try {
      final net = await hostChannel.invokeMapMethod<String, dynamic>('setVpnBypassAllowed', false);
      if (net != null) {
        deviceVpnActive = net['vpnActive'] == true;
        vpnBypassActive = net['boundPhysical'] == true;
        deviceHasInternet = net['hasInternet'] != false;
      } else {
        vpnBypassActive = false;
      }
    } catch (_) {
      vpnBypassActive = false;
    }
    if (_disposed || fbEpoch != _sessionEpoch) return;
    await LoopbackRelayGuard.instance.pointToServer(activeServer);
    await _refreshNodeAuthorizationQuietly(activeServer);
    if (_disposed || fbEpoch != _sessionEpoch) return;
    if (password.trim().isNotEmpty) {
      final allowed = await _syncPeerSessionOnce(activeServer, preConnectCheck: true);
      if (_disposed || fbEpoch != _sessionEpoch || !allowed) return;
    }
    sessionId = UuidValue.fromByteList(const Uuid().v4obj().toBytes());
    isLanDirect = false;
    errorText = '';
    await _openSessionWithTarget(peerId, activeServer: activeServer);
  }

  void _armConnectWatchdog({
    String activeServer = '',
    Duration? timeoutOverride,
  }) {
    _connectWatchdogTimer?.cancel();
    final epoch = _sessionEpoch;
    final timeout = timeoutOverride ??
        (isLanDirect
            ? const Duration(seconds: 5)
            : const Duration(seconds: 15));
    _connectWatchdogTimer = Timer(timeout, () {
      if (_disposed ||
          epoch != _sessionEpoch ||
          connected ||
          waitingPassword ||
          errorText.isNotEmpty) {
        return;
      }
      if (_peerInfoReceived && remoteDisplayOff) {
        connected = true;
        statusText = '已连接（电脑待机息屏中）';
        notifyListeners();
        return;
      }
      if (_inBackground) {
        _needsReconnectOnResume = true;
        _closeDeadSessionQuietly();
        return;
      }
      if (isLanDirect && !_lanFallbackUsed) {
        final srv = activeServer.isNotEmpty
            ? activeServer
            : bridge.mainGetOptionSync('custom-rendezvous-server').trim();
        unawaited(_fallbackToCloudSession(srv));
        return;
      }
      _sessionEpoch++;
      _closeDeadSessionQuietly();
      if (_autoReconnectAttempts < 2) {
        _autoReconnectAttempts++;
        statusText = '首次握手超时，正在自动重连...';
        notifyListeners();
        unawaited(reconnect(reason: '正在自动重连...', manual: false));
        return;
      }
      errorText = '连接超时，请确认电脑端 RemoteDesk 已打开在线，或点击「立即重试」';
      statusText = errorText;
      notifyListeners();
    });
  }

  String _summarizeHwDecode(String rawJson) {
    try {
      final map = jsonDecode(rawJson) as Map<String, dynamic>;
      final parts = <String>[];
      if (map['h265'] == true) parts.add('H265硬解');
      if (map['h264'] == true) parts.add('H264硬解');
      if (parts.isNotEmpty) return parts.join(' / ');
    } catch (_) {}
    return '自适应解码';
  }

  void _onUiEvent(RdUiEvent event) {
    if (_disposed) return;
    switch (event) {
      case RdEventRgba(:final display):
        _handleRgbaFrame(display);
      case RdEventCursor():
        unawaited(_handleCursorShape(event));
      case RdEventJson(:final jsonText):
        unawaited(_handleJsonEvent(jsonText));
      case RdEventTexture():
        break;
    }
  }

  void _markVideoFrameDelivered({required bool needsCanvasPaint}) {
    _framesThisSecond++;
    _videoDeliveryAge.reset();
    if (!connected || !hasReceivedVideoFrame) {
      _connectWatchdogTimer?.cancel();
      _autoReconnectAttempts = 0;
      _needsReconnectOnResume = false;
      connected = true;
      hasReceivedVideoFrame = true;
      waitingPassword = false;
      errorText = '';
      statusText = '已连接';
      if (inputMode == PointerInputMode.mouse) {
        usingHardwarePointer = true;
      }
      unawaited(setSystemPointerHidden(true));
      unawaited(syncPointerCapture());
      _repaintCanvas();
      notifyListeners();
    } else if (needsCanvasPaint) {
      _repaintCanvas();
    }
  }

  void _handleRgbaFrame(int display) {
    final sz = bridge.sessionGetRgbaSize(sessionId, display);
    if (sz <= 0) {
      bridge.sessionNextRgba(sessionId, display);
      return;
    }

    final size = currentRemoteSize;
    final w = size.width.toInt();
    final h = size.height.toInt();

    // Hardware AMediaCodec -> SurfaceTexture Zero-Copy Sentinels:
    // - 1024 bytes (16x16x4): AMediaCodec rendered the decoded frame directly onto SurfaceTexture on GPU!
    // - 576 bytes  (12x12x4): AMediaCodec flushed/reset and needs an immediate IDR keyframe (0ms feedback)!
    // - 256 bytes  (8x8x4):   AMediaCodec hardware pipeline accepted packet cleanly (warmup ack).
    if (sz == 1024) {
      if (w > 0 && h > 0 && (w != _lastSurfaceWidth || h != _lastSurfaceHeight)) {
        _lastSurfaceWidth = w;
        _lastSurfaceHeight = h;
        final texId = videoTextureId;
        if (texId != null) {
          unawaited(hostChannel.invokeMethod('updateVideoSurfaceSize', {
            'textureId': texId,
            'width': w,
            'height': h,
          }));
        }
      }
      if (!hwZeroCopyActive || usingDartImageFallback) {
        hwZeroCopyActive = true;
        usingDartImageFallback = false;
        hwDecodeSummary = 'AMediaCodec GPU零拷贝硬解';
      }
      bridge.sessionNextRgba(sessionId, display);
      _markVideoFrameDelivered(needsCanvasPaint: false);
      return;
    }
    if (sz == 576) {
      _hwWarmupPacketsThisSecond++;
      bridge.sessionNextRgba(sessionId, display);
      _requestUrgentKeyframe();
      return;
    }
    if (sz == 256) {
      _hwWarmupPacketsThisSecond++;
      bridge.sessionNextRgba(sessionId, display);
      return;
    }

    final byteLen = w * h * 4;
    if (w <= 0 || h <= 0 || sz != byteLen) {
      bridge.sessionNextRgba(sessionId, display);
      return;
    }

    // Fast Path: ARM64 NEON direct blit into Android GPU SurfaceTexture GraphicBuffer (<1ms!)
    if (_nativeWindowPtr != 0 && _surfaceBridge != null) {
      if (w != _lastSurfaceWidth || h != _lastSurfaceHeight) {
        _lastSurfaceWidth = w;
        _lastSurfaceHeight = h;
        final texId = videoTextureId;
        if (texId != null) {
          unawaited(hostChannel.invokeMethod('updateVideoSurfaceSize', {
            'textureId': texId,
            'width': w,
            'height': h,
          }));
        }
      }
      final ptr = bridge.getSessionRgbaPointer(sessionId, display);
      final ok = _surfaceBridge.presentBgra(
        windowPtr: _nativeWindowPtr,
        srcBgra: ptr,
        width: w,
        height: h,
      );
      if (ok) {
        if (usingDartImageFallback) {
          usingDartImageFallback = false;
        }
        bridge.sessionNextRgba(sessionId, display);
        _markVideoFrameDelivered(needsCanvasPaint: false);
        return;
      }
      if (_surfaceBridge.lastPresentSkippedForHw) {
        bridge.sessionNextRgba(sessionId, display);
        return;
      }
    }

    if (_decodingFallbackFrame) {
      bridge.sessionNextRgba(sessionId, display);
      return;
    }
    unawaited(_handleRgbaFrameFallback(display, w, h, byteLen));
  }

  Future<void> _handleRgbaFrameFallback(
    int display,
    int w,
    int h,
    int byteLen,
  ) async {
    final raw = bridge.getSessionRgbaView(sessionId, display, byteLen);
    if (raw == null || raw.length < byteLen) {
      bridge.sessionNextRgba(sessionId, display);
      return;
    }

    _decodingFallbackFrame = true;
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? decoded;
    var releasedNativeSlot = false;

    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(
        Uint8List.sublistView(raw, 0, byteLen),
      );
      bridge.sessionNextRgba(sessionId, display);
      releasedNativeSlot = true;

      descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: w,
        height: h,
        pixelFormat: ui.PixelFormat.bgra8888,
      );
      codec = await descriptor.instantiateCodec();
      final frameInfo = await codec.getNextFrame();
      decoded = frameInfo.image;
    } catch (_) {
      if (!releasedNativeSlot) {
        bridge.sessionNextRgba(sessionId, display);
      }
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
      _decodingFallbackFrame = false;
    }

    if (decoded == null) return;
    if (_disposed) {
      decoded.dispose();
      return;
    }

    final prev = desktopFrame;
    desktopFrame = decoded;
    prev?.dispose();
    if (!usingDartImageFallback) {
      usingDartImageFallback = true;
      notifyListeners();
    }
    _markVideoFrameDelivered(needsCanvasPaint: true);
  }

  Future<ui.Image?> _decodeCursorBitmap(RdEventCursor cur) async {
    if (cur.width <= 0 || cur.height <= 0) return null;
    final byteLen = cur.width * cur.height * 4;
    if (cur.colors.length < byteLen) return null;

    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(
        Uint8List.sublistView(cur.colors, 0, byteLen),
      );
      descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: cur.width,
        height: cur.height,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
      codec = await descriptor.instantiateCodec();
      final fi = await codec.getNextFrame();
      return fi.image;
    } catch (_) {
      return null;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  Future<void> _handleCursorShape(RdEventCursor cur, {bool makeActive = true}) async {
    final img = await _decodeCursorBitmap(cur);
    if (img == null) return;
    if (_disposed) {
      img.dispose();
      return;
    }
    final hotspot = Offset(cur.hotx.toDouble(), cur.hoty.toDouble());
    final entry = _cursorCache.put(
      id: cur.id,
      image: img,
      hotspot: hotspot,
      makeActive: makeActive,
    );
    if (_cursorCache.activeId == cur.id) {
      cursorImage = entry.image;
      cursorHotspot = entry.hotspot;
      _repaintCanvas();
    }
  }

  Future<void> _restoreCursorShapeFromCore(String id) async {
    if (id.isEmpty || !_fetchingCursorIds.add(id)) return;
    try {
      final shape = await bridge.sessionGetCursorShape(sessionId, id);
      if (shape == null || _disposed) return;
      await _handleCursorShape(
        shape,
        makeActive: _cursorCache.activeId == id,
      );
    } catch (_) {
    } finally {
      _fetchingCursorIds.remove(id);
    }
  }

  Future<void> _handleJsonEvent(String rawJson) async {
    if (rawJson == 'close') {
      _handleUnexpectedDisconnect('远端连接已关闭');
      return;
    }
    Map<String, dynamic> evt;
    try {
      evt = Map<String, dynamic>.from(jsonDecode(rawJson) as Map);
    } catch (_) {
      return;
    }

    final name = evt['name']?.toString() ?? '';
    switch (name) {
      case 'peer_info':
        await _onPeerInfo(evt);
      case 'sync_peer_info':
        await _onSyncPeerInfo(evt);
      case 'switch_display':
        await _onSwitchDisplay(evt);
      case 'cursor_id':
        final id = evt['id']?.toString() ?? '';
        if (id.isNotEmpty) {
          final hit = _cursorCache.activate(id);
          if (hit != null) {
            cursorImage = hit.image;
            cursorHotspot = hit.hotspot;
            _repaintCanvas();
          } else {
            // Clear stale reference immediately so LRU eviction cannot dispose a ui.Image still painted by Canvas.
            cursorImage = null;
            _repaintCanvas();
            unawaited(_restoreCursorShapeFromCore(id));
          }
        }
      case 'cursor_position':
        final x = double.tryParse(evt['x']?.toString() ?? '');
        final y = double.tryParse(evt['y']?.toString() ?? '');
        final sinceLocalUs = DateTime.now().microsecondsSinceEpoch - _lastLocalPointerUs;
        if (x != null &&
            y != null &&
            (directTouchMode || !usingHardwarePointer || sinceLocalUs > 300000)) {
          cursorPosition = Offset(x, y);
          _repaintCanvas();
        }
      case 'clipboard':
        final text = evt['content']?.toString() ?? '';
        if (text.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: text));
        }
      case 'update_privacy_mode':
        _onUpdatePrivacyMode();
      case 'update_quality_status':
        _onUpdateQualityStatus(evt);
      case 'connection_ready':
        final directNow = evt['direct']?.toString() == 'true';
        if (_isPeerToPeer != directNow) {
          _isPeerToPeer = directNow;
          unawaited(_applyStreamQualityPlan(refresh: false));
          _emitTelemetry();
        }
      case 'msgbox':
        _onMsgBox(evt);
      case 'file_dir':
        _onFileDir(evt);
      case 'job_progress':
        _onJobProgress(evt);
      case 'job_done':
        await _onJobDone(evt);
      case 'job_error':
        _onJobError(evt);
      case 'override_file_confirm':
        final id = int.tryParse(evt['id']?.toString() ?? '') ?? 0;
        final fileNum = int.tryParse(evt['file_num']?.toString() ?? '') ?? 0;
        final isUpload = evt['is_upload']?.toString() == 'true';
        if (id > 0) {
          await bridge.sessionConfirmOverrideFile(
            sessionId: sessionId,
            actId: id,
            fileNum: fileNum,
            needOverride: true,
            isUpload: isUpload,
          );
        }
    }
  }

  Future<void> _applyStreamQualityPlan({bool refresh = false}) async {
    final plan = StreamQualityPlanner.resolve(
      preset: imageQuality,
      targetFps: targetFps,
      isLanDirect: isLanDirect || _isPeerToPeer,
    );
    await Future.wait<void>([
      bridge.sessionSetImageQuality(sessionId, plan.protocolMode),
      bridge.sessionSetCustomImageQuality(sessionId, plan.customQuality),
      bridge.sessionSetCustomFps(sessionId, plan.customFps),
    ]);
    if (refresh) {
      await bridge.sessionRefresh(sessionId, currentDisplay);
    }
  }

  Future<void> _onPeerInfo(Map<String, dynamic> evt) async {
    _peerInfoReceived = true;
    _firstFrameWaitTicks = 0;
    _armConnectWatchdog(timeoutOverride: const Duration(seconds: 10));
    peerHostname = evt['hostname']?.toString() ?? '';
    peerPlatform = evt['platform']?.toString() ?? 'Windows';
    currentDisplay = int.tryParse(evt['current_display']?.toString() ?? '0') ?? 0;
    hwDecodeSummary = _summarizeHwDecode(bridge.mainSupportedHwdecodingsSync());

    final rawDisplays = evt['displays']?.toString() ?? '[]';
    try {
      final list = jsonDecode(rawDisplays) as List<dynamic>;
      final parsed = <RemoteDisplayInfo>[];
      for (var i = 0; i < list.length; i++) {
        final item = list[i] as Map;
        parsed.add(
          RemoteDisplayInfo(
            index: i,
            width: (item['width'] as num?)?.toInt() ?? 1920,
            height: (item['height'] as num?)?.toInt() ?? 1080,
          ),
        );
      }
      if (parsed.isNotEmpty) {
        displays = parsed;
      }
    } catch (_) {}

    // Parse peer-supported display resolutions for 1-tap high-FPS downscale
    try {
      final rawRes = evt['resolutions']?.toString() ?? '[]';
      final resList = jsonDecode(rawRes);
      if (resList is List) {
        final seen = <String>{};
        final filtered = <({int width, int height})>[];
        for (final r in resList) {
          if (r is Map) {
            final rw = (r['width'] as num?)?.toInt() ?? 0;
            final rh = (r['height'] as num?)?.toInt() ?? 0;
            if (rw >= 1280 && rh >= 720 && seen.add('${rw}x$rh')) {
              filtered.add((width: rw, height: rh));
            }
          }
        }
        filtered.sort((a, b) => (b.width * b.height).compareTo(a.width * a.height));
        supportedResolutions = filtered;
      }
    } catch (_) {}

    // Parse privacy mode capabilities advertised by peer
    try {
      final rawFeatures = evt['features']?.toString() ?? '';
      if (rawFeatures.isNotEmpty) {
        final features = jsonDecode(rawFeatures) as Map<String, dynamic>;
        privacyModeSupported = features['privacy_mode'] == true;
      }
    } catch (_) {}

    try {
      final rawAdditions = evt['platform_additions']?.toString() ?? '';
      if (rawAdditions.isNotEmpty) {
        final additions = jsonDecode(rawAdditions) as Map<String, dynamic>;
        final rawImpls = additions['supported_privacy_mode_impl'];
        if (rawImpls is List) {
          final parsedImpls = <PrivacyModeOption>[];
          for (final entry in rawImpls) {
            if (entry is List && entry.isNotEmpty) {
              final key = entry[0]?.toString() ?? '';
              if (key.isEmpty || key.toLowerCase().contains('virtual')) {
                continue;
              }
              parsedImpls.add(
                PrivacyModeOption(key: key, label: '电脑隐私屏（物理黑屏防窥）'),
              );
            }
          }
          // Prefer Windows 10/11 DWM WDA_EXCLUDEFROMCAPTURE / topmost window (<30ms zero-restart) over legacy Magnification API!
          parsedImpls.sort((a, b) {
            int rank(String k) {
              final low = k.toLowerCase();
              if (low.contains('exclude') || low.contains('topmost') || low.contains('win_input')) {
                return 0;
              }
              if (low.contains('mag')) {
                return 1;
              }
              return 2;
            }
            return rank(a.key).compareTo(rank(b.key));
          });
          privacyModeImpls = parsedImpls;
        }
      }
    } catch (_) {}

    if (currentDisplay >= displays.length) {
      currentDisplay = 0;
    }
    final cur = displays[currentDisplay];
    cursorPosition = Offset(cur.width / 2.0, cur.height / 2.0);
    if (videoTextureId != null) {
      _lastSurfaceWidth = cur.width;
      _lastSurfaceHeight = cur.height;
      unawaited(hostChannel.invokeMethod('updateVideoSurfaceSize', {
        'textureId': videoTextureId,
        'width': cur.width,
        'height': cur.height,
      }));
    }
    await bridge.sessionSetSize(sessionId, currentDisplay, cur.width, cur.height);

    // Ensure bidirectional clipboard sync is active
    try {
      if (bridge.sessionGetToggleOptionSync(sessionId, 'disable-clipboard')) {
        await bridge.sessionToggleOption(sessionId, 'disable-clipboard');
      }
      unawaited(pushClipboardToRemote(force: false));
    } catch (_) {}

    // Negotiate hardware codec (H265/H264) & unlocked custom 60/90/120 FPS immediately
    try {
      if (preferredCodec != 'auto') {
        await bridge.sessionPeerOption(sessionId, 'codec-preference', preferredCodec);
        await bridge.sessionChangePreferCodec(sessionId);
      }
      await _applyStreamQualityPlan(refresh: false);
      if (!_usingDwmPrivacyBlack) {
        final nativePriv = bridge.sessionGetToggleOptionSync(sessionId, 'privacy-mode');
        if (nativePriv) {
          privacyModeEnabled = true;
        }
      }
    } catch (_) {}

    // Open parallel ConnType::FILE_TRANSFER session silently so PC inbox & folder browser work instantly
    unawaited(_ensureFileSessionReady());

    // Nudge display idle timer on fresh handshake if host was left in monitor-off standby
    if (!_userRequestedStandbyInSession) {
      final nudge = _clampToDisplay(Offset(cursorPosition.dx + 1, cursorPosition.dy));
      _sendMousePayloadsSync(
        [
          {'x': nudge.dx.round().toString(), 'y': nudge.dy.round().toString()},
          {'x': cursorPosition.dx.round().toString(), 'y': cursorPosition.dy.round().toString()},
        ],
        allowWhileDisplayOff: true,
      );
    }

    statusText = '已握手，正在硬解首帧画面...';
    notifyListeners();
  }

  Future<void> _onSyncPeerInfo(Map<String, dynamic> evt) async {
    final rawDisplays = evt['displays']?.toString() ?? '';
    if (rawDisplays.isEmpty) return;
    try {
      final list = jsonDecode(rawDisplays) as List<dynamic>;
      final parsed = <RemoteDisplayInfo>[];
      for (var i = 0; i < list.length; i++) {
        final item = list[i] as Map;
        parsed.add(
          RemoteDisplayInfo(
            index: i,
            width: (item['width'] as num?)?.toInt() ?? 1920,
            height: (item['height'] as num?)?.toInt() ?? 1080,
          ),
        );
      }
      if (parsed.isNotEmpty) {
        displays = parsed;
        if (currentDisplay >= displays.length) currentDisplay = 0;
        final cur = displays[currentDisplay];
        cursorPosition = Offset(
          cursorPosition.dx.clamp(0.0, (cur.width - 1).toDouble()),
          cursorPosition.dy.clamp(0.0, (cur.height - 1).toDouble()),
        );
        if (videoTextureId != null) {
          _lastSurfaceWidth = cur.width;
          _lastSurfaceHeight = cur.height;
          unawaited(hostChannel.invokeMethod('updateVideoSurfaceSize', {
            'textureId': videoTextureId,
            'width': cur.width,
            'height': cur.height,
          }));
        }
        await bridge.sessionSetSize(sessionId, currentDisplay, cur.width, cur.height);
        _repaintCanvas();
        notifyListeners();
      }
    } catch (_) {}
  }

  void _onUpdatePrivacyMode() {
    if (_usingDwmPrivacyBlack) return;
    try {
      _privacyToggleBusy = false;
      privacyModeEnabled = bridge.sessionGetToggleOptionSync(sessionId, 'privacy-mode');
      if (!privacyModeEnabled) {
        activePrivacyImpl = '';
      } else if (activePrivacyImpl.isEmpty) {
        activePrivacyImpl = privacyModeImpls.isNotEmpty
            ? privacyModeImpls.first.key
            : 'privacy_mode_impl_mag';
      }
      if (connected && !remoteDisplayOff) {
        unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
      }
      notifyListeners();
    } catch (_) {}
  }

  void _onUpdateQualityStatus(Map<String, dynamic> evt) {
    final nextCodec = (evt['codec_format']?.toString() ?? '').trim();
    final nextDelay = (evt['delay']?.toString() ?? '').trim();
    var changed = false;
    if (nextCodec.isNotEmpty && nextCodec != activeCodecName) {
      activeCodecName = nextCodec;
      changed = true;
    }
    if (nextDelay.isNotEmpty && nextDelay != delayText) {
      delayText = nextDelay;
      changed = true;
    }
    if (changed) {
      _emitTelemetry();
    }
    final fps = evt['fps']?.toString() ?? '';
    if (connected && hasReceivedVideoFrame && fps.startsWith('{') &&
        _videoDeliveryAge.elapsedMilliseconds >= 1500 &&
        (!_lastVideoRefresh.isRunning || _lastVideoRefresh.elapsedMilliseconds >= 5000) &&
        DateTime.now().millisecondsSinceEpoch >= _privacyTransitionGraceUntilMs) {
      try {
        final decoded = jsonDecode(fps);
        if (decoded is Map && (decoded['$currentDisplay'] as num? ?? 0) >= 2) {
          unawaited(refreshVideo());
        }
      } catch (_) {}
    }
  }

  Future<void> _onSwitchDisplay(Map<String, dynamic> evt) async {
    final disp = int.tryParse(evt['display']?.toString() ?? '') ?? currentDisplay;
    final w = int.tryParse(evt['width']?.toString() ?? '') ?? 0;
    final h = int.tryParse(evt['height']?.toString() ?? '') ?? 0;
    currentDisplay = disp;
    if (w > 0 && h > 0) {
      final updated = List<RemoteDisplayInfo>.from(displays);
      while (updated.length <= disp) {
        updated.add(RemoteDisplayInfo(index: updated.length, width: w, height: h));
      }
      updated[disp] = RemoteDisplayInfo(index: disp, width: w, height: h);
      displays = updated;
      if (videoTextureId != null) {
        _lastSurfaceWidth = w;
        _lastSurfaceHeight = h;
        unawaited(hostChannel.invokeMethod('updateVideoSurfaceSize', {
          'textureId': videoTextureId,
          'width': w,
          'height': h,
        }));
      }
      await bridge.sessionSetSize(sessionId, disp, w, h);
    }
    _repaintCanvas();
    notifyListeners();
  }

  void _onMsgBox(Map<String, dynamic> evt) {
    final type = evt['type']?.toString() ?? '';
    final title = evt['title']?.toString() ?? '';
    final text = evt['text']?.toString() ?? '';

    if (type == 'input-password' || type == 're-input-password') {
      _connectWatchdogTimer?.cancel();
      if (type == 'input-password' && password.isNotEmpty) {
        bridge.sessionLogin(sessionId, password);
        _armConnectWatchdog(timeoutOverride: const Duration(seconds: 12));
        return;
      }
      waitingPassword = true;
      errorText = type == 're-input-password' ? '连接密码不正确，请重新输入' : '';
      unawaited(syncPointerCapture());
      unawaited(setSystemPointerHidden(false));
      notifyListeners();
      return;
    }

    if (type == 'restarting' || type == 'restarting-show') {
      _handleUnexpectedDisconnect('远端会话切换中');
      return;
    }

    if (type.contains('error') || title == 'Connection Error') {
      if (isLanDirect && !connected && !_lanFallbackUsed) {
        final srv = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
        unawaited(_fallbackToCloudSession(srv));
        return;
      }
      final rawErr = text.isEmpty ? title : text;
      if (!connected &&
          vpnBypassActive &&
          !_vpnFallbackUsed &&
          rawErr.toLowerCase().contains('failed to connect to')) {
        final srv = _getCachedActiveServer();
        if (srv.isNotEmpty) {
          unawaited(_fallbackViaDefaultSystemRoute(srv));
          return;
        }
      }
      final lowCombined = '$title $text'.toLowerCase();
      // Never tear down an already-connected live desktop session on non-fatal feature notices (e.g. privacy mode on lock screen)!
      if (connected &&
          title != 'Connection Error' &&
          !lowCombined.contains('connection error') &&
          !lowCombined.contains('connection closed') &&
          !lowCombined.contains('reset by peer')) {
        if (lowCombined.contains('privacy')) {
          _privacyToggleBusy = false;
          try {
            privacyModeEnabled = bridge.sessionGetToggleOptionSync(sessionId, 'privacy-mode');
            if (!privacyModeEnabled) activePrivacyImpl = '';
          } catch (_) {}
          notifyListeners();
          onUiNotice?.call('当前画面暂无法切换隐私屏（锁屏/权限弹窗下请先进入桌面，或点「电源待机」息屏）');
          return;
        }
        onUiNotice?.call(_translateError(rawErr));
        return;
      }
      if (rawErr.toLowerCase().contains('id does not exist')) {
        _missingPeerOnNode = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
      }
      if (_inBackground) {
        _handleUnexpectedDisconnect(rawErr);
        return;
      }
      errorText = _translateError(rawErr);
      statusText = errorText;
      unawaited(syncPointerCapture());
      unawaited(setSystemPointerHidden(false));
      notifyListeners();
    }
  }

  static String translateSessionError(
    String raw, {
    bool hasInternet = true,
    bool vpnActive = false,
  }) {
    final lower = raw.toLowerCase();
    if (lower.contains('id does not exist')) {
      return '当前节点找不到这台电脑。点击「立即重试」会重新查找电脑所在的节点。';
    }
    if (lower.contains('offline')) {
      return '电脑当前不在线（请确认电脑端 RemoteDesk 已打开）';
    }
    if (lower.contains('someone turns on privacy mode')) {
      return '当前控制者在旧版电脑端开启了独占隐私屏，请升级电脑端至最新版以支持隐私黑屏与独占防窥双模式';
    }
    if (lower.contains('key') || lower.contains('license')) {
      return '私服密钥不匹配，请重新扫码绑定';
    }
    if (lower.contains('password')) {
      return '连接密码错误';
    }
    if (lower.contains('failed to connect to')) {
      if (!hasInternet) {
        return '当前平板/手机网络未连通互联网（若连校园网请先完成网页登录认证，或切换手机热点/5G）';
      }
      if (vpnActive) {
        return '无法连接云专线端口（检测到已开启 Clash/VPN，请先关闭或将当前云节点设为直连后点「立即重试」）';
      }
      return '无法连接云专线中继端口（若当前连接校园网/企业 Wi-Fi 拦截了远控端口，请点击「立即重试」或切换手机热点/5G）';
    }
    if (lower.contains('timeout') || lower.contains('deadline')) {
      return '连接云端中转超时，请检查平板/手机网络（校园网请确认已完成认证，或关闭 VPN 后重试）';
    }
    return raw;
  }

  String _translateError(String raw) => translateSessionError(
        raw,
        hasInternet: deviceHasInternet,
        vpnActive: deviceVpnActive,
      );

  Future<void> submitPassword(String newPassword) async {
    password = newPassword.trim();
    waitingPassword = false;
    errorText = '';
    statusText = '正在验证密码...';
    notifyListeners();
    await bridge.sessionLogin(sessionId, password);
    _armConnectWatchdog(timeoutOverride: const Duration(seconds: 12));
    final fid = _fileSessionId;
    if (fid != null && !_fileSessionConnected) {
      unawaited(bridge.sessionLogin(fid, password));
    }
  }

  void onAppPaused() {
    if (_disposed) return;
    releaseAllRemoteInputs();
    // Do NOT mark session backgrounded when Android's own file/folder picker or SAF save dialog is open!
    if (_systemUiDepth > 0) {
      return;
    }
    _inBackground = true;
    _fpsTimer?.cancel();
    _fpsTimer = null;
    _resumeProbeTimer?.cancel();
  }

  Future<void> onAppResumed() async {
    if (_disposed) return;
    final wasInBg = _inBackground;
    _inBackground = false;
    if (wasInBg) {
      _resetFrameSampling();
      _startFpsTimer();
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_systemUiDepth > 0 || (nowMs - _lastSystemUiClosedMs) < 1800) {
      await _preparePhysicalNetwork();
      if (connected && !_disposed) {
        unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
      }
      return;
    }
    if (!wasInBg && connected && errorText.isEmpty && !_needsReconnectOnResume) {
      return;
    }

    // Wait briefly for Android to unfreeze background sockets & update active ConnectivityManager routes
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (_disposed || _inBackground) return;

    await _preparePhysicalNetwork();
    if (_disposed || _inBackground) return;

    if (_needsReconnectOnResume || (!connected && !waitingPassword) || (errorText.isNotEmpty && !waitingPassword)) {
      _needsReconnectOnResume = false;
      await reconnect(reason: '已回到前台，正在自动恢复连接...', manual: true);
      return;
    }

    await refreshVideo();
  }

  void _startFpsTimer() {
    _fpsTimer?.cancel();
    _fpsTimer = Timer.periodic(const Duration(milliseconds: 500), (_) async {
      if (_disposed || _inFpsTick || _inBackground || _reconnecting) return;
      _inFpsTick = true;
      final epoch = _sessionEpoch;
      try {
        var hwDeltaNow = 0;
        if (_surfaceBridge != null && _framesThisSecond == 0) {
          try {
            final hwNow = await hostChannel.invokeMethod<int>('getHwDecodedFrames');
            if (_disposed || _inBackground || epoch != _sessionEpoch) return;
            if (hwNow != null) {
              if (_lastHwFrames >= 0 && hwNow >= _lastHwFrames) {
                hwDeltaNow = hwNow - _lastHwFrames;
                if (hwDeltaNow > 0 && !hwZeroCopyActive) {
                  hwZeroCopyActive = true;
                  usingDartImageFallback = false;
                  hwDecodeSummary = Platform.isIOS
                      ? 'VideoToolbox + Metal硬解'
                      : 'AMediaCodec GPU零拷贝硬解';
                }
              }
              _lastHwFrames = hwNow;
            }
          } catch (_) {}
        }

        _hwFramesThisSecond += hwDeltaNow;
        if (hwDeltaNow > 0) _videoDeliveryAge.reset();

        final warmupNow = _hwWarmupPacketsThisSecond;
        _hwWarmupPacketsThisSecond = 0;

        if (!waitingPassword && !_inBackground && !_reconnecting && !remoteDisplayOff && errorText.isEmpty) {
          if (_peerInfoReceived && !hasReceivedVideoFrame) {
            _firstFrameWaitTicks++;
            if (_firstFrameWaitTicks == 2) {
              unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
            } else if (_firstFrameWaitTicks == 5) {
              final cur = currentRemoteSize;
              unawaited(bridge.sessionSetSize(
                sessionId,
                currentDisplay,
                cur.width.toInt(),
                cur.height.toInt(),
              ));
              unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
            } else if (_firstFrameWaitTicks >= 14) {
              _firstFrameWaitTicks = 0;
              unawaited(reconnect(reason: '首帧画面等待超时，正在自动重新连接...', manual: false));
            }
          } else if (connected && hasReceivedVideoFrame) {
            _firstFrameWaitTicks = 0;
            final inPrivacyGrace =
                DateTime.now().millisecondsSinceEpoch < _privacyTransitionGraceUntilMs;
            if (_framesThisSecond > 0 || hwDeltaNow > 0 || inPrivacyGrace) {
              _decodeStallHalfTicks = 0;
            } else if (warmupNow > 0) {
              _decodeStallHalfTicks++;
              if (_decodeStallHalfTicks == 2) {
                unawaited(refreshVideo());
              } else if (_decodeStallHalfTicks == 6) {
                unawaited(Future<void>(() async {
                  if (_disposed || _inBackground || epoch != _sessionEpoch || _reconnecting) return;
                  await _recreateVideoSurface();
                  if (_disposed || !connected || _inBackground || epoch != _sessionEpoch) return;
                  final cur = currentRemoteSize;
                  await bridge.sessionSetSize(
                    sessionId,
                    currentDisplay,
                    cur.width.toInt(),
                    cur.height.toInt(),
                  );
                  await refreshVideo();
                }));
              } else if (_decodeStallHalfTicks >= 12) {
                _decodeStallHalfTicks = 0;
                unawaited(reconnect(reason: '检测到硬件解码停滞，正在秒级自动恢复...', manual: false));
              }
            } else {
              _decodeStallHalfTicks = 0;
            }
          }
        } else {
          _firstFrameWaitTicks = 0;
          _decodeStallHalfTicks = 0;
        }

        final elapsedUs = _fpsWindow.elapsedMicroseconds;
        if (elapsedUs >= Duration.microsecondsPerSecond) {
          final frames = math.max(_framesThisSecond, _hwFramesThisSecond);
          final nextFps = (frames * Duration.microsecondsPerSecond / elapsedUs).round();
          _framesThisSecond = 0;
          _hwFramesThisSecond = 0;
          _fpsWindow.reset();
          if (!_disposed && currentFps != nextFps) {
            currentFps = nextFps;
            _emitTelemetry();
          }
        }
      } finally {
        _inFpsTick = false;
      }
    });
  }

  void _resetFrameSampling() {
    _framesThisSecond = 0;
    _hwFramesThisSecond = 0;
    _lastHwFrames = -1;
    _hwWarmupPacketsThisSecond = 0;
    _fpsWindow.reset();
    _videoDeliveryAge.reset();
  }

  Future<void> refreshVideo() async {
    if (_disposed || _inBackground || _reconnecting || !connected || remoteDisplayOff) return;
    _lastVideoRefresh
      ..reset()
      ..start();
    try {
      await bridge.sessionRefresh(sessionId, currentDisplay);
    } catch (_) {}
  }

  void _closeDeadSessionQuietly() {
    unawaited(
      _closeFileSession().timeout(const Duration(milliseconds: 1500), onTimeout: () {}),
    );
    final sub = _sub;
    _sub = null;
    if (sub != null) {
      unawaited(sub.cancel().timeout(const Duration(milliseconds: 1000), onTimeout: () {}));
    }
    final oldSid = sessionId;
    unawaited(
      bridge.sessionClose(oldSid).timeout(const Duration(milliseconds: 1500), onTimeout: () {}),
    );
  }

  void _handleUnexpectedDisconnect(String reason) {
    if (_disposed || _reconnecting) return;
    _connectWatchdogTimer?.cancel();
    _resumeProbeTimer?.cancel();
    releaseAllRemoteInputs();
    connected = false;
    _peerInfoReceived = false;
    hasReceivedVideoFrame = false;
    _closeDeadSessionQuietly();

    if (_inBackground) {
      _needsReconnectOnResume = true;
      errorText = '';
      statusText = '应用已切至后台，返回后将自动重连...';
      notifyListeners();
      return;
    }

    const backoffMs = <int>[700, 1500, 3000, 5000];
    if (_autoReconnectAttempts < backoffMs.length) {
      final delay = backoffMs[_autoReconnectAttempts];
      _autoReconnectAttempts++;
      errorText = '';
      statusText = '$reason，正在自动重连 ($_autoReconnectAttempts/${backoffMs.length})...';
      notifyListeners();
      final epoch = _sessionEpoch;
      Future<void>.delayed(Duration(milliseconds: delay), () {
        if (_disposed || _inBackground || _reconnecting || epoch != _sessionEpoch) {
          return;
        }
        if (!connected) {
          unawaited(reconnect(reason: '正在自动重连...', manual: false));
        }
      });
      return;
    }

    errorText = _translateError(reason);
    statusText = errorText;
    notifyListeners();
  }

  Future<void> reconnect({
    String reason = '正在重新连接...',
    bool manual = true,
  }) async {
    if (_disposed || _reconnecting) return;
    _reconnecting = true;
    if (manual) {
      _autoReconnectAttempts = 0;
    }
    try {
      releaseAllRemoteInputs();
      await flushPendingInputs().timeout(const Duration(milliseconds: 300), onTimeout: () {});
      final reconEpoch = ++_sessionEpoch;
      _connectWatchdogTimer?.cancel();
      _resumeProbeTimer?.cancel();
      errorText = '';
      waitingPassword = false;
      connected = false;
      _peerInfoReceived = false;
      hasReceivedVideoFrame = false;
      _lanFallbackUsed = false;
      if (manual) {
        _vpnFallbackUsed = false;
      }
      _needsReconnectOnResume = false;
      _firstFrameWaitTicks = 0;
      _decodeStallHalfTicks = 0;
      _isPeerToPeer = false;
      _autoWakeStandbySent = false;
      _resetFrameSampling();
      statusText = reason;
      notifyListeners();

      await _closeFileSession().timeout(
        const Duration(milliseconds: 1500),
        onTimeout: () {},
      );
      await _sub?.cancel().timeout(
        const Duration(milliseconds: 1000),
        onTimeout: () {},
      );
      _sub = null;
      final oldSid = sessionId;
      try {
        await bridge.sessionClose(oldSid).timeout(
          const Duration(milliseconds: 1500),
          onTimeout: () {},
        );
      } catch (_) {}

      // Dispose and recreate a brand-new SurfaceTexture + ANativeWindow so wedged BufferQueues recover without closing APK!
      await _recreateVideoSurface();
      await _preparePhysicalNetwork(resetVpnBypass: manual);
      if (_disposed || reconEpoch != _sessionEpoch) return;
      final failedHost = _missingPeerOnNode;
      _missingPeerOnNode = '';
      final rerouted = failedHost.isNotEmpty && (await recoverPeerRoute?.call(failedHost) ?? false);
      if (_disposed || reconEpoch != _sessionEpoch) return;
      await ensureServerReady?.call();
      if (_disposed || reconEpoch != _sessionEpoch) return;

      final activeServer = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
      _cachedActiveServerHost = activeServer;
      await LoopbackRelayGuard.instance.pointToServer(activeServer);
      if (!rerouted) {
        await _refreshNodeAuthorizationQuietly(activeServer);
        if (_disposed || reconEpoch != _sessionEpoch) return;
      }
      if (password.trim().isNotEmpty) {
        final allowed = await _syncPeerSessionOnce(activeServer, preConnectCheck: true);
        if (_disposed || reconEpoch != _sessionEpoch || !allowed) return;
      }
      final nextTarget = await _resolveFastestDialTarget(activeServer);
      if (_disposed || reconEpoch != _sessionEpoch) return;

      sessionId = UuidValue.fromByteList(const Uuid().v4obj().toBytes());
      await _openSessionWithTarget(nextTarget, activeServer: activeServer);
    } finally {
      _reconnecting = false;
    }
  }

  Offset _clampToDisplay(Offset pos) {
    final sz = currentRemoteSize;
    return Offset(
      pos.dx.clamp(0.0, (sz.width - 1.0).clamp(0.0, 32767.0)),
      pos.dy.clamp(0.0, (sz.height - 1.0).clamp(0.0, 32767.0)),
    );
  }

  Future<void> flushPendingInputs() => _inputQueue.idle;

  Future<void> _enqueueRemoteInput(Future<void> Function(UuidValue id) action) {
    _trailingMoveSlot = null;
    final epoch = _sessionEpoch;
    final id = sessionId;
    return _inputQueue.enqueue(() async {
      if (_disposed || epoch != _sessionEpoch || id != sessionId) return;
      await action(id);
    }).catchError((Object error) {
      debugPrint('Remote input failed: $error');
    });
  }

  void _sendMousePayloadsSync(
    Iterable<Map<String, String>> payloads, {
    bool allowWhileDisplayOff = false,
  }) {
    if (remoteDisplayOff && !allowWhileDisplayOff) return;
    final messages = payloads.map(_withAllModifiers).toList();
    if (messages.isEmpty) return;
    if (messages.length == 1 && !messages[0].containsKey('type')) {
      final epoch = _sessionEpoch;
      final id = sessionId;
      final existing = _trailingMoveSlot;
      if (existing != null && _trailingMoveEpoch == epoch && _trailingMoveSessionId == id) {
        existing.message = messages[0];
        return;
      }
      final slot = _PendingMoveSlot(messages[0]);
      _trailingMoveSlot = slot;
      _trailingMoveEpoch = epoch;
      _trailingMoveSessionId = id;
      unawaited(_inputQueue.enqueue(() async {
        if (identical(_trailingMoveSlot, slot)) {
          _trailingMoveSlot = null;
        }
        if (_disposed || epoch != _sessionEpoch || id != sessionId) return;
        await bridge.sessionSendMouse(id, slot.message);
      }).catchError((Object error) {
        debugPrint('Remote mouse move failed: $error');
      }));
      return;
    }
    unawaited(_enqueueRemoteInput((id) async {
      for (final message in messages) {
        await bridge.sessionSendMouse(id, message);
      }
    }));
  }

  /// Snapshot held inputs before enqueueing releases, so a focus change cannot
  /// leave a queued key-down or mouse-down stuck on the controlled computer.
  void releaseAllRemoteInputs() {
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _trailingTouchTimer?.cancel();
    _trailingTouchTimer = null;
    _pendingTrailingPos = null;
    _capturedScrollCarryX = 0.0;
    _capturedScrollCarryY = 0.0;
    _trackpadPanRemainder = Offset.zero;
    _pointerScrollRemainder = Offset.zero;
    final releases = List<Map<String, String>>.of(_hwPointer.releaseAll(remotePos: cursorPosition));
    if (_touchLeftButtonDown) {
      _touchLeftButtonDown = false;
      releases.add({'type': 'up', 'buttons': 'left',
        'x': cursorPosition.dx.round().toString(), 'y': cursorPosition.dy.round().toString()});
    }
    final hadMods = _hwCtrl || _hwAlt || _hwShift || _hwMeta || ctrlLocked || altLocked || shiftLocked || winLocked;
    final keys = <int>{..._pressedUsbHid16};
    final legacyKeys = <String>{..._pressedLegacyKeys};
    if (hadMods) keys.addAll(const [0x00e0, 0x00e1, 0x00e2, 0x00e3, 0x00e4, 0x00e5, 0x00e6, 0x00e7]);
    _pressedUsbHid16.clear();
    _pressedLegacyKeys.clear();
    _hidRoutedAsLegacy.clear();
    _hwCtrl = _hwAlt = _hwShift = _hwMeta = false;
    ctrlLocked = altLocked = shiftLocked = winLocked = false;
    if (hadMods) _emitModifiers();
    if (releases.isEmpty && keys.isEmpty && legacyKeys.isEmpty && !hadMods) return;
    final lockModes = _buildLockModes();
    unawaited(_enqueueRemoteInput((id) async {
      for (final message in releases) {
        await bridge.sessionSendMouse(id, message);
      }
      for (final hid in keys) {
        await bridge.sessionHandleFlutterKeyEvent(sessionId: id, character: '',
          usbHid: hid, lockModes: lockModes, downOrUp: false);
      }
      for (final name in legacyKeys) {
        await bridge.sessionInputKey(sessionId: id, name: name, down: false, press: false);
      }
      if (hadMods) {
        for (final name in const ['VK_CONTROL', 'RControl', 'VK_MENU', 'RAlt', 'VK_SHIFT', 'RShift', 'Meta', 'RWin']) {
          await bridge.sessionInputKey(sessionId: id, name: name, down: false, press: false);
        }
      }
    }));
  }

  // Touch Mouse & Gesture Controls
  void onTouchActivated() {
    _lastLocalPointerUs = DateTime.now().microsecondsSinceEpoch;
    if (inputMode != PointerInputMode.mouse && usingHardwarePointer) {
      usingHardwarePointer = false;
      notifyListeners();
    }
  }

  int _lastTouchMoveUs = 0;
  Timer? _trailingTouchTimer;

  void moveCursorTo(Offset remotePos) {
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    _lastLocalPointerUs = nowUs;
    cursorPosition = _clampToDisplay(remotePos);
    _repaintCanvas();
    void sendNow() {
      _lastTouchMoveUs = DateTime.now().microsecondsSinceEpoch;
      _sendMousePayloadsSync([
        {
          'x': cursorPosition.dx.round().toString(),
          'y': cursorPosition.dy.round().toString(),
        }
      ]);
    }
    if ((nowUs - _lastTouchMoveUs) >= 7000) {
      _trailingTouchTimer?.cancel();
      _trailingTouchTimer = null;
      sendNow();
    } else {
      _trailingTouchTimer ??= Timer(const Duration(milliseconds: 7), () {
        _trailingTouchTimer = null;
        if (!_disposed) sendNow();
      });
    }
  }

  void clickAt(Offset remotePos, {String button = 'left'}) {
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    final clampedTarget = _clampToDisplay(remotePos);
    final hasModifier = ctrlLocked ||
        altLocked ||
        shiftLocked ||
        winLocked ||
        _hwCtrl ||
        _hwAlt ||
        _hwShift ||
        _hwMeta;
    // Palm-rejection while typing on an external keyboard: ignore accidental unmoved palm taps
    // within 260ms of physical typing so the Windows text caret never jumps backward mid-sentence.
    if (button == 'left' &&
        !hasModifier &&
        _lastHardwareTypingUs > 0 &&
        (nowUs - _lastHardwareTypingUs) >= 0 &&
        (nowUs - _lastHardwareTypingUs) < 260000 &&
        (clampedTarget - _cursorAtLastTyping).distance < 6.0) {
      return;
    }
    _trailingTouchTimer?.cancel();
    _trailingTouchTimer = null;
    _lastLocalPointerUs = nowUs;
    cursorPosition = clampedTarget;
    _repaintCanvas();
    final x = cursorPosition.dx.round().toString();
    final y = cursorPosition.dy.round().toString();
    _sendMousePayloadsSync([
      {'x': x, 'y': y},
      {'type': 'down', 'buttons': button, 'x': x, 'y': y},
      {'type': 'up', 'buttons': button, 'x': x, 'y': y},
    ]);
    if (ctrlLocked || altLocked || shiftLocked || winLocked) {
      ctrlLocked = false;
      altLocked = false;
      shiftLocked = false;
      winLocked = false;
      _emitModifiers();
    }
  }

  void mouseDown(String button) {
    _trailingTouchTimer?.cancel();
    _trailingTouchTimer = null;
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _pendingTrailingPos = null;
    if (button == 'left') _touchLeftButtonDown = true;
    final x = cursorPosition.dx.round().toString();
    final y = cursorPosition.dy.round().toString();
    _sendMousePayloadsSync([
      {'type': 'down', 'buttons': button, 'x': x, 'y': y},
    ]);
  }

  void mouseUp(String button) {
    _trailingTouchTimer?.cancel();
    _trailingTouchTimer = null;
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _pendingTrailingPos = null;
    if (button == 'left') _touchLeftButtonDown = false;
    final x = cursorPosition.dx.round().toString();
    final y = cursorPosition.dy.round().toString();
    _sendMousePayloadsSync([
      {'type': 'up', 'buttons': button, 'x': x, 'y': y},
    ]);
  }

  void scrollWheel(int deltaY, {int deltaX = 0}) {
    if (deltaX == 0 && deltaY == 0) return;
    _sendMousePayloadsSync([
      {
        'type': 'wheel',
        'x': deltaX.toString(),
        'y': deltaY.toString(),
      },
    ]);
  }

  // External Physical Mouse & External Keyboard Trackpad Controls (Zero-Hold Hover + Self-Healing Buttons!)
  void onHardwarePointerHoverOrMove(Offset remotePos, int buttonsMask) {
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    _lastLocalPointerUs = nowUs;
    final clamped = _clampToDisplay(remotePos);
    cursorPosition = clamped;
    if (!usingHardwarePointer) {
      usingHardwarePointer = true;
      notifyListeners();
    } else {
      _repaintCanvas();
    }

    // Never delay button-mask transitions (e.g. self-healing UP on hover)!
    final buttonMaskChanged = buttonsMask != _hwPointer.pressedMask;
    if (buttonMaskChanged || nowUs - _lastHoverSendUs >= 7000) {
      _trailingHoverTimer?.cancel();
      _trailingHoverTimer = null;
      _pendingTrailingPos = null;
      _lastHoverSendUs = nowUs;
      final payloads = _hwPointer.onHoverOrMove(
        remotePos: clamped,
        buttonsMask: buttonsMask,
      );
      _sendMousePayloadsSync(payloads);
    } else {
      _pendingTrailingPos = clamped;
      _pendingTrailingButtons = buttonsMask;
      _trailingHoverTimer ??= Timer(const Duration(milliseconds: 7), () {
        _trailingHoverTimer = null;
        final pos = _pendingTrailingPos;
        if (pos == null || _disposed) return;
        _pendingTrailingPos = null;
        _lastHoverSendUs = DateTime.now().microsecondsSinceEpoch;
        final payloads = _hwPointer.onHoverOrMove(
          remotePos: pos,
          buttonsMask: _pendingTrailingButtons,
        );
        _sendMousePayloadsSync(payloads);
      });
    }
  }

  void onHardwarePointerDown(Offset remotePos, int buttonsMask) {
    _lastLocalPointerUs = DateTime.now().microsecondsSinceEpoch;
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _pendingTrailingPos = null;
    final clamped = _clampToDisplay(remotePos);
    cursorPosition = clamped;
    if (!usingHardwarePointer) {
      usingHardwarePointer = true;
      notifyListeners();
    } else {
      _repaintCanvas();
    }
    final payloads = _hwPointer.onButtonDown(
      remotePos: clamped,
      buttonsMask: buttonsMask,
    );
    _sendMousePayloadsSync(payloads);
  }

  void onHardwarePointerUp(Offset remotePos, int buttonsMask) {
    _lastLocalPointerUs = DateTime.now().microsecondsSinceEpoch;
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _pendingTrailingPos = null;
    final clamped = _clampToDisplay(remotePos);
    cursorPosition = clamped;
    _repaintCanvas();
    final payloads = _hwPointer.onButtonUp(
      remotePos: clamped,
      buttonsMask: buttonsMask,
    );
    _sendMousePayloadsSync(payloads);
  }

  void onHardwarePointerCancel(Offset remotePos) {
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _pendingTrailingPos = null;
    final clamped = _clampToDisplay(remotePos);
    cursorPosition = clamped;
    _repaintCanvas();
    final payloads = _hwPointer.releaseAll(remotePos: clamped);
    _sendMousePayloadsSync(payloads);
  }

  void onHardwareScroll(Offset scrollDelta, {required bool isTrackpadKind}) {
    if (inputMode == PointerInputMode.mouse && !isTrackpadKind) {
      final mapped = CapturedMouseMapper.mapPhysicalMouseFlutterScroll(
        scrollDelta: scrollDelta,
      );
      if (mapped.wheelDx != 0 || mapped.wheelDy != 0) {
        scrollWheel(mapped.wheelDy, deltaX: mapped.wheelDx);
      }
      return;
    }
    final mapped = TrackpadScrollMapper.mapPointerScrollWithCarry(
      scrollDelta: scrollDelta,
      remainderIn: _pointerScrollRemainder,
      isTrackpadKind: isTrackpadKind,
      reverseScroll: reverseScroll,
    );
    _pointerScrollRemainder = mapped.remainderOut;
    if (mapped.wheelDx != 0 || mapped.wheelDy != 0) {
      scrollWheel(mapped.wheelDy, deltaX: mapped.wheelDx);
    }
  }

  void onHardwareTrackpadPan(Offset panDelta) {
    final mapped = TrackpadScrollMapper.mapTrackpadPan(
      panDelta: panDelta,
      remainder: _trackpadPanRemainder,
      stepPx: 18.0,
      reverseScroll: reverseScroll,
    );
    _trackpadPanRemainder = mapped.remainderOut;
    if (mapped.wheelDx != 0 || mapped.wheelDy != 0) {
      scrollWheel(mapped.wheelDy, deltaX: mapped.wheelDx);
    }
  }

  Map<String, String> _withAllModifiers(Map<String, String> base) {
    final out = Map<String, String>.from(base);
    if (ctrlLocked || _hwCtrl) out['ctrl'] = 'true';
    if (altLocked || _hwAlt) out['alt'] = 'true';
    if (shiftLocked || _hwShift) out['shift'] = 'true';
    if (winLocked || _hwMeta) out['command'] = 'true';
    return out;
  }

  // External Physical Keyboard Direct Input
  int _buildLockModes() {
    const capslock = 1;
    const numlock = 2;
    const scrolllock = 3;
    var mask = 0;
    final locks = HardwareKeyboard.instance.lockModesEnabled;
    if (locks.contains(KeyboardLockMode.capsLock)) mask |= (1 << capslock);
    if (locks.contains(KeyboardLockMode.numLock)) mask |= (1 << numlock);
    if (locks.contains(KeyboardLockMode.scrollLock)) mask |= (1 << scrolllock);
    return mask;
  }

  void _updatePhysicalModifiers(KeyEvent e) {
    final isDown = e is KeyDownEvent || e is KeyRepeatEvent;
    final p = e.physicalKey;
    if (p == PhysicalKeyboardKey.controlLeft || p == PhysicalKeyboardKey.controlRight) {
      _hwCtrl = isDown;
    } else if (p == PhysicalKeyboardKey.altLeft || p == PhysicalKeyboardKey.altRight) {
      _hwAlt = isDown;
    } else if (p == PhysicalKeyboardKey.shiftLeft || p == PhysicalKeyboardKey.shiftRight) {
      _hwShift = isDown;
    } else if (p == PhysicalKeyboardKey.metaLeft || p == PhysicalKeyboardKey.metaRight) {
      _hwMeta = isDown;
    } else {
      final hw = HardwareKeyboard.instance;
      _hwCtrl = hw.isControlPressed;
      _hwAlt = hw.isAltPressed;
      _hwShift = hw.isShiftPressed;
      _hwMeta = hw.isMetaPressed;
    }
  }

  bool isRemoteHardwareKeyPressed(KeyEvent event) {
    final name = HardwareInputMapper.normalizeLegacyKeyName(
      HardwareInputMapper.physicalKeyMap[event.physicalKey.usbHidUsage] ??
      HardwareInputMapper.logicalKeyMap[event.logicalKey.keyId] ?? event.logicalKey.keyLabel);
    final rawHid = event.physicalKey.usbHidUsage;
    final isKbUsagePage = (rawHid >> 16) == 0x0007 && rawHid >= 0x00070004;
    return (isKbUsagePage && _pressedUsbHid16.contains(rawHid & 0xffff)) ||
        _pressedLegacyKeys.contains(name);
  }

  KeyEventResult handleHardwareKeyEvent(KeyEvent e) {
    if (!connected || waitingPassword) {
      return KeyEventResult.ignored;
    }
    _updatePhysicalModifiers(e);

    final isDown = e is KeyDownEvent || e is KeyRepeatEvent;
    final ctrlNow = _hwCtrl || ctrlLocked || HardwareKeyboard.instance.isControlPressed;
    final altNow = _hwAlt || altLocked || HardwareKeyboard.instance.isAltPressed;

    if (HardwareInputMapper.isToggleMouseCaptureShortcut(
      usbHidUsage: e.physicalKey.usbHidUsage,
      logicalKeyId: e.logicalKey.keyId,
      keyLabel: e.logicalKey.keyLabel,
      isDown: isDown,
      isRepeat: e is KeyRepeatEvent,
      ctrlPressed: ctrlNow,
      altPressed: altNow,
    )) {
      // Release Ctrl & Alt on Windows immediately so Windows doesn't stay stuck in Ctrl+Alt+Click!
      releaseAllRemoteInputs();
      if (inputMode == PointerInputMode.mouse) {
        if (pointerCapturePausedForUi) {
          unawaited(resumePointerCaptureAfterUi());
          onUiNotice?.call('已重新锁定鼠标到远控画面');
        } else {
          unawaited(pausePointerCaptureForUi());
          onUiNotice?.call('已临时释放鼠标（可点顶部菜单，按 Ctrl+Alt+M 或点画面恢复锁定）');
        }
      } else {
        unawaited(setInputMode(PointerInputMode.mouse));
        onUiNotice?.call('已开启鼠标模式（Ctrl+Alt+M 可临时释放指针）');
      }
      return KeyEventResult.handled;
    }

    final plan = HardwareInputMapper.planKeyEvent(
      usbHidUsage: e.physicalKey.usbHidUsage,
      logicalKeyId: e.logicalKey.keyId,
      keyLabel: e.logicalKey.keyLabel,
      character: e.character,
      isDown: isDown,
      isRepeat: e is KeyRepeatEvent,
      ctrlPressed: ctrlNow,
    );

    if (plan.mode == HardwareKeyMode.ignore) {
      return KeyEventResult.ignored;
    }

    if (isDown &&
        plan.vkName != 'VK_CONTROL' &&
        plan.vkName != 'RControl' &&
        plan.vkName != 'VK_MENU' &&
        plan.vkName != 'RAlt' &&
        plan.vkName != 'VK_SHIFT' &&
        plan.vkName != 'RShift' &&
        plan.vkName != 'Meta' &&
        plan.vkName != 'RWin') {
      _lastHardwareTypingUs = DateTime.now().microsecondsSinceEpoch;
      _cursorAtLastTyping = cursorPosition;
    }

    unawaited(_dispatchHardwareKeyPlan(plan));
    return KeyEventResult.handled;
  }

  final Set<String> _hidRoutedAsLegacy = {};

  Future<void> _dispatchHardwareKeyPlan(HardwareKeyPlan plan) {
    final hasSticky = ctrlLocked || altLocked || shiftLocked || winLocked;
    final alt = _hwAlt || altLocked;
    final ctrl = _hwCtrl || ctrlLocked;
    final shift = _hwShift || shiftLocked;
    final command = _hwMeta || winLocked;
    final lockModes = _buildLockModes();
    final isModifierKey = const {
      'VK_CONTROL', 'RControl', 'VK_MENU', 'RAlt', 'VK_SHIFT', 'RShift', 'Meta', 'RWin',
    }.contains(plan.vkName);
    final routeStickyAsLegacy = plan.mode == HardwareKeyMode.usbHidMap &&
        plan.vkName.isNotEmpty &&
        (plan.down
            ? (hasSticky && !isModifierKey)
            : _hidRoutedAsLegacy.remove(plan.vkName));
    if (plan.down && routeStickyAsLegacy) {
      _hidRoutedAsLegacy.add(plan.vkName);
      ctrlLocked = altLocked = shiftLocked = winLocked = false;
      notifyListeners();
    }
    if (plan.mode == HardwareKeyMode.usbHidMap && !routeStickyAsLegacy) {
      if (plan.down) {
        _pressedUsbHid16.add(plan.usbHid16);
      } else {
        _pressedUsbHid16.remove(plan.usbHid16);
      }
    } else if (plan.mode == HardwareKeyMode.legacyVk || routeStickyAsLegacy) {
      if (plan.down) {
        _pressedLegacyKeys.add(plan.vkName);
      } else {
        _pressedLegacyKeys.remove(plan.vkName);
      }
    }
    return _enqueueRemoteInput((id) async {
      if (plan.syncClipboardBeforeSend) await pushClipboardToRemote(force: true);
      if (routeStickyAsLegacy) {
        await bridge.sessionInputKey(
          sessionId: id,
          name: plan.vkName,
          down: plan.down,
          press: plan.press,
          alt: alt,
          ctrl: ctrl,
          shift: shift,
          command: command,
        );
        return;
      }
      switch (plan.mode) {
        case HardwareKeyMode.usbHidMap:
          await bridge.sessionHandleFlutterKeyEvent(sessionId: id,
            character: plan.character, usbHid: plan.usbHid16,
            lockModes: lockModes, downOrUp: plan.down);
        case HardwareKeyMode.legacyVk:
          await bridge.sessionInputKey(sessionId: id, name: plan.vkName,
            down: plan.down, press: plan.press, alt: alt, ctrl: ctrl, shift: shift, command: command);
        case HardwareKeyMode.textCommit:
          await bridge.sessionInputString(id, plan.character);
        case HardwareKeyMode.ignore:
          break;
      }
    });
  }

  // Soft Keyboard Controls
  void toggleModifier(String mod) {
    switch (mod) {
      case 'ctrl':
        ctrlLocked = !ctrlLocked;
      case 'alt':
        altLocked = !altLocked;
      case 'shift':
        shiftLocked = !shiftLocked;
      case 'win':
        winLocked = !winLocked;
    }
    _emitModifiers();
  }

  Future<void> tapKey(
    String vkName, {
    bool? forceCtrl,
    bool? forceAlt,
    bool? forceShift,
    bool? forceWin,
  }) async {
    final hasForced = forceCtrl != null || forceAlt != null || forceShift != null || forceWin != null;
    final useCtrl = hasForced ? (forceCtrl ?? false) : (ctrlLocked || _hwCtrl);
    final useAlt = hasForced ? (forceAlt ?? false) : (altLocked || _hwAlt);
    final useShift = hasForced ? (forceShift ?? false) : (shiftLocked || _hwShift);
    final useWin = hasForced ? (forceWin ?? false) : (winLocked || _hwMeta);
    final name = HardwareInputMapper.normalizeLegacyKeyName(vkName);
    if (!hasForced && (ctrlLocked || altLocked || shiftLocked || winLocked)) {
      ctrlLocked = altLocked = shiftLocked = winLocked = false;
      _emitModifiers();
    }
    await _enqueueRemoteInput((id) async {
      if (useCtrl && name == 'VK_V') await pushClipboardToRemote(force: true);
      try {
        await bridge.sessionInputKey(sessionId: id, name: name, down: true, press: false,
          alt: useAlt, ctrl: useCtrl, shift: useShift, command: useWin);
      } finally {
        await bridge.sessionInputKey(sessionId: id, name: name, down: false, press: false,
          alt: useAlt, ctrl: useCtrl, shift: useShift, command: useWin);
      }
    });
  }

  Future<void> sendText(String text) async {
    if (text.isEmpty) return;
    await _enqueueRemoteInput((id) => bridge.sessionInputString(id, text));
  }

  static String computePeerPowerProof({
    required String peerId,
    required String password,
    required String action,
    required int tsSec,
  }) {
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    final cleanAct = action.trim().toLowerCase();
    final pw = password.trim();
    if (cleanId.isEmpty || pw.isEmpty || cleanAct.isEmpty) return '';
    final msg = utf8.encode('rd-pwr|$cleanId|$cleanAct|$tsSec');
    return Hmac(sha256, utf8.encode(pw)).convert(msg).toString();
  }

  static String computePeerHubProof({
    required String peerId,
    required String password,
    required int tsSec,
  }) {
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    final pw = password.trim();
    if (cleanId.isEmpty || pw.isEmpty) return '';
    final msg = utf8.encode('rd-hub|$cleanId|$tsSec');
    return Hmac(sha256, utf8.encode(pw)).convert(msg).toString();
  }

  static String computePeerHubProofV2({
    required String peerId,
    required String password,
    required String actionScope,
    required int tsSec,
  }) {
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    final scope = actionScope.trim().toLowerCase();
    final pw = password.trim();
    if (cleanId.isEmpty || pw.isEmpty || scope.isEmpty) return '';
    final msg = utf8.encode('rd-hub-v2|$scope|$cleanId|$tsSec');
    return Hmac(sha256, utf8.encode(pw)).convert(msg).toString();
  }

  Future<void> prepareHeadlessFileHub({String serverHostOverride = ''}) async {
    _headlessFileOnly = true;
    await _preparePhysicalNetwork();
    if (_disposed) return;
    try {
      await ensureServerReady?.call();
    } catch (_) {}
    if (_disposed) return;
    final srv = serverHostOverride.isNotEmpty
        ? serverHostOverride
        : bridge.mainGetOptionSync('custom-rendezvous-server').trim();
    if (srv.isNotEmpty) {
      await LoopbackRelayGuard.instance.pointToServer(srv);
      unawaited(_refreshNodeAuthorizationQuietly(srv));
      _activeDialTarget = await _resolveFastestDialTarget(srv);
      if (_disposed) return;
    }
    await fetchHubMessages(serverHostOverride: srv);
    if (_disposed) return;
    _hubPollTimer?.cancel();
    _hubPollTimer = Timer.periodic(const Duration(milliseconds: 2400), (_) {
      if (!_disposed) {
        unawaited(fetchHubMessages(serverHostOverride: srv, silent: true));
      }
    });
  }

  String _activeGateServer([String overrideHost = '']) {
    if (overrideHost.trim().isNotEmpty) return overrideHost.trim();
    return bridge.mainGetOptionSync('custom-rendezvous-server').trim();
  }

  Future<bool> fetchHubMessages({String serverHostOverride = '', bool silent = false}) async {
    if (_disposed || _fetchingHub) return false;
    final authority = RemoteDeskAppStore.parseGateAuthority(_activeGateServer(serverHostOverride));
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (authority.isEmpty || cleanId.isEmpty || password.trim().isEmpty) {
      return false;
    }
    _fetchingHub = true;
    final clearEpoch = _hubClearEpoch;
    if (!silent && hubMessages.isEmpty) {
      loadingHub = true;
      notifyListeners();
    }
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerHubProof(peerId: cleanId, password: password, tsSec: ts);
    final proofV2 = computePeerHubProofV2(peerId: cleanId, password: password, actionScope: 'hub_list', tsSec: ts);
    try {
      final uri = Uri.http(authority, '/api/public/peer-hub/list');
      final req = await _gateHttpClient.postUrl(uri).timeout(const Duration(milliseconds: 2200));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'since_ts': 0.0,
        'mobile_code': mobileAccessCode,
        'mobile_uid': mobileClientUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 2200));
      if (resp.statusCode != 200 && resp.statusCode != 403) {
        await resp.drain<void>().timeout(const Duration(milliseconds: 1000));
        return false;
      }
      final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1500));
      if (resp.statusCode == 403) {
        try {
          final errMap = jsonDecode(body);
          if (errMap is Map && errMap['mobile_auth_revoked'] == true) {
            onMobileAuthRevoked?.call(errMap['error']?.toString() ?? '手机授权码已被机主停用');
          }
        } catch (_) {}
      } else if (resp.statusCode == 200) {
        if (_hubClearEpoch != clearEpoch) return false;
        final parsed = jsonDecode(body);
        if (parsed is Map && parsed['ok'] == true) {
          final rawList = parsed['messages'];
          final nextList = <PeerHubMessage>[];
          if (rawList is List) {
            for (final m in rawList) {
              if (m is Map) {
                nextList.add(PeerHubMessage.fromJson(m));
              }
            }
          }
          latestServerVersion = parsed['latest_version']?.toString() ?? latestServerVersion;
          latestReleaseNotes = parsed['release_notes']?.toString() ?? latestReleaseNotes;
          final apkUrl = parsed['apk_download_url']?.toString() ?? '';
          if (apkUrl.isNotEmpty) {
            latestApkDownloadUrl = apkUrl;
          }
          final prevSig = hubMessages.map((m) => '${m.id}:${m.ts}:${m.text.length}:${m.fileSize}').join('|');
          final nextSig = nextList.map((m) => '${m.id}:${m.ts}:${m.text.length}:${m.fileSize}').join('|');
          hubMessages = nextList;
          if (loadingHub || prevSig != nextSig) {
            loadingHub = false;
            _emitHubVersion();
          }
          return true;
        }
      }
    } catch (_) {} finally {
      _fetchingHub = false;
    }
    if (loadingHub) {
      loadingHub = false;
      notifyListeners();
    }
    return false;
  }

  Future<bool> sendHubTextMessage(String text, {String serverHostOverride = ''}) async {
    final cleanText = text.trim();
    if (_disposed || cleanText.isEmpty) return false;
    return _postHubEntry(
      kind: 'text',
      text: cleanText,
      serverHostOverride: serverHostOverride,
    );
  }

  Future<bool> _postHubEntry({
    required String kind,
    String text = '',
    String fileName = '',
    int fileSize = 0,
    String relPath = '',
    String serverHostOverride = '',
  }) async {
    final authority = RemoteDeskAppStore.parseGateAuthority(_activeGateServer(serverHostOverride));
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (authority.isEmpty || cleanId.isEmpty || password.trim().isEmpty) return false;
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerHubProof(peerId: cleanId, password: password, tsSec: ts);
    final proofV2 = computePeerHubProofV2(peerId: cleanId, password: password, actionScope: 'hub_send', tsSec: ts);
    try {
      final uri = Uri.http(authority, '/api/public/peer-hub/send');
      final req = await _gateHttpClient.postUrl(uri).timeout(const Duration(milliseconds: 2500));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'kind': kind,
        'text': text,
        'file_name': fileName,
        'file_size': fileSize,
        'rel_path': relPath,
        'sender_name': mobileDeviceName,
        'mobile_code': mobileAccessCode,
        'mobile_uid': mobileClientUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 2500));
      if (resp.statusCode != 200) {
        await resp.drain<void>().timeout(const Duration(milliseconds: 1000));
        return false;
      }
      final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1200));
      if (resp.statusCode == 200) {
        final parsed = jsonDecode(body);
        if (parsed is Map && parsed['ok'] == true) {
          await fetchHubMessages(serverHostOverride: serverHostOverride, silent: true);
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  Future<bool> clearHubHistory({String serverHostOverride = ''}) async {
    final authority = RemoteDeskAppStore.parseGateAuthority(_activeGateServer(serverHostOverride));
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (authority.isEmpty || cleanId.isEmpty || password.trim().isEmpty) return false;
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerHubProof(peerId: cleanId, password: password, tsSec: ts);
    final proofV2 = computePeerHubProofV2(peerId: cleanId, password: password, actionScope: 'hub_clear', tsSec: ts);
    try {
      final uri = Uri.http(authority, '/api/public/peer-hub/clear');
      final req = await _gateHttpClient.postUrl(uri).timeout(const Duration(milliseconds: 2200));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'mobile_code': mobileAccessCode,
        'mobile_uid': mobileClientUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 2200));
      await resp.drain<void>().timeout(const Duration(milliseconds: 800));
      if (resp.statusCode == 200) {
        _hubClearEpoch++;
        hubMessages = const [];
        _emitHubVersion();
        return true;
      }
    } catch (_) {}
    return false;
  }

  static bool _isArchiveFileName(String name) {
    final low = name.toLowerCase();
    return low.endsWith('.zip') ||
        low.endsWith('.rar') ||
        low.endsWith('.7z') ||
        low.endsWith('.tar') ||
        low.endsWith('.gz') ||
        low.endsWith('.tgz') ||
        low.endsWith('.iso') ||
        low.endsWith('.apk');
  }

  static Future<bool> sendPeerPowerCommand({
    required HttpClient client,
    required String serverHost,
    required String peerId,
    required String password,
    required String action,
    String mobileCode = '',
    String mobileUid = '',
  }) async {
    final authority = RemoteDeskAppStore.parseGateAuthority(serverHost);
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (authority.isEmpty || cleanId.isEmpty || password.trim().isEmpty) {
      return false;
    }
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerPowerProof(
      peerId: cleanId,
      password: password,
      action: action,
      tsSec: ts,
    );
    if (proof.isEmpty) return false;
    try {
      final uri = Uri.http(authority, '/api/public/peer-power');
      final req = await client.postUrl(uri).timeout(const Duration(milliseconds: 1800));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'action': action,
        'ts': ts,
        'proof': proof,
        'mobile_code': mobileCode,
        'mobile_uid': mobileUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 1800));
      final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1000));
      if (resp.statusCode == 200) {
        final parsed = jsonDecode(body);
        return parsed is Map && parsed['ok'] == true;
      }
    } catch (_) {}
    return false;
  }

  /// Remotely toggles the Windows physical monitor power (`screen_off` <-> `screen_on`),
  /// equivalent to short-pressing the laptop's physical power button while keeping Wi-Fi online.
  Future<bool> toggleRemoteDisplayPower() async {
    if (_disposed) return false;
    final turnOff = !remoteDisplayOff;
    _userRequestedStandbyInSession = turnOff;
    releaseAllRemoteInputs();
    remoteDisplayOff = turnOff;
    _displayPowerGraceUntilMs = DateTime.now().millisecondsSinceEpoch + 6000;
    unawaited(syncPointerCapture());
    if (turnOff) {
      unawaited(setSystemPointerHidden(false));
    }
    notifyListeners();

    final srv = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
    final ok = await sendPeerPowerCommand(
      client: _gateHttpClient,
      serverHost: srv,
      peerId: peerId,
      password: password,
      action: turnOff ? 'screen_off' : 'screen_on',
      mobileCode: mobileAccessCode,
      mobileUid: mobileClientUid,
    );

    if (turnOff && !ok && !_disposed) {
      _userRequestedStandbyInSession = false;
      remoteDisplayOff = false;
      _displayPowerGraceUntilMs = 0;
      notifyListeners();
    }
    if (!turnOff && !_disposed) {
      // Also inject immediate pointer nudge + refresh over live session for <50ms instant wake!
      final base = cursorPosition;
      final nudge = _clampToDisplay(Offset(base.dx + 2, base.dy + 1));
      _sendMousePayloadsSync(
        [
          {'x': nudge.dx.round().toString(), 'y': nudge.dy.round().toString()},
          {'x': base.dx.round().toString(), 'y': base.dy.round().toString()},
        ],
        allowWhileDisplayOff: true,
      );
      Future<void>.delayed(const Duration(milliseconds: 450), () {
        if (!_disposed && connected) {
          unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
        }
      });
    }
    return ok;
  }

  /// Locks the remote Windows workstation immediately and transitions UI state to locked.
  Future<void> sendCtrlAltDel() => _enqueueRemoteInput((id) async {
        await bridge.sessionCtrlAltDel(id);
      });

  Future<void> lockRemoteWindows() async {
    if (_disposed) return;
    releaseAllRemoteInputs();
    remoteScreenLocked = true;
    _manualLockHeld = true;
    _lockStateGraceUntilMs = DateTime.now().millisecondsSinceEpoch + 8000;
    notifyListeners();
    try {
      await bridge.sessionLockScreen(sessionId);
    } catch (_) {}
    Future<void>.delayed(const Duration(milliseconds: 650), () {
      if (!_disposed && connected) {
        unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
      }
    });
    Future<void>.delayed(const Duration(milliseconds: 1400), () {
      if (!_disposed && connected) {
        unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
      }
    });
  }

  /// Wakes a sleeping/blanked Windows lock screen (`Winlogon` + DPMS display-off)
  /// via mouse nudge + SAS (`Ctrl+Alt+Del`), then optionally types the Windows PIN/password and presses Enter.
  Future<void> wakeAndUnlockWindows({String pin = ''}) async {
    if (_disposed) return;
    releaseAllRemoteInputs();
    if (remoteDisplayOff) {
      _userRequestedStandbyInSession = false;
      remoteDisplayOff = false;
      _displayPowerGraceUntilMs = DateTime.now().millisecondsSinceEpoch + 5000;
      notifyListeners();
      final srv = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
      if (srv.isNotEmpty && password.isNotEmpty) {
        unawaited(sendPeerPowerCommand(
          client: _gateHttpClient,
          serverHost: srv,
          peerId: peerId,
          password: password,
          action: 'screen_on',
          mobileCode: mobileAccessCode,
          mobileUid: mobileClientUid,
        ));
      }
    }

    // 1. Subtle pointer nudge to wake Windows display-off (VIDEOCONLOCK) immediately
    final base = cursorPosition;
    final nudge = _clampToDisplay(Offset(base.dx + 3, base.dy + 2));
    _sendMousePayloadsSync(
      [
        {'x': nudge.dx.round().toString(), 'y': nudge.dy.round().toString()},
        {'x': base.dx.round().toString(), 'y': base.dy.round().toString()},
      ],
      allowWhileDisplayOff: true,
    );

    // 2. Dismiss lock wallpaper curtain & focus empty credential box via Escape + SAS (Ctrl+Alt+Del)
    await _enqueueRemoteInput((id) async {
      try {
        await bridge.sessionInputKey(
          sessionId: id,
          name: 'VK_ESCAPE',
          down: true,
          press: true,
        );
      } catch (_) {}
      try {
        await bridge.sessionCtrlAltDel(id);
      } catch (_) {}
    });

    await Future<void>.delayed(const Duration(milliseconds: 480));
    if (_disposed) return;

    if (pin.isNotEmpty) {
      await _enqueueRemoteInput((id) async {
        await bridge.sessionInputString(id, pin);
        await Future<void>.delayed(const Duration(milliseconds: 140));
        if (_disposed || id != sessionId) return;
        await bridge.sessionInputKey(
          sessionId: id,
          name: 'VK_ENTER',
          down: true,
          press: true,
        );
      });
      _manualLockHeld = false;
      _lockStateGraceUntilMs = DateTime.now().millisecondsSinceEpoch + 6500;
      Future<void>.delayed(const Duration(milliseconds: 850), () {
        if (!_disposed) {
          remoteScreenLocked = false;
          notifyListeners();
        }
      });
    }

    // 3. Request fresh keyframes across Winlogon -> Desktop session switch
    Future<void>.delayed(const Duration(milliseconds: 700), () {
      if (!_disposed && connected) {
        unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
      }
    });
    Future<void>.delayed(const Duration(milliseconds: 1600), () {
      if (!_disposed && connected) {
        unawaited(bridge.sessionRefresh(sessionId, currentDisplay));
      }
    });
  }

  // Session Options: Quality, FPS, Hardware Codec, Resolution, Privacy Mode, Audio, Monitor, Clipboard
  Future<void> setQuality(String quality) async {
    imageQuality = quality;
    await _applyStreamQualityPlan(refresh: false);
    notifyListeners();
  }

  Future<void> setTargetFps(int fps) async {
    targetFps = fps.clamp(30, 144);
    await _applyStreamQualityPlan(refresh: false);
    notifyListeners();
  }

  Future<void> changeRemoteResolution(int width, int height) async {
    if (width <= 0 || height <= 0) return;
    await bridge.sessionChangeResolution(sessionId, currentDisplay, width, height);
  }

  Future<void> setPreferredCodec(String codec) async {
    preferredCodec = codec;
    await bridge.mainSetOption('codec-preference', codec);
    await bridge.sessionPeerOption(sessionId, 'codec-preference', codec);
    await bridge.sessionChangePreferCodec(sessionId);
    await bridge.sessionRefresh(sessionId, currentDisplay);
    notifyListeners();
  }

  /// Mode A (`👁️ 隐私黑屏`): Turns ONLY the controlled computer's physical monitor(s) pure #000000 black
  /// via Windows DWM `WDA_EXCLUDEFROMCAPTURE` without blocking multi-device connections or Owner Stealth.
  Future<bool?> togglePrivacyMode({String? implKey}) async {
    if (_disposed || !connected) return null;
    if (_privacyToggleBusy) {
      return privacyModeEnabled;
    }
    _privacyToggleBusy = true;
    final prevBlack = physicalPrivacyBlack;
    final prevPriv = privacyModeEnabled;
    final prevUsingDwm = _usingDwmPrivacyBlack;
    final prevBlackGrace = _privacyBlackGraceUntilMs;
    final prevTransGrace = _privacyTransitionGraceUntilMs;
    final turnOn = !prevBlack;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _privacyBlackGraceUntilMs = nowMs + 4500;
    _privacyTransitionGraceUntilMs = nowMs + 2000;
    _usingDwmPrivacyBlack = true;
    physicalPrivacyBlack = turnOn;
    privacyModeEnabled = turnOn;
    notifyListeners();

    final srv = _getCachedActiveServer();
    try {
      final ok = await sendPeerPowerCommand(
        client: _gateHttpClient,
        serverHost: srv,
        peerId: peerId,
        password: password,
        action: turnOn ? 'privacy_black_on' : 'privacy_black_off',
        mobileCode: mobileAccessCode,
        mobileUid: mobileClientUid,
      );
      if (!ok) {
        physicalPrivacyBlack = prevBlack;
        privacyModeEnabled = prevPriv;
        _usingDwmPrivacyBlack = prevUsingDwm;
        _privacyBlackGraceUntilMs = prevBlackGrace;
        _privacyTransitionGraceUntilMs = prevTransGrace;
        notifyListeners();
        onUiNotice?.call('隐私黑屏切换失败，请检查网络或确认电脑端为新版');
        return null;
      }
      return turnOn;
    } catch (_) {
      physicalPrivacyBlack = prevBlack;
      privacyModeEnabled = prevPriv;
      _usingDwmPrivacyBlack = prevUsingDwm;
      _privacyBlackGraceUntilMs = prevBlackGrace;
      _privacyTransitionGraceUntilMs = prevTransGrace;
      notifyListeners();
      onUiNotice?.call('切换隐私黑屏失败，请重试');
      return null;
    } finally {
      _privacyToggleBusy = false;
    }
  }

  /// Mode B (`🛡️ 独占防窥`): Independently blocks other non-owner devices from connecting simultaneously,
  /// regardless of whether physical monitor blackout (`👁️ 隐私黑屏`) is on or off.
  Future<bool?> toggleExclusiveMode() async {
    if (_disposed || !connected || _exclusiveToggleBusy) return exclusiveModeEnabled;
    _exclusiveToggleBusy = true;
    final prevExclusive = exclusiveModeEnabled;
    final prevSpectators = spectators;
    final target = !prevExclusive;
    exclusiveModeEnabled = target;
    if (target) {
      spectators = const [];
    }
    notifyListeners();
    try {
      final srv = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
      final ok = await _syncPeerSessionOnce(srv, setExclusive: target);
      if (!ok && !_disposed) {
        exclusiveModeEnabled = prevExclusive;
        spectators = prevSpectators;
        notifyListeners();
        onUiNotice?.call('切换独占防窥保护失败，请重试');
        return null;
      }
      return exclusiveModeEnabled;
    } catch (_) {
      if (!_disposed) {
        exclusiveModeEnabled = prevExclusive;
        spectators = prevSpectators;
        notifyListeners();
        onUiNotice?.call('切换独占防窥保护失败，请重试');
      }
      return null;
    } finally {
      _exclusiveToggleBusy = false;
    }
  }

  /// Kicks spectator device(s) out of the current remote session (and optionally enables Exclusive Mode).
  Future<int> kickSpectators({
    String targetViewerId = 'all',
    bool alsoEnableExclusive = false,
  }) async {
    if (_disposed) return 0;
    final srv = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
    final authority = RemoteDeskAppStore.parseGateAuthority(srv);
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (authority.isEmpty || cleanId.isEmpty || password.trim().isEmpty) return 0;

    final prevSpectators = spectators;
    final prevExclusive = exclusiveModeEnabled;
    final prevCount = spectators.length;
    if (targetViewerId == 'all') {
      spectators = const [];
    } else {
      spectators = spectators.where((s) => s.viewerId != targetViewerId).toList();
    }
    if (alsoEnableExclusive) {
      exclusiveModeEnabled = true;
    }
    notifyListeners();

    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerHubProof(peerId: cleanId, password: password, tsSec: ts);
    final proofV2 = computePeerHubProofV2(peerId: cleanId, password: password, actionScope: 'session_kick', tsSec: ts);
    try {
      final uri = Uri.http(authority, '/api/public/peer-session/kick');
      final req = await _gateHttpClient.postUrl(uri).timeout(const Duration(milliseconds: 2000));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'caller_viewer_id': viewerSessionId,
        'target_viewer_id': targetViewerId,
        'enable_exclusive': alsoEnableExclusive,
        'mobile_code': mobileAccessCode,
        'mobile_uid': mobileClientUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 2000));
      if (resp.statusCode != 200) {
        await resp.drain<void>().timeout(const Duration(milliseconds: 1000));
        spectators = prevSpectators;
        exclusiveModeEnabled = prevExclusive;
        notifyListeners();
        return 0;
      }
      final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1000));
      final map = jsonDecode(body);
      if (map is Map && map['ok'] == true) {
        exclusiveModeEnabled = map['exclusive_mode'] == true;
        notifyListeners();
        return (map['kicked_count'] as num?)?.toInt() ?? prevCount;
      }
    } catch (_) {}
    spectators = prevSpectators;
    exclusiveModeEnabled = prevExclusive;
    notifyListeners();
    return 0;
  }

  Future<bool> _syncPeerSessionOnce(
    String activeServer, {
    bool? setExclusive,
    bool preConnectCheck = false,
  }) async {
    if (_disposed || (_syncingPeerSession && setExclusive == null && !preConnectCheck)) {
      return true;
    }
    final authority = RemoteDeskAppStore.parseGateAuthority(activeServer);
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (authority.isEmpty || cleanId.isEmpty || password.trim().isEmpty) {
      return true;
    }
    _syncingPeerSession = true;
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerHubProof(peerId: cleanId, password: password, tsSec: ts);
    final proofV2 = computePeerHubProofV2(peerId: cleanId, password: password, actionScope: 'session_sync', tsSec: ts);
    try {
      final uri = Uri.http(authority, '/api/public/peer-session/sync');
      final req = await _gateHttpClient.postUrl(uri).timeout(const Duration(milliseconds: 1600));
      req.headers.contentType = ContentType.json;
      final payload = <String, dynamic>{
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'viewer_id': viewerSessionId,
        'device_name': mobileDeviceName,
        'action': 'sync',
        'mobile_code': mobileAccessCode,
        'mobile_uid': mobileClientUid,
      };
      if (setExclusive != null) {
        payload['set_exclusive'] = setExclusive;
      }
      if (preConnectCheck) {
        payload['pre_connect'] = true;
      }
      final raw = utf8.encode(jsonEncode(payload));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 1600));
      final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1000));
      if (_disposed) return false;
      if (resp.statusCode == 403) {
        final parsed = jsonDecode(body);
        final err = (parsed is Map ? parsed['error']?.toString() : null) ?? '访问受限';
        if (parsed is Map && parsed['mobile_auth_revoked'] == true) {
          errorText = err;
          statusText = err;
          notifyListeners();
          onMobileAuthRevoked?.call(err);
          onSessionForceClosed?.call(err);
          return false;
        }
        if (parsed is Map && parsed['auth_invalid'] == true && connected) {
          const rotatedMsg = '电脑端已刷新更换配对码，旧连接已下线，请重新扫码配对';
          errorText = rotatedMsg;
          statusText = rotatedMsg;
          notifyListeners();
          onSessionForceClosed?.call(rotatedMsg);
          return false;
        }
        return true;
      }
      if (resp.statusCode == 200) {
        final parsed = jsonDecode(body);
        if (parsed is Map && parsed['ok'] == true) {
          if (parsed['allowed'] == false) {
            final reason = parsed['reason']?.toString() ??
                (parsed['exclusive_blocked'] == true
                    ? '当前控制者已开启「独占防窥保护」，其他设备暂不可连入'
                    : '你已被当前控制者移出远控会话');
            errorText = reason;
            statusText = reason;
            notifyListeners();
            onSessionForceClosed?.call(reason);
            return false;
          }
          final nextPrimary = parsed['is_primary'] != false;
          final nextExcl = parsed['exclusive_mode'] == true;
          final nextPriv = parsed['privacy_black'] == true;
          final rawSpecs = parsed['spectators'];
          final nextSpecs = <SpectatorDevice>[];
          if (rawSpecs is List) {
            for (final item in rawSpecs) {
              if (item is Map) {
                nextSpecs.add(SpectatorDevice.fromJson(item));
              }
            }
          }
          var dirty = false;
          if (isPrimaryController != nextPrimary) {
            isPrimaryController = nextPrimary;
            dirty = true;
          }
          if (!_exclusiveToggleBusy && exclusiveModeEnabled != nextExcl) {
            exclusiveModeEnabled = nextExcl;
            dirty = true;
          }
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs >= _privacyBlackGraceUntilMs &&
              (_usingDwmPrivacyBlack || nextPriv) &&
              physicalPrivacyBlack != nextPriv) {
            _usingDwmPrivacyBlack = true;
            physicalPrivacyBlack = nextPriv;
            privacyModeEnabled = nextPriv;
            dirty = true;
          }
          final prevIds = spectators.map((s) => s.viewerId).join(',');
          final nextIds = nextSpecs.map((s) => s.viewerId).join(',');
          if (prevIds != nextIds) {
            spectators = nextSpecs;
            dirty = true;
          }
          if (dirty && !_disposed) {
            notifyListeners();
          }
        }
      }
    } catch (_) {
    } finally {
      _syncingPeerSession = false;
    }
    return true;
  }

  Future<void> _notifySessionLeaveQuietly() async {
    if (_headlessFileOnly || password.trim().isEmpty) return;
    final cleanId = peerId.replaceAll(RegExp(r'[^0-9]'), '');
    if (cleanId.isEmpty) return;
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = computePeerHubProof(peerId: cleanId, password: password, tsSec: ts);
    final proofV2 = computePeerHubProofV2(peerId: cleanId, password: password, actionScope: 'session_sync', tsSec: ts);
    final tmpClient = HttpClient()..connectionTimeout = const Duration(milliseconds: 600);
    try {
      final srv = bridge.mainGetOptionSync('custom-rendezvous-server').trim();
      final authority = RemoteDeskAppStore.parseGateAuthority(srv);
      if (authority.isEmpty) return;
      final uri = Uri.http(authority, '/api/public/peer-session/sync');
      final req = await tmpClient.postUrl(uri).timeout(const Duration(milliseconds: 600));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'viewer_id': viewerSessionId,
        'device_name': mobileDeviceName,
        'action': 'leave',
        'mobile_code': mobileAccessCode,
        'mobile_uid': mobileClientUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 600));
      await resp.drain<void>().timeout(const Duration(milliseconds: 400));
    } catch (_) {
    } finally {
      tmpClient.close(force: true);
    }
  }

  Future<void> toggleAudioMute() async {
    await bridge.sessionToggleOption(sessionId, 'disable-audio');
    audioMuted = bridge.sessionGetToggleOptionSync(sessionId, 'disable-audio');
    notifyListeners();
  }

  Future<void> switchMonitor(int index) async {
    if (index < 0 || index >= displays.length) return;
    currentDisplay = index;
    final d = displays[index];
    if (videoTextureId != null) {
      _lastSurfaceWidth = d.width;
      _lastSurfaceHeight = d.height;
      unawaited(hostChannel.invokeMethod('updateVideoSurfaceSize', {
        'textureId': videoTextureId,
        'width': d.width,
        'height': d.height,
      }));
    }
    await bridge.sessionSwitchDisplay(sessionId, index);
    await bridge.sessionSetSize(sessionId, index, d.width, d.height);
    await bridge.sessionRefresh(sessionId, index);
    _repaintCanvas();
    notifyListeners();
  }

  Future<void> pushClipboardToRemote({bool force = true}) async {
    try {
      if (Platform.isIOS) {
        // Explicit paste on iOS uses the engine wire, not Android's JNI callback.
        // Cap getData() wait so iPadOS paste-banner / Handoff stalls never wedge _inputQueue.
        if (!force) return;
        final clip = await Clipboard.getData(Clipboard.kTextPlain)
            .timeout(const Duration(milliseconds: 250), onTimeout: () => null);
        if (clip?.text != null) {
          await bridge.sessionSendClipboardText(sessionId, clip!.text!);
        }
      } else {
        await hostChannel
            .invokeMethod('syncClipboardToRemote', force)
            .timeout(const Duration(milliseconds: 200), onTimeout: () => null);
      }
    } catch (_) {}
  }

  // Remote File Browser & One-Click Phone -> PC `RemoteDesk文件收发` Inbox
  Future<void> openRemoteFolder([String? path]) async {
    loadingRemoteDir = true;
    fileErrorText = '';
    notifyListeners();

    final ok = await _ensureFileSessionReady();
    final fid = _fileSessionId;
    if (!ok || fid == null) {
      loadingRemoteDir = false;
      fileErrorText = '文件互传通道连接超时，请点击下方按钮重试';
      notifyListeners();
      return;
    }

    final targetPath = path ?? remoteCurrentPath;
    if (targetPath.contains(RemoteInboxResolver.inboxFolderName)) {
      final mkdirId = ++_nextJobId;
      _mkdirJobIds.add(mkdirId);
      await bridge.sessionCreateRemoteDir(
        sessionId: fid,
        actId: mkdirId,
        path: targetPath,
      );
      await Future<void>.delayed(const Duration(milliseconds: 90));
    }

    _dirLoadTimer?.cancel();
    _dirLoadTimer = Timer(const Duration(seconds: 8), () {
      if (_disposed || !loadingRemoteDir) return;
      loadingRemoteDir = false;
      _fileSessionConnected = false;
      fileErrorText = '读取电脑目录超时，请点击重试';
      notifyListeners();
    });

    await bridge.sessionReadRemoteDir(fid, targetPath);
  }

  void _onFileDir(Map<String, dynamic> evt) {
    if (evt['is_local']?.toString() == 'true') return;
    _dirLoadTimer?.cancel();
    final wasSilentProbe = _probingHomeForInbox && !loadingRemoteDir;
    _probingHomeForInbox = false;
    loadingRemoteDir = false;
    fileErrorText = '';

    final rawVal = evt['value']?.toString() ?? '';
    if (rawVal.isEmpty) {
      if (!(_homeProbeCompleter?.isCompleted ?? true)) {
        _homeProbeCompleter?.complete();
      }
      if (!wasSilentProbe) notifyListeners();
      return;
    }
    try {
      final parsed = jsonDecode(rawVal) as Map<String, dynamic>;
      final p = parsed['path']?.toString() ?? '';
      final list = (parsed['entries'] as List<dynamic>? ?? []);
      final items = <RemoteFileItem>[];
      for (final raw in list) {
        if (raw is! Map) continue;
        final entryType = (raw['entry_type'] as num?)?.toInt() ?? 4;
        final isDir = entryType <= 3;
        items.add(
          RemoteFileItem(
            name: raw['name']?.toString() ?? '',
            isDir: isDir,
            size: (raw['size'] as num?)?.toInt() ?? 0,
            modifiedSec: (raw['modified_time'] as num?)?.toInt() ?? 0,
          ),
        );
      }
      items.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });

      if (p.isNotEmpty) {
        if (remoteHomePath.isEmpty) {
          remoteHomePath = p;
          _homeEntryNames = items.map((e) => e.name).toList();
        } else if (p == remoteHomePath) {
          _homeEntryNames = items.map((e) => e.name).toList();
        }
        if (!wasSilentProbe || remoteCurrentPath.isEmpty) {
          remoteCurrentPath = p;
          remoteEntries = items;
        }
      }
    } catch (_) {}

    if (!(_homeProbeCompleter?.isCompleted ?? true)) {
      _homeProbeCompleter?.complete();
    }
    if (!wasSilentProbe) {
      notifyListeners();
    }
  }

  String joinRemotePath(String base, String child) {
    if (base.isEmpty || base == '/') return child;
    final sep = base.contains('\\') || base.contains(':') ? '\\' : '/';
    return base.endsWith(sep) ? '$base$child' : '$base$sep$child';
  }

  String parentRemotePath(String current) {
    if (current.isEmpty || current == '/') return '/';
    final normalized = current.replaceAll('/', '\\');
    if (RegExp(r'^[A-Za-z]:\\?$').hasMatch(normalized)) {
      return '/';
    }
    final trimmed = normalized.endsWith('\\')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    final idx = trimmed.lastIndexOf('\\');
    if (idx < 0) return '/';
    if (idx == 2 && trimmed[1] == ':') return trimmed.substring(0, 3);
    return trimmed.substring(0, idx);
  }

  Future<int> importPhoneFilesToPcInbox() async {
    try {
      final pickedList = await _withSystemUiGuard(
        () => hostChannel.invokeListMethod<dynamic>('pickFilesForUpload'),
      );
      if (pickedList == null || pickedList.isEmpty) return 0;
      return _enqueuePickedUploads(pickedList, toInbox: true);
    } on PlatformException catch (e) {
      onUiNotice?.call(e.message ?? '未能打开文件选择器，请重试');
      return 0;
    }
  }

  Future<bool> importPhoneFolderToPcInbox() async {
    try {
      final picked = await _withSystemUiGuard(
        () => hostChannel.invokeMapMethod<String, dynamic>('pickFolderForUpload'),
      );
      if (picked == null) return false;
      final count = await _enqueuePickedUploads([picked], toInbox: true);
      return count > 0;
    } on PlatformException catch (e) {
      onUiNotice?.call(e.message ?? '未能打开文件夹选择器，请重试');
      return false;
    }
  }

  Future<int> uploadFilesToCurrentDir() async {
    try {
      final pickedList = await _withSystemUiGuard(
        () => hostChannel.invokeListMethod<dynamic>('pickFilesForUpload'),
      );
      if (pickedList == null || pickedList.isEmpty) return 0;
      return _enqueuePickedUploads(pickedList, toInbox: false);
    } on PlatformException catch (e) {
      onUiNotice?.call(e.message ?? '未能打开文件选择器，请重试');
      return 0;
    }
  }

  Future<bool> uploadFolderToCurrentDir() async {
    try {
      final picked = await _withSystemUiGuard(
        () => hostChannel.invokeMapMethod<String, dynamic>('pickFolderForUpload'),
      );
      if (picked == null) return false;
      final count = await _enqueuePickedUploads([picked], toInbox: false);
      return count > 0;
    } on PlatformException catch (e) {
      onUiNotice?.call(e.message ?? '未能打开文件夹选择器，请重试');
      return false;
    }
  }

  Future<bool> createNewRemoteFolder(String folderName) async {
    final clean = folderName.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    if (clean.isEmpty) return false;
    final ok = await _ensureFileSessionReady();
    final fid = _fileSessionId;
    if (!ok || fid == null) return false;
    final resolved = RemoteInboxResolver.resolveUploadTargetDir(
      currentDir: remoteCurrentPath,
      remoteHomePath: remoteHomePath,
      homeDirEntryNames: _homeEntryNames,
    );
    final newPath = joinRemotePath(resolved.dir, clean);
    final mkdirId = ++_nextJobId;
    _mkdirJobIds.add(mkdirId);
    await bridge.sessionCreateRemoteDir(
      sessionId: fid,
      actId: mkdirId,
      path: newPath,
    );
    await Future<void>.delayed(const Duration(milliseconds: 180));
    await openRemoteFolder(resolved.dir);
    return true;
  }

  Future<int> _enqueuePickedUploads(List<dynamic> pickedList, {required bool toInbox}) async {
    final validItems = <({String localPath, String fileName, bool isDir})>[];
    for (final raw in pickedList) {
      if (raw is! Map) continue;
      final p = raw['path']?.toString() ?? '';
      final n = raw['name']?.toString() ?? '';
      final isDir = raw['isDir'] == true;
      if (p.isNotEmpty && n.isNotEmpty) {
        validItems.add((localPath: p, fileName: n, isDir: isDir));
      }
    }
    if (validItems.isEmpty) return 0;

    final ok = await _ensureFileSessionReady();
    final fid = _fileSessionId;
    if (!ok || fid == null) {
      for (final item in validItems) {
        _cleanupStagedPath(item.localPath);
      }
      activeTransfer = const TransferStatus(
        jobId: -1,
        label: '文件互传通道连接超时',
        error: '无法打开电脑文件互传通道，请重试',
      );
      notifyListeners();
      return 0;
    }

    if (remoteHomePath.isEmpty) {
      _probingHomeForInbox = true;
      _homeProbeCompleter = Completer<void>();
      unawaited(bridge.sessionReadRemoteDir(fid, ''));
      try {
        await _homeProbeCompleter!.future.timeout(const Duration(milliseconds: 1200));
      } catch (_) {}
    }

    final String targetDir;
    final bool needCreate;
    if (toInbox) {
      targetDir = resolvedPcInboxDir;
      needCreate = true;
    } else {
      final resolved = RemoteInboxResolver.resolveUploadTargetDir(
        currentDir: remoteCurrentPath,
        remoteHomePath: remoteHomePath,
        homeDirEntryNames: _homeEntryNames,
      );
      targetDir = resolved.dir;
      needCreate = resolved.needsCreateDir;
    }

    if (needCreate) {
      final mkdirJobId = ++_nextJobId;
      _mkdirJobIds.add(mkdirJobId);
      await bridge.sessionCreateRemoteDir(
        sessionId: fid,
        actId: mkdirJobId,
        path: targetDir,
      );
      await Future<void>.delayed(const Duration(milliseconds: 140));
    }

    final activeUploadRunning = activeTransfer != null &&
        !activeTransfer!.done &&
        activeTransfer!.error.isEmpty &&
        _stagedUploadCleanup.isNotEmpty;
    final wasIdle = _uploadQueue.isEmpty && _stagedUploadCleanup.isEmpty && !activeUploadRunning;
    _activeUploadTargetDir = targetDir;
    final prevBatchTotal = wasIdle ? 0 : _activeUploadBatchTotal;
    _activeUploadBatchTotal = prevBatchTotal + validItems.length;
    for (var i = 0; i < validItems.length; i++) {
      final f = validItems[i];
      _uploadQueue.add(
        _QueuedUploadItem(
          localPath: f.localPath,
          remoteDest: RemoteInboxResolver.buildTargetFilePath(targetDir, f.fileName),
          fileName: f.fileName,
          targetDir: targetDir,
          isDir: f.isDir,
          index: prevBatchTotal + i + 1,
          total: _activeUploadBatchTotal,
        ),
      );
    }

    if (wasIdle) {
      await _startNextQueuedUpload();
    } else {
      notifyListeners();
    }
    return validItems.length;
  }

  Future<void> _startNextQueuedUpload() async {
    if (_uploadQueue.isEmpty) return;
    final ok = await _ensureFileSessionReady();
    final fid = _fileSessionId;
    if (!ok || fid == null) return;
    final item = _uploadQueue.removeAt(0);
    final jobId = ++_nextJobId;
    _stagedUploadCleanup[jobId] = item.localPath;
    int estimatedBytes = 0;
    try {
      if (!item.isDir) {
        final f = File(item.localPath);
        if (f.existsSync()) estimatedBytes = f.lengthSync();
      }
    } catch (_) {}
    _pendingInboxHubNotices[jobId] = (
      fileName: item.fileName,
      isDir: item.isDir,
      fileSize: estimatedBytes,
      toInbox: item.targetDir.contains(RemoteInboxResolver.inboxFolderName),
    );
    final prefix = item.total > 1 ? '(${item.index}/${item.total}) ' : '';
    final kindLbl = item.isDir ? '文件夹' : '';
    final dstHint = item.targetDir.contains(RemoteInboxResolver.inboxFolderName)
        ? ' -> RemoteDesk文件收发'
        : '';
    activeTransfer = TransferStatus(
      jobId: jobId,
      label: '$prefix正在发送$kindLbl ${item.fileName}$dstHint',
    );
    notifyListeners();

    final plan = RemoteInboxResolver.planUploadToPc(
      localPhonePath: item.localPath,
      remotePcFilePath: item.remoteDest,
      isDir: item.isDir,
    );
    await bridge.sessionSendFiles(
      sessionId: fid,
      actId: jobId,
      path: plan.path,
      to: plan.to,
      isRemote: plan.isRemote,
      isDir: plan.isDir,
    );
  }

  Future<void> uploadFileFromPhone() async {
    await uploadFilesToCurrentDir();
  }

  Future<void> downloadInboxHubItemToPhone(PeerHubMessage msg) async {
    final ok = await _ensureFileSessionReady();
    final fid = _fileSessionId;
    if (!ok || fid == null) {
      onUiNotice?.call('电脑当前离线或文件通道未就绪，请确认电脑端已开启在线');
      return;
    }
    if (remoteHomePath.isEmpty) {
      _probingHomeForInbox = true;
      _homeProbeCompleter = Completer<void>();
      unawaited(bridge.sessionReadRemoteDir(fid, ''));
      try {
        await _homeProbeCompleter!.future.timeout(const Duration(milliseconds: 1400));
      } catch (_) {}
    }
    final isDir = msg.kind == 'folder';
    final rawRel = (msg.relPath.isNotEmpty ? msg.relPath : msg.fileName).replaceAll('/', '\\').trim();
    final relParts = rawRel.split('\\').where((p) => p.isNotEmpty && p != '.').toList();
    if (relParts.isEmpty ||
        rawRel.startsWith('\\') ||
        RegExp(r'^[A-Za-z]:').hasMatch(rawRel) ||
        relParts.any((p) => p == '..')) {
      onUiNotice?.call('检测到异常文件路径，已拒绝下载');
      return;
    }
    final rel = relParts.join('\\');
    final displayName = msg.fileName.isNotEmpty ? msg.fileName : relParts.last;
    final tempDir = await getTemporaryDirectory();
    if (_disposed || _fileSessionId != fid) return;
    final jobId = ++_nextJobId;
    var safeLocalName = displayName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    if (safeLocalName.isEmpty || safeLocalName == '.' || safeLocalName == '..') {
      safeLocalName = 'download_$jobId';
    }
    final localTemp = isDir
        ? '${tempDir.path}/rd_dir_$jobId/$safeLocalName'
        : '${tempDir.path}/rd_dl_$jobId/$safeLocalName';
    try {
      if (isDir) {
        await Directory(localTemp).create(recursive: true);
      } else {
        await Directory(localTemp).parent.create(recursive: true);
      }
    } catch (_) {}
    final remoteSrc = joinRemotePath(resolvedPcInboxDir, rel);
    final plan = RemoteInboxResolver.planDownloadToPhone(
      remotePcFilePath: remoteSrc,
      localPhonePath: localTemp,
      isDir: isDir,
    );
    _pendingDownloads[jobId] = (
      localTempPath: localTemp,
      fileName: displayName,
      isDownload: true,
      isDir: isDir,
    );
    activeTransfer = TransferStatus(
      jobId: jobId,
      label: isDir ? '正在下载整个文件夹 $displayName' : '正在下载 $displayName',
    );
    notifyListeners();

    await bridge.sessionSendFiles(
      sessionId: fid,
      actId: jobId,
      path: plan.path,
      to: plan.to,
      isRemote: plan.isRemote,
      isDir: plan.isDir,
    );
  }

  Future<void> downloadRemoteFileToPhone(RemoteFileItem item) async {
    final ok = await _ensureFileSessionReady();
    final fid = _fileSessionId;
    if (!ok || fid == null) return;
    final tempDir = await getTemporaryDirectory();
    if (_disposed || _fileSessionId != fid) return;
    final jobId = ++_nextJobId;
    var safeLocalName = item.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    if (safeLocalName.isEmpty || safeLocalName == '.' || safeLocalName == '..') {
      safeLocalName = 'download_$jobId';
    }
    final localTemp = item.isDir
        ? '${tempDir.path}/rd_dir_$jobId/$safeLocalName'
        : '${tempDir.path}/rd_dl_$jobId/$safeLocalName';
    try {
      if (item.isDir) {
        await Directory(localTemp).create(recursive: true);
      } else {
        await Directory(localTemp).parent.create(recursive: true);
      }
    } catch (_) {}
    final remoteSrc = joinRemotePath(remoteCurrentPath, item.name);
    final plan = RemoteInboxResolver.planDownloadToPhone(
      remotePcFilePath: remoteSrc,
      localPhonePath: localTemp,
      isDir: item.isDir,
    );
    _pendingDownloads[jobId] = (
      localTempPath: localTemp,
      fileName: item.name,
      isDownload: true,
      isDir: item.isDir,
    );
    activeTransfer = TransferStatus(
      jobId: jobId,
      label: item.isDir ? '正在下载整个文件夹 ${item.name}' : '正在下载 ${item.name}',
    );
    notifyListeners();

    await bridge.sessionSendFiles(
      sessionId: fid,
      actId: jobId,
      path: plan.path,
      to: plan.to,
      isRemote: plan.isRemote,
      isDir: plan.isDir,
    );
  }

  Future<void> cancelActiveTransfer() async {
    final cur = activeTransfer;
    if (cur == null || cur.done || cur.error.isNotEmpty || cur.jobId <= 0) return;
    final fid = _fileSessionId;
    final jobId = cur.jobId;
    _pendingInboxHubNotices.remove(jobId);
    _cleanupStagedPath(_stagedUploadCleanup.remove(jobId));
    _resetUploadQueue();
    final dl = _pendingDownloads.remove(jobId);
    if (dl != null) {
      _cleanupStagedPath(dl.localTempPath);
    }
    activeTransfer = TransferStatus(
      jobId: jobId,
      label: cur.label,
      error: '已取消传输',
    );
    _emitTransfer();
    if (fid != null) {
      try {
        await bridge.sessionCancelJob(fid, jobId);
      } catch (_) {}
    }
    Future<void>.delayed(const Duration(seconds: 3), () {
      if (!_disposed && activeTransfer?.jobId == jobId && activeTransfer?.error == '已取消传输') {
        activeTransfer = null;
        _emitTransfer();
      }
    });
  }

  void _onJobProgress(Map<String, dynamic> evt) {
    final id = int.tryParse(evt['id']?.toString() ?? '') ?? 0;
    if (_mkdirJobIds.contains(id)) return;
    if (activeTransfer == null || activeTransfer!.jobId != id) return;
    final finished = double.tryParse(evt['finished_size']?.toString() ?? '0') ?? 0;
    final total = double.tryParse(evt['total_size']?.toString() ?? '0') ?? 0;
    final speed = double.tryParse(evt['speed']?.toString() ?? '0') ?? 0;
    final ratio = total > 0 ? (finished / total).clamp(0.0, 1.0) : 0.0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (ratio < 1.0 && (nowMs - _lastProgressNotifyMs) < 90) {
      return;
    }
    _lastProgressNotifyMs = nowMs;
    final mbps = speed > 0 ? '${(speed / (1024 * 1024)).toStringAsFixed(1)} MB/s' : '';
    activeTransfer = TransferStatus(
      jobId: id,
      label: activeTransfer!.label,
      progress: ratio,
      speedText: mbps,
    );
    _emitTransfer();
  }

  void _cleanupStagedPath(String? path) {
    if (path == null || path.isEmpty) return;
    unawaited(Future<void>(() async {
      try {
        final f = File(path);
        if (await f.exists()) {
          final parent = f.parent;
          await f.delete();
          if (parent.path.contains('rd_stage') || parent.path.contains('rd_dl_')) {
            try {
              if ((await parent.list().isEmpty)) {
                await parent.delete();
              }
            } catch (_) {}
          }
          return;
        }
        final d = Directory(path);
        if (await d.exists()) {
          final parent = d.parent;
          await d.delete(recursive: true);
          if (parent.path.contains('rd_stage') || parent.path.contains('rd_dir_')) {
            try {
              if ((await parent.list().isEmpty)) {
                await parent.delete();
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }));
  }

  Future<void> _onJobDone(Map<String, dynamic> evt) async {
    final id = int.tryParse(evt['id']?.toString() ?? '') ?? 0;
    if (_mkdirJobIds.remove(id)) return;
    _cleanupStagedPath(_stagedUploadCleanup.remove(id));
    final hubNotice = _pendingInboxHubNotices.remove(id);
    if (hubNotice != null && hubNotice.toInbox) {
      final kind = hubNotice.isDir
          ? 'folder'
          : (_isArchiveFileName(hubNotice.fileName) ? 'archive' : 'file');
      unawaited(_postHubEntry(
        kind: kind,
        fileName: hubNotice.fileName,
        fileSize: hubNotice.fileSize,
        relPath: hubNotice.fileName,
      ));
    }

    final dl = _pendingDownloads.remove(id);
    if (dl != null) {
      _downloadSaveQueue.add((
        id: id,
        localTempPath: dl.localTempPath,
        fileName: dl.fileName,
        isDir: dl.isDir,
      ));
      unawaited(_drainDownloadSaveQueue());
      // Never leave uploads queued behind a completed download!
      if (_uploadQueue.isNotEmpty) {
        await _startNextQueuedUpload();
      }
      return;
    }

    if (_uploadQueue.isNotEmpty) {
      await _startNextQueuedUpload();
      return;
    }

    final refreshPath =
        _activeUploadTargetDir.isNotEmpty ? _activeUploadTargetDir : remoteCurrentPath;
    if (refreshPath.isNotEmpty) {
      remoteCurrentPath = refreshPath;
      await openRemoteFolder(refreshPath);
    }

    if (activeTransfer?.jobId == id) {
      final doneMsg = _activeUploadTargetDir.contains(RemoteInboxResolver.inboxFolderName)
          ? '✅ 已导入 $_activeUploadBatchTotal 个文件至电脑 RemoteDesk文件收发'
          : '✅ 文件上传完成';
      activeTransfer = TransferStatus(
        jobId: id,
        label: doneMsg,
        progress: 1.0,
        done: true,
      );
      _activeUploadBatchTotal = 0;
      _emitTransfer();
      Future<void>.delayed(const Duration(seconds: 4), () {
        if (!_disposed && activeTransfer?.jobId == id && (activeTransfer?.done ?? false)) {
          activeTransfer = null;
          _emitTransfer();
        }
      });
    }
  }

  void _onJobError(Map<String, dynamic> evt) {
    final id = int.tryParse(evt['id']?.toString() ?? '') ?? 0;
    if (_mkdirJobIds.remove(id)) return;
    _pendingInboxHubNotices.remove(id);
    final err = evt['err']?.toString() ?? '传输中断';
    _cleanupStagedPath(_stagedUploadCleanup.remove(id));
    final dl = _pendingDownloads.remove(id);
    if (dl != null) {
      _cleanupStagedPath(dl.localTempPath);
    }
    if (activeTransfer?.jobId == id) {
      activeTransfer = TransferStatus(
        jobId: id,
        label: activeTransfer!.label,
        error: err,
      );
      _emitTransfer();
    }
    if (_uploadQueue.isNotEmpty) {
      unawaited(_startNextQueuedUpload());
    }
  }

  Future<void> _drainDownloadSaveQueue() async {
    if (_savingDownload) return;
    _savingDownload = true;
    try {
      while (_downloadSaveQueue.isNotEmpty && !_disposed) {
        final dl = _downloadSaveQueue.removeAt(0);
        final saved = await _withSystemUiGuard(
              () => hostChannel.invokeMethod<bool>(
                dl.isDir ? 'exportDownloadedFolder' : 'exportDownloadedFile',
                {
                  'path': dl.localTempPath,
                  'name': dl.fileName,
                },
              ),
            ) ==
            true;
        _cleanupStagedPath(dl.localTempPath);
        if (activeTransfer?.jobId == dl.id || _downloadSaveQueue.isEmpty) {
          activeTransfer = saved
              ? TransferStatus(
                  jobId: dl.id,
                  label: dl.isDir
                      ? '✅ 已将文件夹 ${dl.fileName} 导出至平板'
                      : '✅ 已保存 ${dl.fileName} 到平板',
                  progress: 1.0,
                  done: true,
                )
              : TransferStatus(
                  jobId: dl.id,
                  label: dl.fileName,
                  error: '已取消保存或目录写入未完成',
                );
          _emitTransfer();
        }
      }
    } finally {
      _savingDownload = false;
    }
  }

  /// Synchronously zeroes the FFI native window pointer and unmounts `Texture(textureId)`
  /// from listening UI widgets BEFORE `disposeVideoSurface` destroys the native surface.
  void detachVideoSurfaceFromUi() {
    _nativeWindowPtr = 0;
    final currentTex = videoTextureId;
    if (currentTex != null) {
      _pendingDisposeTextureId ??= currentTex;
      videoTextureId = null;
      if (!_disposed) {
        super.notifyListeners();
      }
    }
  }

  Future<void> _invokeHostCleanup(String method, [Object? arguments]) async {
    try {
      await hostChannel
          .invokeMethod<dynamic>(method, arguments)
          .timeout(const Duration(milliseconds: 400), onTimeout: () => null);
    } catch (_) {}
  }

  Future<void> disconnect() => _disconnectFuture ??= _disconnect();

  Future<void> _disconnect() async {
    if (_disposed) return;
    if (!_headlessFileOnly) {
      releaseAllRemoteInputs();
      await flushPendingInputs().timeout(const Duration(milliseconds: 300), onTimeout: () {});
      connected = false;
      detachVideoSurfaceFromUi();
    }
    _disposed = true;
    if (!_headlessFileOnly) {
      hostChannel.setMethodCallHandler(null);
    }
    _connectWatchdogTimer?.cancel();
    _resumeProbeTimer?.cancel();
    _trailingHoverTimer?.cancel();
    _trailingHoverTimer = null;
    _trailingTouchTimer?.cancel();
    _trailingTouchTimer = null;
    _fpsTimer?.cancel();
    _peerStatusTimer?.cancel();
    _sessionSyncTimer?.cancel();
    _nodeAuthKeepaliveTimer?.cancel();
    _hubPollTimer?.cancel();
    _gateHttpClient.close(force: true);

    for (final p in _stagedUploadCleanup.values) {
      _cleanupStagedPath(p);
    }
    _stagedUploadCleanup.clear();
    _pendingInboxHubNotices.clear();
    for (final q in _uploadQueue) {
      _cleanupStagedPath(q.localPath);
    }
    _uploadQueue.clear();
    for (final dl in _pendingDownloads.values) {
      _cleanupStagedPath(dl.localTempPath);
    }
    _pendingDownloads.clear();

    if (_headlessFileOnly) {
      await _closeFileSession();
      return;
    }

    final texId = _pendingDisposeTextureId ?? videoTextureId;
    _pendingDisposeTextureId = null;
    _nativeWindowPtr = 0;
    videoTextureId = null;

    await Future.wait<void>([
      _closeFileSession(),
      () async {
        final oldSub = _sub;
        _sub = null;
        if (oldSub != null) {
          try {
            await oldSub.cancel().timeout(const Duration(milliseconds: 800), onTimeout: () {});
          } catch (_) {}
        }
        try {
          await bridge.sessionClose(sessionId).timeout(
            const Duration(milliseconds: 1200),
            onTimeout: () {},
          );
        } catch (_) {}
      }(),
      _notifySessionLeaveQuietly(),
    ]);

    if (texId != null) {
      await _invokeHostCleanup('disposeVideoSurface', texId);
    }
    await _invokeHostCleanup('setPointerCapture', false);
    await _invokeHostCleanup('setSessionActive', false);
    await _invokeHostCleanup('setHideSystemPointer', false);
    await _invokeHostCleanup('setHighRefreshRate', false);
    await _invokeHostCleanup('setKeepScreenOn', false);
    await _invokeHostCleanup('setOrientation', 'auto');
    desktopFrame?.dispose();
    desktopFrame = null;
    cursorImage = null;
    _cursorCache.clear();
  }

  @override
  void dispose() {
    unawaited(disconnect());
    canvasRepaint.dispose();
    telemetryNotifier.dispose();
    transferNotifier.dispose();
    hubVersionNotifier.dispose();
    modifiersNotifier.dispose();
    super.dispose();
  }
}

class _PendingMoveSlot {
  Map<String, String> message;
  _PendingMoveSlot(this.message);
}
