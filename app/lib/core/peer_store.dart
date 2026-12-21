import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../bridge/rustdesk_bridge.dart';
import 'hardware_input_mapper.dart';
import 'pairing_parser.dart';

/// Authenticated local vault for encrypting optional Windows lock-screen PIN/passwords at rest on the tablet.
class LocalPinVault {
  static String generateSecretHex() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static List<int> _keystream(String secretHex, String peerId, String nonceHex, int length) {
    final keyBytes = utf8.encode(secretHex);
    final out = <int>[];
    var block = 0;
    while (out.length < length) {
      final mac = Hmac(sha256, keyBytes)
          .convert(utf8.encode('rd-pin-v1|$peerId|$nonceHex|$block'))
          .bytes;
      out.addAll(mac);
      block++;
    }
    return out.sublist(0, length);
  }

  static String _computeTagHex(String secretHex, String peerId, String nonceHex, List<int> cipher) {
    final keyBytes = utf8.encode(secretHex);
    final mac = Hmac(sha256, keyBytes).convert(<int>[
      ...utf8.encode('rd-pin-mac|$peerId|$nonceHex|'),
      ...cipher,
    ]).bytes;
    return mac.take(16).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static String seal({
    required String plainPin,
    required String peerId,
    required String vaultSecretHex,
    String nonceHex = '',
  }) {
    if (plainPin.isEmpty || peerId.isEmpty || vaultSecretHex.isEmpty) return '';
    final effNonce = nonceHex.isNotEmpty
        ? nonceHex
        : List<int>.generate(12, (_) => Random.secure().nextInt(256))
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
    final plainBytes = utf8.encode(plainPin);
    final stream = _keystream(vaultSecretHex, peerId, effNonce, plainBytes.length);
    final cipher = Uint8List(plainBytes.length);
    for (var i = 0; i < plainBytes.length; i++) {
      cipher[i] = plainBytes[i] ^ stream[i];
    }
    final tag = _computeTagHex(vaultSecretHex, peerId, effNonce, cipher);
    return 'v1:$effNonce:${base64Url.encode(cipher)}:$tag';
  }

  static String open({
    required String token,
    required String peerId,
    required String vaultSecretHex,
  }) {
    if (token.isEmpty || peerId.isEmpty || vaultSecretHex.isEmpty) return '';
    final parts = token.split(':');
    if (parts.length != 4 || parts[0] != 'v1') return '';
    final nonceHex = parts[1];
    final b64 = parts[2];
    final tagHex = parts[3];
    List<int> cipher;
    try {
      cipher = base64Url.decode(b64);
    } catch (_) {
      return '';
    }
    final expectedTag = _computeTagHex(vaultSecretHex, peerId, nonceHex, cipher);
    if (expectedTag.length != tagHex.length) return '';
    var diff = 0;
    for (var i = 0; i < expectedTag.length; i++) {
      diff |= expectedTag.codeUnitAt(i) ^ tagHex.codeUnitAt(i);
    }
    if (diff != 0) return '';
    final stream = _keystream(vaultSecretHex, peerId, nonceHex, cipher.length);
    final plain = Uint8List(cipher.length);
    for (var i = 0; i < cipher.length; i++) {
      plain[i] = cipher[i] ^ stream[i];
    }
    try {
      return utf8.decode(plain);
    } catch (_) {
      return '';
    }
  }
}

class SavedComputer {
  final String id;
  final String password;
  final String name;
  final String lanIp;
  final String serverHost;
  final String serverRelay;
  final String serverKey;
  final String unlockToken;
  final int lastConnectedMs;

  const SavedComputer({
    required this.id,
    required this.password,
    required this.name,
    this.lanIp = '',
    this.serverHost = '',
    this.serverRelay = '',
    this.serverKey = '',
    this.unlockToken = '',
    required this.lastConnectedMs,
  });

  String effectiveServerHost(String fallbackHost) =>
      serverHost.trim().isNotEmpty ? serverHost.trim() : fallbackHost.trim();

  SavedComputer copyWith({
    String? password,
    String? name,
    String? lanIp,
    String? serverHost,
    String? serverRelay,
    String? serverKey,
    String? unlockToken,
    int? lastConnectedMs,
  }) {
    return SavedComputer(
      id: id,
      password: password ?? this.password,
      name: name ?? this.name,
      lanIp: lanIp ?? this.lanIp,
      serverHost: serverHost ?? this.serverHost,
      serverRelay: serverRelay ?? this.serverRelay,
      serverKey: serverKey ?? this.serverKey,
      unlockToken: unlockToken ?? this.unlockToken,
      lastConnectedMs: lastConnectedMs ?? this.lastConnectedMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'password': password,
        'name': name,
        if (lanIp.isNotEmpty) 'lanIp': lanIp,
        if (serverHost.isNotEmpty) 'serverHost': serverHost,
        if (serverRelay.isNotEmpty) 'serverRelay': serverRelay,
        if (serverKey.isNotEmpty) 'serverKey': serverKey,
        if (unlockToken.isNotEmpty) 'unlockToken': unlockToken,
        'lastConnectedMs': lastConnectedMs,
      };

  factory SavedComputer.fromJson(Map<String, dynamic> raw) => SavedComputer(
        id: (raw['id']?.toString() ?? '').trim(),
        password: (raw['password']?.toString() ?? '').trim(),
        name: (raw['name']?.toString() ?? '').trim(),
        lanIp: (raw['lanIp']?.toString() ?? '').trim(),
        serverHost: (raw['serverHost']?.toString() ?? '').trim(),
        serverRelay: (raw['serverRelay']?.toString() ?? '').trim(),
        serverKey: (raw['serverKey']?.toString() ?? '').trim(),
        unlockToken: (raw['unlockToken']?.toString() ?? '').trim(),
        lastConnectedMs: (raw['lastConnectedMs'] as num?)?.toInt() ?? 0,
      );
}

class RemoteDeskAppStore extends ChangeNotifier {
  static const _kServerHost = 'rd_server_host';
  static const _kServerRelay = 'rd_server_relay';
  static const _kServerKey = 'rd_server_key';
  static const _kPeersList = 'rd_saved_peers_v1';
  static const _kClientUuid = 'rd_client_uuid';
  static const _kTrackpadSensitivity = 'rd_trackpad_sens';
  static const _kMouseSensitivity = 'rd_mouse_sens_v38';
  static const _kDefaultTouchMode = 'rd_touch_mode';
  static const _kInputMode = 'rd_input_mode_v38';
  static const _kLocalVaultKey = 'rd_local_vault_key_v1';
  static const _kPreferredCodec = 'rd_prefer_codec_v34';
  static const _kTargetFps = 'rd_target_fps';
  static const _kReverseScroll = 'rd_reverse_scroll';
  static const _kKeyboardDockScale = 'rd_kb_dock_scale_v1';
  static const _kKeyboardDockPosX = 'rd_kb_dock_pos_x_v1';
  static const _kKeyboardDockPosY = 'rd_kb_dock_pos_y_v1';
  static const _kClusterHosts = 'rd_cluster_hosts_v40';
  static const _kMobileAccessCode = 'rd_mobile_access_code_v42';
  static const _kMobileAccessLabel = 'rd_mobile_access_label_v42';
  static const _kMobileDeviceModel = 'rd_mobile_device_model_v42';
  static const _kHubSeenTs = 'rd_hub_seen_ts_v1';
  static const _hostChannel = MethodChannel('remotedesk/host');

  SharedPreferences? _prefs;
  RustDeskNativeBridge? _bridge;
  bool _prefsLoaded = false;
  bool _engineReady = false;
  String _clientUid = '';
  String _deviceModelName = 'Android 手机/平板';
  String _mobileAccessCode = '';
  String _mobileAccessLabel = '';
  String _mobileAuthError = '';
  static const _bootstrapHostsEnv = String.fromEnvironment('RD_BOOTSTRAP_HOSTS');
  static List<String> _parseBootstrapHosts(String raw) => raw
      .split(',')
      .map(normalizeServerHost)
      .where((e) => e.isNotEmpty)
      .toSet()
      .toList();

  String _serverHost = '';
  String _serverRelay = '';
  String _serverKey = '';
  List<String> _clusterHosts = _parseBootstrapHosts(_bootstrapHostsEnv);
  double _trackpadSensitivity = 1.35;
  double _mouseSensitivity = 1.0;
  bool _preferDirectTouch = false;
  PointerInputMode _inputMode = PointerInputMode.trackpad;
  String _vaultKeyHex = '';
  String _preferredCodec = 'h264';
  int _targetFps = 60;
  bool _reverseScroll = false;
  double _keyboardDockScale = 1.0;
  double _keyboardDockPosX = 0.5;
  double _keyboardDockPosY = 1.0;
  List<SavedComputer> _computers = [];
  Map<String, double> _hubSeenTs = {};

  bool get prefsLoaded => _prefsLoaded;
  bool get engineReady => _engineReady;
  String get clientUid => _clientUid;
  String get deviceModelName => _deviceModelName;
  String get mobileAccessCode => _mobileAccessCode;
  String get mobileAccessLabel => _mobileAccessLabel;
  String get mobileAuthError => _mobileAuthError;
  bool get isMobileAuthorized => _mobileAccessCode.trim().isNotEmpty;
  String get serverHost => _serverHost;
  String get serverRelay => _serverRelay;
  String get serverKey => _serverKey;
  bool get hasServerConfigured => _serverHost.isNotEmpty && _serverKey.isNotEmpty;
  double get trackpadSensitivity => _trackpadSensitivity;
  double get mouseSensitivity => _mouseSensitivity;
  PointerInputMode get inputMode => _inputMode;
  bool get preferDirectTouch => _inputMode == PointerInputMode.touch;
  String get preferredCodec => _preferredCodec;
  int get targetFps => _targetFps;
  bool get reverseScroll => _reverseScroll;
  double get keyboardDockScale => _keyboardDockScale;
  double get keyboardDockPosX => _keyboardDockPosX;
  double get keyboardDockPosY => _keyboardDockPosY;
  Map<String, double> get hubSeenTs => Map.unmodifiable(_hubSeenTs);
  double getHubSeenTs(String peerId) => _hubSeenTs[peerId.replaceAll(' ', '').trim()] ?? 0.0;
  Future<void> markHubSeen(String peerId, double ts) async {
    final cleanId = peerId.replaceAll(' ', '').trim();
    if (cleanId.isEmpty || ts <= 0 || !ts.isFinite) return;
    if (ts <= (_hubSeenTs[cleanId] ?? 0.0)) return;
    _hubSeenTs[cleanId] = ts;
    try {
      await _prefs?.setString(_kHubSeenTs, jsonEncode(_hubSeenTs));
    } catch (_) {}
  }
  List<SavedComputer> get computers => List.unmodifiable(_computers);
  List<String> get knownClusterHosts {
    final set = <String>{
      if (_serverHost.isNotEmpty) _serverHost,
      ..._clusterHosts,
      for (final c in _computers)
        if (c.serverHost.isNotEmpty) c.serverHost,
    };
    return set.toList();
  }
  RustDeskNativeBridge get bridge => _bridge!;

  static String normalizeServerHost(String raw) {
    var s = raw.trim();
    if (s.toLowerCase().startsWith('http://')) {
      s = s.substring(7);
    } else if (s.toLowerCase().startsWith('https://')) {
      s = s.substring(8);
    }
    for (final sep in const ['/', '?', '#']) {
      final idx = s.indexOf(sep);
      if (idx >= 0) s = s.substring(0, idx);
    }
    final atIdx = s.lastIndexOf('@');
    if (atIdx >= 0) s = s.substring(atIdx + 1);
    return s.trim();
  }

  /// Extracts a clean `host:gatePort` or `[ipv6]:gatePort` authority safe for `Uri.http`.
  static String parseGateAuthority(String rawServer, {int gatePort = 21120}) {
    final cleaned = normalizeServerHost(rawServer);
    if (cleaned.isEmpty) return '';
    if (cleaned.startsWith('[')) {
      final closeBracket = cleaned.indexOf(']');
      if (closeBracket > 1) {
        final v6Host = cleaned.substring(0, closeBracket + 1);
        return '$v6Host:$gatePort';
      }
      return '';
    }
    final firstColon = cleaned.indexOf(':');
    final lastColon = cleaned.lastIndexOf(':');
    if (firstColon >= 0 && firstColon != lastColon) {
      // Unbracketed IPv6 literal (multiple colons)
      return '[$cleaned]:$gatePort';
    }
    final hostOnly = firstColon >= 0 ? cleaned.substring(0, firstColon).trim() : cleaned;
    if (hostOnly.isEmpty) return '';
    return '$hostOnly:$gatePort';
  }

  Future<void> initialize() async {
    _prefs = await SharedPreferences.getInstance();
    _serverHost = normalizeServerHost(_prefs!.getString(_kServerHost) ?? '');
    _serverRelay = normalizeServerHost(_prefs!.getString(_kServerRelay) ?? '');
    _serverKey = _prefs!.getString(_kServerKey) ?? '';
    _trackpadSensitivity = _prefs!.getDouble(_kTrackpadSensitivity) ?? 1.35;
    _mouseSensitivity = (_prefs!.getDouble(_kMouseSensitivity) ?? 1.0).clamp(0.3, 3.0);
    _preferDirectTouch = _prefs!.getBool(_kDefaultTouchMode) ?? false;
    _inputMode = PointerInputMode.fromKey(
      _prefs!.getString(_kInputMode),
      fallbackDirectTouch: _preferDirectTouch,
    );
    _vaultKeyHex = _prefs!.getString(_kLocalVaultKey) ?? '';
    if (_vaultKeyHex.isEmpty) {
      _vaultKeyHex = LocalPinVault.generateSecretHex();
      await _prefs!.setString(_kLocalVaultKey, _vaultKeyHex);
    }
    _preferredCodec = _prefs!.getString(_kPreferredCodec) ?? 'h264';
    _targetFps = (_prefs!.getInt(_kTargetFps) ?? 60).clamp(30, 144);
    _reverseScroll = _prefs!.getBool(_kReverseScroll) ?? false;
    _keyboardDockScale = (_prefs!.getDouble(_kKeyboardDockScale) ?? 1.0).clamp(0.65, 1.5);
    _keyboardDockPosX = (_prefs!.getDouble(_kKeyboardDockPosX) ?? 0.5).clamp(0.0, 1.0);
    _keyboardDockPosY = (_prefs!.getDouble(_kKeyboardDockPosY) ?? 1.0).clamp(0.0, 1.0);
    final savedCluster = _prefs!.getStringList(_kClusterHosts);
    if (savedCluster != null && savedCluster.isNotEmpty) {
      final merged = <String>{..._clusterHosts, ...savedCluster.map(normalizeServerHost)};
      merged.removeWhere((e) => e.isEmpty);
      _clusterHosts = merged.toList();
    }

    final rawPeers = _prefs!.getString(_kPeersList);
    if (rawPeers != null && rawPeers.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawPeers) as List<dynamic>;
        _computers = decoded
            .whereType<Map>()
            .map((m) => SavedComputer.fromJson(Map<String, dynamic>.from(m)))
            .where((c) => c.id.isNotEmpty)
            .toList();
      } catch (_) {}
    }

    final rawHubSeen = _prefs!.getString(_kHubSeenTs);
    if (rawHubSeen != null && rawHubSeen.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawHubSeen);
        if (decoded is Map) {
          _hubSeenTs = {
            for (final e in decoded.entries)
              if (e.key is String && e.value is num && (e.value as num).toDouble().isFinite)
                (e.key as String): (e.value as num).toDouble(),
          };
        }
      } catch (_) {}
    }

    var clientUid = _prefs!.getString(_kClientUuid) ?? '';
    if (clientUid.isEmpty) {
      clientUid = const Uuid().v4().replaceAll('-', '').substring(0, 12);
      await _prefs!.setString(_kClientUuid, clientUid);
    }
    _clientUid = clientUid;
    _mobileAccessCode = (_prefs!.getString(_kMobileAccessCode) ?? '').trim().toUpperCase();
    _mobileAccessLabel = (_prefs!.getString(_kMobileAccessLabel) ?? '').trim();
    _deviceModelName = (_prefs!.getString(_kMobileDeviceModel) ?? '').trim();
    try {
      final mdl = await _hostChannel.invokeMethod<String>('getDeviceModel');
      if (mdl != null && mdl.trim().isNotEmpty) {
        _deviceModelName = mdl.trim();
        await _prefs!.setString(_kMobileDeviceModel, _deviceModelName);
      }
    } catch (_) {}
    if (_deviceModelName.isEmpty) {
      _deviceModelName = Platform.isIOS ? 'iPad / iPhone' : 'Android 手机/平板';
    }
    _prefsLoaded = true;
    notifyListeners();

    if (_mobileAccessCode.isNotEmpty) {
      unawaited(verifyMobileAuthorization());
    }

    try {
      _bridge = RustDeskNativeBridge.open();
      _bridge!.startGlobalEventStream('main').listen((_) {}, onError: (_) {});
      final docDir = await getApplicationDocumentsDirectory();
      final supportDir = await getApplicationSupportDirectory();
      await _bridge!.mainDeviceId(clientUid);
      await _bridge!.mainDeviceName(Platform.isIOS ? 'RemoteDesk-iPad' : 'RemoteDesk-Android');
      await _bridge!.mainSetHomeDir(supportDir.path);
      if (Platform.isIOS) {
        _bridge!.mainGetDataDirIos(docDir.path);
      }
      await _bridge!.mainInit(docDir.path);
      // Explicitly disable incoming controlled-device service so phone is 100% viewer-only
      await _bridge!.mainStopService();
      await syncAllEngineOptions();
      _engineReady = true;
    } catch (e) {
      debugPrint('Native engine init error: $e');
    }
    notifyListeners();
  }

  static Map<String, String> buildEngineOptionEntries({
    required String serverHost,
    required String serverRelay,
    required String serverKey,
    required String preferredCodec,
  }) {
    final host = serverHost.trim();
    final relay = serverRelay.trim();
    final key = serverKey.trim();
    final map = <String, String>{
      'enable-hwcodec': 'Y',
      'enable-abr': 'Y',
      'codec-preference': preferredCodec.trim().isEmpty ? 'h264' : preferredCodec.trim(),
      'stop-service': 'Y',
    };
    if (host.isNotEmpty && key.isNotEmpty) {
      map['custom-rendezvous-server'] = host;
      map['relay-server'] = relay.isEmpty ? host : relay;
      map['key'] = key;
    }
    return map;
  }

  /// Push options one-by-one via `mainSetOption` (matching upstream RustDesk `common.dart`),
  /// NEVER calling `mainSetOptions` which overwrites the entire options table and wipes server keys!
  Future<void> syncAllEngineOptions() async {
    if (_bridge == null) return;
    final entries = buildEngineOptionEntries(
      serverHost: _serverHost,
      serverRelay: _serverRelay,
      serverKey: _serverKey,
      preferredCodec: _preferredCodec,
    );
    for (final e in entries.entries) {
      await _bridge!.mainSetOption(e.key, e.value);
    }
  }

  Future<void> saveServerConfig({
    required String host,
    required String relay,
    required String publicKey,
  }) async {
    _serverHost = normalizeServerHost(host);
    final cleanRelay = normalizeServerHost(relay);
    _serverRelay = cleanRelay.isEmpty ? _serverHost : cleanRelay;
    _serverKey = publicKey.trim();
    await _prefs?.setString(_kServerHost, _serverHost);
    await _prefs?.setString(_kServerRelay, _serverRelay);
    await _prefs?.setString(_kServerKey, _serverKey);
    await syncAllEngineOptions();
    notifyListeners();
  }

  Future<void> registerClusterHosts(Iterable<String> hosts) async {
    var changed = false;
    final current = Set<String>.from(_clusterHosts);
    for (final raw in hosts) {
      final h = normalizeServerHost(raw);
      if (h.isNotEmpty && current.add(h)) {
        changed = true;
      }
    }
    if (changed) {
      _clusterHosts = current.toList();
      await _prefs?.setStringList(_kClusterHosts, _clusterHosts);
      notifyListeners();
    }
  }

  /// Switches the active FFI rendezvous/relay server & Ed25519 key to match [peer]'s cloud node
  /// (Shanghai / Hangzhou / Beijing 200M cluster) before opening remote control or file transfer.
  Future<void> activateServerForPeer(SavedComputer peer) async {
    final targetHost = normalizeServerHost(peer.serverHost);
    final targetKey = peer.serverKey.trim();
    if (targetHost.isNotEmpty && targetKey.isNotEmpty) {
      final targetRelay = normalizeServerHost(
        peer.serverRelay.isNotEmpty ? peer.serverRelay : targetHost,
      );
      if (targetHost != _serverHost || targetKey != _serverKey || targetRelay != _serverRelay) {
        await saveServerConfig(
          host: targetHost,
          relay: targetRelay,
          publicKey: targetKey,
        );
        return;
      }
    }
    await syncAllEngineOptions();
  }

  Future<SavedComputer?> applyPairingProfile(PairingProfile profile) async {
    if (profile.hasServerConfig) {
      await saveServerConfig(
        host: profile.host,
        relay: profile.relay,
        publicKey: profile.publicKey,
      );
      await registerClusterHosts([profile.host]);
    }
    if (profile.hasPeerCredentials) {
      return await upsertComputer(
        id: profile.peerId,
        password: profile.password,
        name: profile.peerName.isEmpty ? '我的电脑 (${profile.peerId})' : profile.peerName,
        lanIp: profile.lanIp,
        serverHost: profile.host,
        serverRelay: profile.relay,
        serverKey: profile.publicKey,
      );
    }
    return null;
  }

  Future<SavedComputer> upsertComputer({
    required String id,
    required String password,
    String? name,
    String? lanIp,
    String? serverHost,
    String? serverRelay,
    String? serverKey,
  }) async {
    final cleanId = id.replaceAll(' ', '').trim();
    final idx = _computers.indexWhere((c) => c.id == cleanId);
    final now = DateTime.now().millisecondsSinceEpoch;
    final normHost = serverHost != null ? normalizeServerHost(serverHost) : '';
    final normRelay = serverRelay != null ? normalizeServerHost(serverRelay) : '';
    final normKey = serverKey?.trim() ?? '';
    late final SavedComputer updated;
    if (idx >= 0) {
      final prev = _computers[idx];
      updated = prev.copyWith(
        password: password.isNotEmpty ? password : prev.password,
        name: (name != null && name.trim().isNotEmpty) ? name.trim() : prev.name,
        lanIp: (lanIp != null && lanIp.trim().isNotEmpty) ? lanIp.trim() : prev.lanIp,
        serverHost: normHost.isNotEmpty ? normHost : prev.serverHost,
        serverRelay: normRelay.isNotEmpty ? normRelay : prev.serverRelay,
        serverKey: normKey.isNotEmpty ? normKey : prev.serverKey,
        lastConnectedMs: now,
      );
      _computers.removeAt(idx);
      _computers.insert(0, updated);
    } else {
      updated = SavedComputer(
        id: cleanId,
        password: password,
        name: (name != null && name.trim().isNotEmpty) ? name.trim() : '我的电脑 ($cleanId)',
        lanIp: lanIp?.trim() ?? '',
        serverHost: normHost.isNotEmpty ? normHost : _serverHost,
        serverRelay: normRelay.isNotEmpty ? normRelay : _serverRelay,
        serverKey: normKey.isNotEmpty ? normKey : _serverKey,
        lastConnectedMs: now,
      );
      _computers.insert(0, updated);
    }
    await _persistPeers();
    notifyListeners();
    return updated;
  }

  Future<void> removeComputer(String id) async {
    _computers.removeWhere((c) => c.id == id);
    await _persistPeers();
    notifyListeners();
  }

  Future<void> setTrackpadSensitivity(double value) async {
    _trackpadSensitivity = value.clamp(0.5, 3.0);
    await _prefs?.setDouble(_kTrackpadSensitivity, _trackpadSensitivity);
    notifyListeners();
  }

  Future<void> setMouseSensitivity(double value) async {
    _mouseSensitivity = value.clamp(0.3, 3.0);
    await _prefs?.setDouble(_kMouseSensitivity, _mouseSensitivity);
    notifyListeners();
  }

  Future<void> setInputMode(PointerInputMode mode) async {
    _inputMode = mode;
    _preferDirectTouch = mode == PointerInputMode.touch;
    await _prefs?.setString(_kInputMode, mode.key);
    await _prefs?.setBool(_kDefaultTouchMode, _preferDirectTouch);
    notifyListeners();
  }

  Future<void> setPreferDirectTouch(bool directTouch) async {
    await setInputMode(directTouch ? PointerInputMode.touch : PointerInputMode.trackpad);
  }

  bool hasComputerUnlockPin(String peerId) => getComputerUnlockPin(peerId).isNotEmpty;

  String getComputerUnlockPin(String peerId) {
    final cleanId = peerId.replaceAll(' ', '').trim();
    if (_vaultKeyHex.isEmpty) return '';
    for (final c in _computers) {
      if (c.id == cleanId && c.unlockToken.isNotEmpty) {
        return LocalPinVault.open(
          token: c.unlockToken,
          peerId: cleanId,
          vaultSecretHex: _vaultKeyHex,
        );
      }
    }
    return '';
  }

  Future<void> saveComputerUnlockPin(String peerId, String plainPin) async {
    final cleanId = peerId.replaceAll(' ', '').trim();
    if (cleanId.isEmpty) return;
    if (_vaultKeyHex.isEmpty) {
      _vaultKeyHex = LocalPinVault.generateSecretHex();
      await _prefs?.setString(_kLocalVaultKey, _vaultKeyHex);
    }
    final sealed = plainPin.isEmpty
        ? ''
        : LocalPinVault.seal(
            plainPin: plainPin,
            peerId: cleanId,
            vaultSecretHex: _vaultKeyHex,
          );
    final idx = _computers.indexWhere((c) => c.id == cleanId);
    if (idx >= 0) {
      _computers[idx] = _computers[idx].copyWith(unlockToken: sealed);
      await _persistPeers();
      notifyListeners();
    }
  }

  Future<void> setPreferredCodec(String codec) async {
    const allowed = {'auto', 'h265', 'h264', 'vp9', 'av1'};
    final normalized = allowed.contains(codec) ? codec : 'auto';
    _preferredCodec = normalized;
    await _prefs?.setString(_kPreferredCodec, normalized);
    await syncAllEngineOptions();
    notifyListeners();
  }

  Future<void> setTargetFps(int fps) async {
    _targetFps = fps.clamp(30, 144);
    await _prefs?.setInt(_kTargetFps, _targetFps);
    notifyListeners();
  }

  Future<void> setReverseScroll(bool reverse) async {
    _reverseScroll = reverse;
    await _prefs?.setBool(_kReverseScroll, reverse);
    notifyListeners();
  }

  Future<void> setKeyboardDockLayout({
    required double scale,
    required double posX,
    required double posY,
  }) async {
    _keyboardDockScale = scale.clamp(0.65, 1.5);
    _keyboardDockPosX = posX.clamp(0.0, 1.0);
    _keyboardDockPosY = posY.clamp(0.0, 1.0);
    await _prefs?.setDouble(_kKeyboardDockScale, _keyboardDockScale);
    await _prefs?.setDouble(_kKeyboardDockPosX, _keyboardDockPosX);
    await _prefs?.setDouble(_kKeyboardDockPosY, _keyboardDockPosY);
  }

  Future<void> _persistPeers() async {
    await _prefs?.setString(
      _kPeersList,
      jsonEncode(_computers.map((e) => e.toJson()).toList()),
    );
  }

  /// Marks the local mobile access code as revoked by the Owner and immediately locks the app
  /// while keeping all saved computer pairings intact in SharedPreferences.
  Future<void> markMobileAccessRevoked(String reason) async {
    _mobileAccessCode = '';
    _mobileAccessLabel = '';
    _mobileAuthError = reason.trim().isNotEmpty
        ? reason.trim()
        : '该手机/平板授权码已被机主收回或停用，请重新输入有效授权码';
    await _prefs?.remove(_kMobileAccessCode);
    await _prefs?.remove(_kMobileAccessLabel);
    notifyListeners();
  }

  Future<({bool ok, String error, String latestVersion, String apkUrl, String apkSha256})>
      _callMobileAuthEndpoint({
    required String host,
    required String path,
    required String code,
    required String appVer,
    Duration timeout = const Duration(milliseconds: 2500),
  }) async {
    final authority = parseGateAuthority(host);
    if (authority.isEmpty) {
      return (ok: false, error: '无效服务器地址', latestVersion: '', apkUrl: '', apkSha256: '');
    }
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final uri = Uri.http(authority, path);
      final req = await client.postUrl(uri).timeout(timeout);
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'access_code': code,
        'mobile_uid': _clientUid,
        'device_name': _deviceModelName,
        'client_ver': appVer,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200 && resp.statusCode != 403) {
        await resp.drain<void>().timeout(timeout);
        return (
          ok: false,
          error: '授权服务响应异常 (${resp.statusCode})',
          latestVersion: '',
          apkUrl: '',
          apkSha256: '',
        );
      }
      final body = await utf8.decoder.bind(resp).join().timeout(timeout);
      Object? parsed;
      try {
        parsed = jsonDecode(body);
      } catch (_) {
        parsed = null;
      }
      if (resp.statusCode == 200 && parsed is Map && parsed['ok'] == true) {
        final lbl = parsed['label']?.toString().trim() ?? '';
        if (lbl.isNotEmpty) {
          _mobileAccessLabel = lbl;
          unawaited(_prefs?.setString(_kMobileAccessLabel, lbl));
        }
        final nodes = parsed['cluster_nodes'];
        if (nodes is List) {
          final hosts = nodes
              .whereType<Map>()
              .map((n) => n['server_host']?.toString() ?? '')
              .where((h) => h.isNotEmpty);
          unawaited(registerClusterHosts(hosts));
        }
        return (
          ok: true,
          error: '',
          latestVersion: parsed['latest_version']?.toString() ?? '',
          apkUrl: parsed['apk_download_url']?.toString() ?? '',
          apkSha256: parsed['apk_sha256']?.toString() ?? '',
        );
      }
      final errMsg = (parsed is Map ? parsed['error']?.toString() : null) ??
          '授权校验未通过 (${resp.statusCode})';
      if (resp.statusCode == 403) {
        return (
          ok: false,
          error: 'REVOKED:$errMsg',
          latestVersion: '',
          apkUrl: '',
          apkSha256: '',
        );
      }
      return (ok: false, error: errMsg, latestVersion: '', apkUrl: '', apkSha256: '');
    } catch (e) {
      return (ok: false, error: 'NET:$e', latestVersion: '', apkUrl: '', apkSha256: '');
    } finally {
      client.close(force: true);
    }
  }

  /// Activates a new `RDM-XXXX-XXXX` mobile access code across the multi-cloud cluster.
  Future<({bool ok, String error})> activateMobileAccessCode(
    String rawCode, {
    String appVer = '5.0.2',
  }) async {
    final clean = rawCode.trim().toUpperCase();
    if (clean.isEmpty) {
      return (ok: false, error: '请输入机主发放的 RDM- 开头手机专属授权码');
    }
    final hosts = knownClusterHosts;
    String lastErr = '无法连接云服务器验证授权码，请检查网络或关闭 VPN';
    for (final h in hosts) {
      final res = await _callMobileAuthEndpoint(
        host: h,
        path: '/api/mobile/activate',
        code: clean,
        appVer: appVer,
        timeout: const Duration(seconds: 3),
      );
      if (res.ok) {
        _mobileAccessCode = clean;
        _mobileAuthError = '';
        await _prefs?.setString(_kMobileAccessCode, clean);
        await _prefs?.setString(_kMobileAccessLabel, _mobileAccessLabel);
        notifyListeners();
        // Pre-whitelist this phone's IP on all other cluster servers in background
        for (final other in knownClusterHosts.where((x) => x != h)) {
          unawaited(_callMobileAuthEndpoint(
            host: other,
            path: '/api/mobile/heartbeat',
            code: clean,
            appVer: appVer,
          ));
        }
        return (ok: true, error: '');
      }
      if (res.error.startsWith('REVOKED:')) {
        final msg = res.error.substring('REVOKED:'.length);
        _mobileAuthError = msg;
        notifyListeners();
        return (ok: false, error: msg);
      }
      if (!res.error.startsWith('NET:')) {
        lastErr = res.error;
      }
    }
    return (ok: false, error: lastErr);
  }

  /// Periodically verifies that the current mobile access code has not been disabled/unbound/deleted,
  /// and refreshes the phone's IP in the cloud Linux kernel `nftables` whitelist across nodes in parallel.
  Future<bool> verifyMobileAuthorization({
    String appVer = '5.0.2',
  }) async {
    final code = _mobileAccessCode.trim().toUpperCase();
    if (code.isEmpty) return false;
    final hosts = knownClusterHosts;
    if (hosts.isEmpty) return true;
    final results = await Future.wait(
      hosts.map((h) => _callMobileAuthEndpoint(
            host: h,
            path: '/api/mobile/heartbeat',
            code: code,
            appVer: appVer,
          )),
    );
    for (final res in results) {
      if (res.error.startsWith('REVOKED:')) {
        await markMobileAccessRevoked(res.error.substring('REVOKED:'.length));
        return false;
      }
    }
    if (results.any((res) => res.ok)) {
      return true;
    }
    // Network temporarily unreachable: keep cached code until next online check
    return true;
  }

  Future<({bool ok, String error})> authorizeRemoteNode(
    String host, {
    required String appVer,
  }) async {
    final code = _mobileAccessCode.trim().toUpperCase();
    if (code.isEmpty) return (ok: false, error: '请先完成手机授权');
    final result = await _callMobileAuthEndpoint(
      host: host,
      path: '/api/mobile/heartbeat',
      code: code,
      appVer: appVer,
    );
    final error = result.error;
    if (error.startsWith('REVOKED:')) {
      return (ok: false, error: error.substring('REVOKED:'.length));
    }
    return (ok: result.ok, error: error.startsWith('NET:') ? '无法连接目标节点的授权服务，请重试' : error);
  }
}
