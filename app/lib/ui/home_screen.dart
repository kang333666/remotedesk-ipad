import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../core/pairing_parser.dart';
import '../core/peer_store.dart';
import '../session/remote_session_controller.dart';
import 'file_transfer_sheet.dart';
import 'glass_widgets.dart';
import 'remote_session_screen.dart';

class _PeerLiveStatus {
  final bool online;
  final bool inSession;
  final bool screenLocked;
  final bool displayOff;
  final bool lidClosed;
  final double hubLatestTs;
  final String latestVersion;
  final String activeServerHost;

  const _PeerLiveStatus({
    required this.online,
    required this.inSession,
    required this.screenLocked,
    this.displayOff = false,
    this.lidClosed = false,
    this.hubLatestTs = 0.0,
    this.latestVersion = '',
    this.activeServerHost = '',
  });
}

class HomeScreen extends StatefulWidget {
  final RemoteDeskAppStore store;

  const HomeScreen({super.key, required this.store});

  /// Upgrades an empty or GitHub IPA URL into a 200M domestic direct cloud node IPA URL
  /// (`http://{host}:{port}/download/RemoteDesk.ipa?t={tok}`) whenever the node provides
  /// a verified domestic `apkUrl` download token.
  static String deriveDomesticIpaUrl({
    required String apkUrl,
    required String ipaUrl,
  }) {
    final cleanIpa = ipaUrl.trim();
    if (_HomeScreenState._isDomesticDirectUrl(cleanIpa)) {
      return cleanIpa;
    }
    final cleanApk = apkUrl.trim();
    if (_HomeScreenState._isDomesticDirectUrl(cleanApk)) {
      final parsed = Uri.tryParse(cleanApk);
      final token = parsed?.queryParameters['t']?.trim() ?? '';
      if (parsed != null &&
          parsed.hasAuthority &&
          parsed.path.toLowerCase().endsWith('.apk') &&
          RegExp(r'^[a-fA-F0-9]{16,64}$').hasMatch(token)) {
        return parsed
            .replace(
              path: '/download/RemoteDesk.ipa',
              queryParameters: {'t': token},
            )
            .toString();
      }
    }
    return cleanIpa;
  }

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final _manualIdCtl = TextEditingController();
  final _manualPwCtl = TextEditingController();
  final _manualNameCtl = TextEditingController();
  final _mobileCodeCtl = TextEditingController();
  bool _activatingMobileCode = false;
  String _localMobileAuthErr = '';
  int _authPollTick = 0;
  bool _showManualExpand = false;
  bool _appResumed = true;
  bool _isPolling = false;
  Timer? _statusPollTimer;
  Timer? _postRotateRepaintTimer;
  late final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(milliseconds: 700)
    ..idleTimeout = const Duration(seconds: 6);
  final Map<String, _PeerLiveStatus> _peerStatuses = {};
  double _getHubSeenTs(String peerId) => store.getHubSeenTs(peerId);
  void _setHubSeenTs(String peerId, double ts) {
    unawaited(store.markHubSeen(peerId, ts));
  }
  Size _lastMetricsSize = Size.zero;
  bool _manualPwVisible = false;
  final ValueNotifier<({double progress, String text})> _otaProgressNotifier =
      ValueNotifier<({double progress, String text})>((progress: 0.0, text: ''));
  String _remoteLatestVer = '';
  String _remoteLatestApkUrl = '';
  List<String> _remoteLatestApkMirrors = const [];
  String _remoteLatestApkSha = '';
  String _remoteLatestIpaUrl = '';
  List<String> _remoteLatestIpaMirrors = const [];
  String _remoteLatestIpaSha = '';
  DateTime? _lastReleaseCheck;
  static const _releaseRoot = 'https://github.com/kang333666/remotedesk-ipad/releases';
  bool _otaDownloading = false;
  bool _otaCancelRequested = false;
  bool _launchingSession = false;
  bool _openingHub = false;
  HttpClient? _activeOtaClient;
  bool _versionLoadedOnce = false;

  RemoteDeskAppStore get store => widget.store;

  void _startStatusPollTimer() {
    _statusPollTimer?.cancel();
    _statusPollTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (mounted && _appResumed && (ModalRoute.of(context)?.isCurrent ?? true)) {
        unawaited(_refreshAllPeerStatuses());
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initVersionAndStatuses());
    _startStatusPollTimer();
  }

  Future<void> _initVersionAndStatuses() async {
    if (!_versionLoadedOnce) {
      await RemoteSessionController.refreshInstalledAppVersion();
      _versionLoadedOnce = true;
    }
    var waited = 0;
    while (!store.prefsLoaded && waited < 40 && mounted) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      waited++;
    }
    if (store.isMobileAuthorized) {
      unawaited(store.verifyMobileAuthorization(
        appVer: RemoteSessionController.installedAppVersion,
      ));
    }
    unawaited(_checkPublicRelease());
    if (mounted) {
      setState(() {
        if (_remoteLatestVer.isNotEmpty &&
            !RemoteSessionController.isNewerVersion(_remoteLatestVer)) {
          _remoteLatestVer = '';
        }
      });
      await _refreshAllPeerStatuses();
    }
  }

  Future<(String, Map)> _readPublicRelease() async {
    const timeout = Duration(seconds: 8);
    final client = HttpClient()..connectionTimeout = timeout;
    Future<Map> readJson(String url) async {
      final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
      final response = await request.close().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>().timeout(timeout);
        throw const FormatException('正式发布暂不可用');
      }
      final decoded = jsonDecode(await utf8.decoder.bind(response).join().timeout(timeout));
      if (decoded is! Map) throw const FormatException('发布清单无效');
      return decoded;
    }

    (String, Map) checkedRelease(Object? version, Object? files) {
      if (version is! String || !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(version) || files is! Map ||
          ['RemoteDesk-Setup.exe', 'RemoteDesk.apk', 'RemoteDesk.ipa'].any((name) =>
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(files[name]?.toString() ?? ''))) {
        throw const FormatException('发布清单无效');
      }
      return (version, files);
    }

    try {
      try {
        final manifest = await readJson('$_releaseRoot/latest/download/release.json');
        return checkedRelease(manifest['version'], manifest['files']);
      } on Exception {
        final release = await readJson('https://api.github.com/repos/kang333666/remotedesk-ipad/releases/latest');
        final tag = release['tag_name'];
        final assets = release['assets'];
        if (release['draft'] != false || release['prerelease'] != false ||
            tag is! String || !tag.startsWith('v') || assets is! List) {
          throw const FormatException('正式发布暂不可用');
        }
        final files = <String, String>{};
        for (final asset in assets.whereType<Map>()) {
          final name = asset['name'];
          final digest = asset['digest'];
          if (asset['state'] == 'uploaded' && name is String && digest is String && digest.startsWith('sha256:')) {
            files[name] = digest.substring(7);
          }
        }
        return checkedRelease(tag.substring(1), files);
      }
    } finally {
      client.close(force: true);
    }
  }

  static bool _isDomesticDirectUrl(String url) {
    final parsed = Uri.tryParse(url.trim());
    if (parsed == null) return false;
    final scheme = parsed.scheme.toLowerCase();
    final host = parsed.host.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') || host.isEmpty) return false;
    return !(host == 'github.com' ||
        host.endsWith('.github.com') ||
        host == 'githubusercontent.com' ||
        host.endsWith('.githubusercontent.com'));
  }

  Future<({
    String version,
    String apkUrl,
    List<String> apkUrls,
    String apkSha,
    String ipaUrl,
    List<String> ipaUrls,
    String ipaSha,
  })?> _readDomesticGateRelease() async {
    final hosts = store.knownClusterHosts;
    if (hosts.isEmpty) return null;
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1800);
    try {
      final candidates = await Future.wait(hosts.map((rawHost) async {
        final authority = RemoteDeskAppStore.parseGateAuthority(rawHost);
        if (authority.isEmpty) return null;
        final sw = Stopwatch()..start();
        try {
          final req = await client
              .getUrl(Uri.http(authority, '/api/public/apk-ota'))
              .timeout(const Duration(milliseconds: 1800));
          final resp = await req.close().timeout(const Duration(milliseconds: 1800));
          if (resp.statusCode != HttpStatus.ok) {
            await resp.drain<void>().timeout(const Duration(milliseconds: 800));
            return null;
          }
          final map = jsonDecode(
            await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1200)),
          );
          sw.stop();
          if (map is! Map || map['ok'] != true) return null;
          final ver = map['latest_version']?.toString().trim() ?? '';
          final apkUrl = map['apk_download_url']?.toString().trim() ?? '';
          final apkSha = map['apk_sha256']?.toString().trim().toLowerCase() ?? '';
          final rawIpaUrl = map['ipa_download_url']?.toString().trim() ?? '';
          final ipaUrl = HomeScreen.deriveDomesticIpaUrl(apkUrl: apkUrl, ipaUrl: rawIpaUrl);
          final ipaSha = map['ipa_sha256']?.toString().trim().toLowerCase() ?? '';
          if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(ver)) return null;
          if (Platform.isAndroid &&
              (apkUrl.isEmpty || !RegExp(r'^[a-f0-9]{64}$').hasMatch(apkSha))) {
            return null;
          }
          if (Platform.isIOS &&
              (ipaUrl.isEmpty || !RegExp(r'^[a-f0-9]{64}$').hasMatch(ipaSha))) {
            return null;
          }
          return (
            version: ver,
            apkUrl: apkUrl,
            apkSha: apkSha,
            ipaUrl: ipaUrl,
            ipaSha: ipaSha,
            rttMs: sw.elapsedMilliseconds,
            domesticApk: _isDomesticDirectUrl(apkUrl),
            domesticIpa: _isDomesticDirectUrl(ipaUrl),
          );
        } catch (_) {
          return null;
        }
      }));

      final valid = candidates.whereType<({
        String version,
        String apkUrl,
        String apkSha,
        String ipaUrl,
        String ipaSha,
        int rttMs,
        bool domesticApk,
        bool domesticIpa,
      })>().toList();
      if (valid.isEmpty) return null;

      var topVer = valid.first.version;
      for (final c in valid.skip(1)) {
        if (RemoteSessionController.isNewerVersion(c.version, topVer)) {
          topVer = c.version;
        }
      }
      final sameTop = valid.where((c) => c.version == topVer).toList()
        ..sort((a, b) {
          if (Platform.isIOS) {
            if (a.domesticIpa != b.domesticIpa) return a.domesticIpa ? -1 : 1;
          } else {
            if (a.domesticApk != b.domesticApk) return a.domesticApk ? -1 : 1;
          }
          if (a.domesticIpa != b.domesticIpa) return a.domesticIpa ? -1 : 1;
          return a.rttMs.compareTo(b.rttMs);
        });

      final best = sameTop.first;
      final apkMirrors = <String>[];
      final ipaMirrors = <String>[];
      for (final c in sameTop) {
        if (c.apkSha == best.apkSha && c.apkUrl.isNotEmpty && !apkMirrors.contains(c.apkUrl)) {
          apkMirrors.add(c.apkUrl);
        }
        if (c.ipaSha == best.ipaSha && c.ipaUrl.isNotEmpty && !ipaMirrors.contains(c.ipaUrl)) {
          ipaMirrors.add(c.ipaUrl);
        }
      }
      final bestIpa = ipaMirrors.isNotEmpty ? ipaMirrors.first : best.ipaUrl;
      return (
        version: best.version,
        apkUrl: best.apkUrl,
        apkUrls: apkMirrors,
        apkSha: best.apkSha,
        ipaUrl: bestIpa,
        ipaUrls: ipaMirrors,
        ipaSha: best.ipaSha,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<({
    String version,
    String apkUrl,
    List<String> apkUrls,
    String apkSha,
    String ipaUrl,
    List<String> ipaUrls,
    String ipaSha,
  })> _resolveBestMobileRelease() async {
    final gateRel = await _readDomesticGateRelease();
    if (gateRel != null && RemoteSessionController.isNewerVersion(gateRel.version)) {
      final ghApkFallback = '$_releaseRoot/download/v${gateRel.version}/RemoteDesk.apk';
      final ghIpaFallback = '$_releaseRoot/download/v${gateRel.version}/RemoteDesk.ipa';
      final mergedApkUrls = <String>[
        ...gateRel.apkUrls,
        if (!gateRel.apkUrls.contains(ghApkFallback)) ghApkFallback,
      ];
      final mergedIpaUrls = <String>[
        ...gateRel.ipaUrls,
        if (!gateRel.ipaUrls.contains(ghIpaFallback)) ghIpaFallback,
      ];
      return (
        version: gateRel.version,
        apkUrl: gateRel.apkUrl,
        apkUrls: mergedApkUrls,
        apkSha: gateRel.apkSha,
        ipaUrl: mergedIpaUrls.first,
        ipaUrls: mergedIpaUrls,
        ipaSha: gateRel.ipaSha,
      );
    }
    final (pubVer, files) = await _readPublicRelease();
    final ghApkUrl = '$_releaseRoot/download/v$pubVer/RemoteDesk.apk';
    final ghIpaUrl = '$_releaseRoot/download/v$pubVer/RemoteDesk.ipa';
    return (
      version: pubVer,
      apkUrl: ghApkUrl,
      apkUrls: [ghApkUrl],
      apkSha: (files['RemoteDesk.apk']?.toString() ?? '').toLowerCase(),
      ipaUrl: ghIpaUrl,
      ipaUrls: [ghIpaUrl],
      ipaSha: (files['RemoteDesk.ipa']?.toString() ?? '').toLowerCase(),
    );
  }

  Future<void> _checkPublicRelease() async {
    final now = DateTime.now();
    if (_lastReleaseCheck != null &&
        now.difference(_lastReleaseCheck!) < const Duration(minutes: 2)) return;
    _lastReleaseCheck = now;
    try {
      final resolved = await _resolveBestMobileRelease();
      final isNewer = RemoteSessionController.isNewerVersion(resolved.version);
      final next = isNewer ? resolved.version : '';
      if (mounted) {
        setState(() {
          _remoteLatestVer = next;
          _remoteLatestApkUrl = isNewer ? resolved.apkUrl : '';
          _remoteLatestApkMirrors = isNewer ? resolved.apkUrls : const [];
          _remoteLatestApkSha = isNewer ? resolved.apkSha : '';
          _remoteLatestIpaUrl = isNewer ? resolved.ipaUrl : '';
          _remoteLatestIpaMirrors = isNewer ? resolved.ipaUrls : const [];
          _remoteLatestIpaSha = isNewer ? resolved.ipaSha : '';
        });
      }
    } catch (_) {}
  }

  void _scheduleForcedHomeRepaint() {
    if (!mounted) return;
    SchedulerBinding.instance.ensureVisualUpdate();
    SchedulerBinding.instance.scheduleForcedFrame();
    _postRotateRepaintTimer?.cancel();
    _postRotateRepaintTimer = Timer(const Duration(milliseconds: 140), () {
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent ?? true) {
        setState(() {});
        SchedulerBinding.instance.scheduleForcedFrame();
      }
    });
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    final nextSize = view?.physicalSize ?? Size.zero;
    if (nextSize == _lastMetricsSize) {
      // Ignore keyboard inset-only animation frames to prevent full HomeScreen jank.
      return;
    }
    _lastMetricsSize = nextSize;
    _scheduleForcedHomeRepaint();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (!_appResumed) {
      _statusPollTimer?.cancel();
      _statusPollTimer = null;
      return;
    }
    _startStatusPollTimer();
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
      _scheduleForcedHomeRepaint();
      unawaited(_initVersionAndStatuses());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _otaCancelRequested = true;
    _activeOtaClient?.close(force: true);
    _activeOtaClient = null;
    _otaProgressNotifier.dispose();
    _statusPollTimer?.cancel();
    _postRotateRepaintTimer?.cancel();
    _httpClient.close(force: true);
    _manualIdCtl.dispose();
    _manualPwCtl.dispose();
    _manualNameCtl.dispose();
    _mobileCodeCtl.dispose();
    super.dispose();
  }

  Future<_PeerLiveStatus?> _fetchSinglePeerStatusOnHost(
    String peerId,
    String targetServerHost, {
    Duration timeout = const Duration(milliseconds: 800),
  }) async {
    final authority = RemoteDeskAppStore.parseGateAuthority(targetServerHost);
    if (authority.isEmpty || peerId.isEmpty) return null;
    try {
      final uri = Uri.http(
        authority,
        '/api/public/peer-status',
        {'peer_id': peerId},
      );
      final req = await _httpClient.getUrl(uri).timeout(timeout);
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        await resp.drain<void>().timeout(timeout);
        return null;
      }
      final body = await utf8.decoder.bind(resp).join().timeout(timeout);
      final map = jsonDecode(body);
      if (map is Map && map['ok'] == true && map['found'] == true) {
        return _PeerLiveStatus(
          online: map['online'] == true,
          inSession: map['in_session'] == true,
          screenLocked: map['screen_locked'] == true,
          displayOff: map['display_off'] == true,
          lidClosed: map['lid_closed'] == true,
          hubLatestTs: (map['hub_latest_ts'] as num?)?.toDouble() ?? 0.0,
          latestVersion: map['latest_version']?.toString() ?? '',
          activeServerHost: targetServerHost,
        );
      }
    } catch (_) {}
    return null;
  }

  Future<SavedComputer?> _migratePeerNode(SavedComputer peer, String newHost) async {
    if (peer.password.trim().isEmpty) return null;
    final authority = RemoteDeskAppStore.parseGateAuthority(newHost);
    if (authority.isEmpty) return null;
    final cleanId = peer.id.replaceAll(RegExp(r'[^0-9]'), '');
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final proof = RemoteSessionController.computePeerHubProof(
      peerId: cleanId,
      password: peer.password,
      tsSec: ts,
    );
    final proofV2 = RemoteSessionController.computePeerHubProofV2(
      peerId: cleanId,
      password: peer.password,
      actionScope: 'hub_list',
      tsSec: ts,
    );
    try {
      final uri = Uri.http(authority, '/api/public/peer-hub/list');
      final req = await _httpClient.postUrl(uri).timeout(const Duration(milliseconds: 1500));
      req.headers.contentType = ContentType.json;
      final raw = utf8.encode(jsonEncode({
        'peer_id': cleanId,
        'ts': ts,
        'proof': proof,
        'proof_v2': proofV2,
        'since_ts': 0,
        'mobile_code': store.mobileAccessCode,
        'mobile_uid': store.clientUid,
      }));
      req.contentLength = raw.length;
      req.add(raw);
      final resp = await req.close().timeout(const Duration(milliseconds: 1500));
      if (resp.statusCode != 200) {
        await resp.drain<void>().timeout(const Duration(milliseconds: 800));
        return null;
      }
      final body = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 1200));
      final parsed = jsonDecode(body);
      if (parsed is Map && parsed['ok'] == true) {
          final pubKey = parsed['public_key']?.toString().trim() ?? '';
          final nodes = parsed['cluster_nodes'];
          if (nodes is List) {
            final hosts = nodes
                .whereType<Map>()
                .map((n) => n['server_host']?.toString() ?? '')
                .where((h) => h.isNotEmpty);
            unawaited(store.registerClusterHosts(hosts));
          }
          if (pubKey.isNotEmpty) {
            return await store.upsertComputer(
              id: peer.id,
              password: peer.password,
              name: peer.name,
              serverHost: newHost,
              serverRelay: newHost,
              serverKey: pubKey,
            );
          }
      }
    } catch (_) {}
    return null;
  }

  Future<_PeerLiveStatus?> _fetchSinglePeerStatus(
    SavedComputer peer, {
    Duration timeout = const Duration(milliseconds: 800),
    String failedHost = '',
  }) async {
    final primaryHost = peer.effectiveServerHost(store.serverHost);
    final failedAuthority = RemoteDeskAppStore.parseGateAuthority(failedHost);
    final primaryRes = RemoteDeskAppStore.parseGateAuthority(primaryHost) == failedAuthority
        ? null
        : await _fetchSinglePeerStatusOnHost(peer.id, primaryHost, timeout: timeout);
    if (primaryRes != null && primaryRes.online) {
      return primaryRes;
    }
    // Multi-Cloud Auto-Discovery (Shanghai / Hangzhou / Beijing 200M):
    // If computer migrated to another cluster server, discover it automatically without re-scanning QR!
    final fallbacks = await Future.wait(store.knownClusterHosts
        .where((h) => h != primaryHost && RemoteDeskAppStore.parseGateAuthority(h) != failedAuthority)
        .map((h) => _fetchSinglePeerStatusOnHost(peer.id, h, timeout: timeout)));
    final primaryVer = primaryRes?.latestVersion ?? '';
    for (final altRes in fallbacks) {
      if (altRes != null && altRes.online) {
        if (altRes.latestVersion.isEmpty && primaryVer.isNotEmpty) {
          return _PeerLiveStatus(
            online: altRes.online,
            inSession: altRes.inSession,
            screenLocked: altRes.screenLocked,
            displayOff: altRes.displayOff,
            lidClosed: altRes.lidClosed,
            hubLatestTs: altRes.hubLatestTs,
            latestVersion: primaryVer,
            activeServerHost: altRes.activeServerHost,
          );
        }
        return altRes;
      }
    }
    return primaryRes;
  }

  Future<SavedComputer?> _preparePeerRoute(SavedComputer peer, _PeerLiveStatus? latest) async {
    final savedHost = peer.effectiveServerHost(store.serverHost);
    final host = latest != null && latest.online && latest.activeServerHost.isNotEmpty
        ? latest.activeServerHost
        : savedHost;
    final auth = await store.authorizeRemoteNode(host, appVer: RemoteSessionController.installedAppVersion);
    if (!auth.ok) {
      _toast(auth.error.isEmpty ? '目标节点手机授权失败' : auth.error);
      return null;
    }
    if (host == savedHost) return peer;
    final migrated = await _migratePeerNode(peer, host);
    if (migrated == null) _toast('电脑已切换节点，暂时无法读取新节点配置，请重试');
    return migrated;
  }

  Future<bool> _recoverPeerRoute(String peerId, String failedHost) async {
    final peer = store.computers.where((c) => c.id == peerId).firstOrNull;
    if (peer == null) return false;
    final latest = await _fetchSinglePeerStatus(
      peer,
      timeout: const Duration(milliseconds: 1200),
      failedHost: failedHost,
    );
    if (!mounted || latest?.online != true) return false;
    final routedPeer = await _preparePeerRoute(peer, latest);
    if (routedPeer == null || !mounted) return false;
    await store.activateServerForPeer(routedPeer);
    return true;
  }

  Future<void> _refreshAllPeerStatuses() async {
    if (_isPolling) return;
    if (!store.isMobileAuthorized) {
      unawaited(_checkPublicRelease());
      return;
    }
    _isPolling = true;
    try {
      _authPollTick++;
      if (_authPollTick % 5 == 0) {
        final stillOk = await store.verifyMobileAuthorization(
          appVer: RemoteSessionController.installedAppVersion,
        );
        if (!stillOk) return;
        unawaited(_checkPublicRelease());
      }
      if (!store.hasServerConfigured || store.computers.isEmpty) {
        unawaited(_checkPublicRelease());
        return;
      }
      final peers = store.computers;
      final results = await Future.wait(
        peers.map((p) => _fetchSinglePeerStatus(p)),
      );
      var changed = false;
      for (var i = 0; i < peers.length; i++) {
        final id = peers[i].id;
        final st = results[i];
        final prev = _peerStatuses[id];
        if (st != null) {
          if (prev == null ||
              prev.online != st.online ||
              prev.inSession != st.inSession ||
              prev.screenLocked != st.screenLocked ||
              prev.displayOff != st.displayOff ||
              prev.lidClosed != st.lidClosed ||
              prev.latestVersion != st.latestVersion ||
              prev.activeServerHost != st.activeServerHost ||
              prev.hubLatestTs != st.hubLatestTs) {
            _peerStatuses[id] = st;
            changed = true;
          }
        } else if (prev != null && prev.online) {
          _peerStatuses[id] = _PeerLiveStatus(
            online: false,
            inSession: false,
            screenLocked: prev.screenLocked,
            displayOff: prev.displayOff,
            lidClosed: prev.lidClosed,
            hubLatestTs: prev.hubLatestTs,
            latestVersion: prev.latestVersion,
            activeServerHost: prev.activeServerHost,
          );
          changed = true;
        }
      }
      if (changed && mounted) {
        setState(() {});
      }
    } finally {
      _isPolling = false;
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(
            text,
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
        ),
      );
  }

  Future<void> _toggleHomePeerDisplayPower(SavedComputer peer) async {
    if (peer.password.trim().isEmpty) {
      _toast('请先在编辑电脑中保存连接密码，或扫码重新绑定后再远程开关屏幕');
      return;
    }
    final curOff = _peerStatuses[peer.id]?.displayOff == true;
    final nextOff = !curOff;
    final routedPeer = await _preparePeerRoute(peer, await _fetchSinglePeerStatus(peer));
    if (routedPeer == null || !mounted) return;
    final targetHost = routedPeer.effectiveServerHost(store.serverHost);
    final ok = await RemoteSessionController.sendPeerPowerCommand(
      client: _httpClient,
      serverHost: targetHost,
      peerId: peer.id,
      password: peer.password,
      action: nextOff ? 'screen_off' : 'screen_on',
      mobileCode: store.mobileAccessCode,
      mobileUid: store.clientUid,
    );
    if (!mounted) return;
    if (ok) {
      final prev = _peerStatuses[peer.id];
      if (prev != null) {
        setState(() {
          _peerStatuses[peer.id] = _PeerLiveStatus(
            online: prev.online,
            inSession: prev.inSession,
            screenLocked: prev.screenLocked,
            displayOff: nextOff,
            lidClosed: prev.lidClosed,
            hubLatestTs: prev.hubLatestTs,
            latestVersion: prev.latestVersion,
            activeServerHost: prev.activeServerHost,
          );
        });
      }
      _toast(nextOff ? '已向「${peer.name}」发送息屏指令' : '已向「${peer.name}」发送亮屏指令');
    } else {
      _toast('发送失败：请确认电脑在线且已升级至 v3.9.2');
    }
  }

  Future<void> _openHomePeerHub(SavedComputer peer) async {
    if (_openingHub) return;
    if (!store.hasServerConfigured) {
      _toast('请先扫一次电脑二维码绑定云专线服务器');
      return;
    }
    if (!store.engineReady) {
      _toast('底层引擎正在初始化，请稍候 1 秒重试');
      return;
    }
    if (peer.password.trim().isEmpty) {
      _toast('请先扫码绑定或在电脑编辑中填写连接密码后再打开互通收发台');
      _openEditPeerDialog(peer);
      return;
    }
    _openingHub = true;
    RemoteSessionController? tempCtl;
    try {
      final routedPeer = await _preparePeerRoute(peer, await _fetchSinglePeerStatus(peer));
      if (routedPeer == null || !mounted) return;
      await store.activateServerForPeer(routedPeer);
      if (!mounted) return;
      final peerHost = routedPeer.effectiveServerHost(store.serverHost);
      tempCtl = RemoteSessionController(
        bridge: store.bridge,
        peerId: peer.id,
        password: peer.password,
        savedLanIp: peer.lanIp,
        mobileAccessCode: store.mobileAccessCode,
        mobileClientUid: store.clientUid,
        mobileDeviceName: store.deviceModelName,
        trackpadSensitivity: store.trackpadSensitivity,
        ensureServerReady: store.syncAllEngineOptions,
        refreshNodeAuthorization: (host) async =>
            (await store.authorizeRemoteNode(
              host,
              appVer: RemoteSessionController.installedAppVersion,
            ))
                .ok,
        onUiNotice: _toast,
        onMobileAuthRevoked: (err) {
          unawaited(store.markMobileAccessRevoked(err));
        },
      );
      unawaited(tempCtl.prepareHeadlessFileHub(serverHostOverride: peerHost));
      final st = _peerStatuses[peer.id];
      if (st != null && st.hubLatestTs > 0) {
        setState(() => _setHubSeenTs(peer.id, st.hubLatestTs));
      }
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.transparent,
        isScrollControlled: true,
        builder: (_) => FileTransferSheet(
          controller: tempCtl!,
          peerTitle: peer.name,
          serverHostOverride: peerHost,
          onMarkReadTs: (ts) {
            if (mounted && ts > _getHubSeenTs(peer.id)) {
              setState(() => _setHubSeenTs(peer.id, ts));
            }
          },
        ),
      );
    } finally {
      if (tempCtl != null) {
        await tempCtl.disconnect();
        tempCtl.dispose();
      }
      _openingHub = false;
      if (mounted) {
        unawaited(_refreshAllPeerStatuses());
      }
    }
  }

  Future<void> _downloadLatestMobileApk() async {
    if (_otaDownloading) return;
    final isIos = Platform.isIOS;
    _otaCancelRequested = false;
    setState(() => _otaDownloading = true);
    _otaProgressNotifier.value = (progress: 0.01, text: '正在优选国内 200M 高速云节点...');

    HttpClient? dlClient;
    try {
      try {
        await RemoteSessionController.hostChannel.invokeMethod('prepareDirectNetwork');
      } catch (_) {}

      // Always re-probe domestic cluster nodes in parallel right before downloading
      // so both Android and iPad race the lowest-RTT 200M domestic mirror.
      final freshRel = await _readDomesticGateRelease();
      final cachedReady = _remoteLatestVer.isNotEmpty &&
          RemoteSessionController.isNewerVersion(_remoteLatestVer) &&
          (isIos
              ? (_remoteLatestIpaUrl.isNotEmpty && RegExp(r'^[a-f0-9]{64}$').hasMatch(_remoteLatestIpaSha))
              : (_remoteLatestApkUrl.isNotEmpty && RegExp(r'^[a-f0-9]{64}$').hasMatch(_remoteLatestApkSha)));
      final resolved = (freshRel != null && RemoteSessionController.isNewerVersion(freshRel.version))
          ? freshRel
          : (cachedReady
              ? (
                  version: _remoteLatestVer,
                  apkUrl: _remoteLatestApkUrl,
                  apkUrls: _remoteLatestApkMirrors.isNotEmpty ? _remoteLatestApkMirrors : [_remoteLatestApkUrl],
                  apkSha: _remoteLatestApkSha,
                  ipaUrl: _remoteLatestIpaUrl,
                  ipaUrls: _remoteLatestIpaMirrors.isNotEmpty ? _remoteLatestIpaMirrors : [_remoteLatestIpaUrl],
                  ipaSha: _remoteLatestIpaSha,
                )
              : await _resolveBestMobileRelease());
      if (!RemoteSessionController.isNewerVersion(resolved.version)) {
        throw const FormatException('当前已是最新版');
      }
      final mirrorUrls = isIos
          ? (resolved.ipaUrls.isNotEmpty ? resolved.ipaUrls : [resolved.ipaUrl])
          : (resolved.apkUrls.isNotEmpty ? resolved.apkUrls : [resolved.apkUrl]);
      final expectedSha = isIos ? resolved.ipaSha : resolved.apkSha;

      final destPath = await RemoteSessionController.hostChannel
              .invokeMethod<String>(isIos ? 'prepareOtaIpaPath' : 'prepareOtaApkPath') ??
          '';
      if (destPath.isEmpty) {
        if (isIos) {
          if (mounted) {
            setState(() => _otaDownloading = false);
            _otaProgressNotifier.value = (progress: 0.0, text: '');
          }
          await _openLatestIpa();
          return;
        }
        throw Exception('创建本地缓存目录失败');
      }
      final partFile = File('$destPath.part');
      final finalFile = File(destPath);
      if (await finalFile.exists()) await finalFile.delete();

      Object? lastMirrorError;
      var downloadedOk = false;
      for (var mIdx = 0; mIdx < mirrorUrls.length; mIdx++) {
        if (_otaCancelRequested || !mounted) break;
        final pkgUrl = mirrorUrls[mIdx];
        if (pkgUrl.isEmpty) continue;
        if (await partFile.exists()) await partFile.delete();
        dlClient?.close(force: true);
        dlClient = HttpClient()..connectionTimeout = const Duration(seconds: 6);
        _activeOtaClient = dlClient;
        try {
          final dlReq = await dlClient.getUrl(Uri.parse(pkgUrl)).timeout(const Duration(seconds: 6));
          final dlResp = await dlReq.close().timeout(const Duration(seconds: 8));
          if (dlResp.statusCode != 200) {
            await dlResp.drain<void>().timeout(const Duration(seconds: 2));
            throw Exception('下载响应异常 (${dlResp.statusCode})');
          }

          const maxOtaBytes = 160 * 1024 * 1024;
          final totalBytes = dlResp.contentLength;
          if (totalBytes > maxOtaBytes) {
            await dlResp.drain<void>().timeout(const Duration(seconds: 2));
            throw Exception('安装包大小超出上限');
          }
          var receivedBytes = 0;
          var lastUiUpdateMs = 0;
          final startMs = DateTime.now().millisecondsSinceEpoch;
          final isDomestic = _isDomesticDirectUrl(pkgUrl);
          final sink = partFile.openWrite();
          try {
            await for (final chunk in dlResp.timeout(const Duration(seconds: 10))) {
              if (_otaCancelRequested || !mounted) {
                throw const FormatException('CANCELLED_BY_USER');
              }
              receivedBytes += chunk.length;
              if (receivedBytes > maxOtaBytes) {
                throw Exception('安装包大小超出上限');
              }
              sink.add(chunk);
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              if (nowMs - lastUiUpdateMs >= 90 || (totalBytes > 0 && receivedBytes >= totalBytes)) {
                lastUiUpdateMs = nowMs;
                if (mounted) {
                  final elapsedSec = ((nowMs - startMs) / 1000.0).clamp(0.08, 3600.0);
                  final speedMb = (receivedBytes / 1048576.0 / elapsedSec).toStringAsFixed(1);
                  final mbDone = (receivedBytes / 1048576.0).toStringAsFixed(1);
                  final lineTag = isDomestic ? '200M 云专线' : '备用源';
                  if (totalBytes > 0) {
                    final pct = (receivedBytes / totalBytes).clamp(0.01, 1.0);
                    final mbTotal = (totalBytes / 1048576.0).toStringAsFixed(1);
                    _otaProgressNotifier.value = (
                      progress: pct,
                      text: '正在 $lineTag下载 ${(pct * 100).round()}% ($mbDone/$mbTotal MB · $speedMb MB/s)',
                    );
                  } else {
                    _otaProgressNotifier.value = (
                      progress: 0.5,
                      text: '正在 $lineTag下载 ($mbDone MB · $speedMb MB/s)...',
                    );
                  }
                }
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          if (totalBytes > 0 && receivedBytes != totalBytes) {
            throw Exception('安装包下载不完整 ($receivedBytes/$totalBytes)');
          }
          downloadedOk = true;
          break;
        } catch (err) {
          if (_otaCancelRequested || err.toString().contains('CANCELLED_BY_USER')) {
            lastMirrorError = const FormatException('已取消更新下载');
            break;
          }
          lastMirrorError = err;
          if (mIdx + 1 < mirrorUrls.length && mounted) {
            _otaProgressNotifier.value = (
              progress: _otaProgressNotifier.value.progress,
              text: '当前节点较慢，正在自动切换下一高速云节点...',
            );
          }
        }
      }
      if (!downloadedOk) {
        if (await partFile.exists()) {
          await partFile.delete();
        }
        if (_otaCancelRequested) {
          if (mounted) {
            setState(() => _otaDownloading = false);
            _otaProgressNotifier.value = (progress: 0.0, text: '');
            _toast('已取消下载');
          }
          return;
        }
        throw lastMirrorError ?? Exception('所有更新节点均连接超时');
      }

      if (RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedSha)) {
        if (mounted) {
          _otaProgressNotifier.value = (
            progress: 1.0,
            text: '正在校验安装包完整性 (SHA-256)...',
          );
        }
        final digest = await sha256.bind(partFile.openRead()).first;
        if (_otaCancelRequested || !mounted) {
          if (await partFile.exists()) await partFile.delete();
          return;
        }
        if (digest.toString() != expectedSha) {
          await partFile.delete();
          throw Exception('安装包校验不一致，请重试');
        }
      }

      await partFile.rename(finalFile.path);
      if (mounted) {
        setState(() => _otaDownloading = false);
        _otaProgressNotifier.value = (progress: 1.0, text: '');
      }

      if (isIos) {
        final shareRes = await RemoteSessionController.hostChannel
                .invokeMethod<String>('shareOtaIpa', finalFile.path) ??
            'error';
        if (!mounted) return;
        if (shareRes == 'share_launched') {
          _toast('新版 IPA 已校验完成，请在弹出面板选择 TrollStore / SideStore 或「存储到文件」完成升级');
        } else {
          await _openLatestIpa();
        }
        return;
      }

      final launchRes = await RemoteSessionController.hostChannel
              .invokeMethod<String>('installOtaApk', finalFile.path) ??
          'error';
      if (!mounted) return;
      if (launchRes == 'installer_launched') {
        _toast('安装包已就绪，请在弹出的系统窗口点「更新」（装完自动清理安装包，零残留）');
      } else if (launchRes == 'need_install_permission') {
        _toast('首次应用内更新请开启「允许来自此来源的应用」，返回后将自动弹出安装框');
      } else {
        throw const FormatException('未能打开 Android 安装界面，请重试');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _otaDownloading = false);
        _otaProgressNotifier.value = (progress: 0.0, text: '');
        if (!_otaCancelRequested) {
          _toast('应用内更新失败：$e');
        }
      }
    } finally {
      if (identical(_activeOtaClient, dlClient)) {
        _activeOtaClient = null;
      }
      dlClient?.close(force: true);
    }
  }

  void _cancelOtaDownload() {
    _otaCancelRequested = true;
    _activeOtaClient?.close(force: true);
    _activeOtaClient = null;
  }

  Future<void> _openLatestIpa() async {
    try {
      String ipaUrl = _remoteLatestIpaUrl;
      if (ipaUrl.isEmpty) {
        final resolved = await _resolveBestMobileRelease();
        ipaUrl = resolved.ipaUrl;
      }
      if (ipaUrl.isNotEmpty) {
        final opened = await RemoteSessionController.hostChannel
            .invokeMethod<bool>('openExternalUrl', ipaUrl);
        if (opened == true) {
          _toast('已打开 200M 高速 IPA 下载，下载后可通过 TrollStore 或 SideStore 覆盖更新');
          return;
        }
      }
    } catch (_) {}
    _toast('暂时无法打开 IPA 下载，请稍后重试');
  }

  Future<void> _scanQrAndConnect() async {
    try {
      final raw = await RemoteSessionController.hostChannel
          .invokeMethod<String>('scanQr');
      if (raw == null || raw.trim().isEmpty) return;
      await _handlePairingString(raw, sourceLabel: '扫码');
    } catch (e) {
      _toast('相机扫码未能启动，可使用右侧「剪贴板导入」：$e');
    }
  }

  Future<void> _importFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = data?.text?.trim() ?? '';
    if (raw.isEmpty) {
      _toast('剪贴板为空，请先复制电脑端配对码');
      return;
    }
    await _handlePairingString(raw, sourceLabel: '剪贴板');
  }

  Future<void> _handlePairingString(String raw, {required String sourceLabel}) async {
    final profile = PairingConfigParser.parse(raw);
    if (profile == null) {
      _toast('未识别到有效的 RemoteDesk 配对信息');
      return;
    }
    final savedPeer = await store.applyPairingProfile(profile);
    if (!mounted) return;
    if (savedPeer != null) {
      _toast('$sourceLabel绑定成功，正在直连 ${savedPeer.name}...');
      _launchSession(savedPeer);
    } else {
      _toast('多云 200M 专线密钥已配置成功！请输入电脑 ID 连接');
      setState(() => _showManualExpand = true);
    }
  }

  Future<void> _launchSession(SavedComputer peer, {bool bypassBusyCheck = false}) async {
    if (_launchingSession) return;
    if (!store.isMobileAuthorized) {
      _toast('请先输入机主发放的手机/平板专属授权码激活');
      return;
    }
    if (!store.hasServerConfigured) {
      _toast('请先扫一次电脑窗口右侧二维码绑定云专线');
      _openServerConfigDialog();
      return;
    }
    if (!store.engineReady) {
      _toast('底层硬解引擎正在初始化，请稍候 1 秒重试');
      return;
    }
    _launchingSession = true;
    try {

    final latest = await _fetchSinglePeerStatus(peer, timeout: const Duration(milliseconds: 1200));
    if (!mounted) return;
    if (latest != null) _peerStatuses[peer.id] = latest;
    if (!bypassBusyCheck) {
      if (latest != null && latest.online && latest.inSession && mounted) {
        final proceed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            backgroundColor: const Color(0xF5081222),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: const BorderSide(color: GlacierColors.glassBorder),
            ),
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Color(0xFFF59E0B), size: 22),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '该电脑正在被控制',
                    style: TextStyle(color: GlacierColors.ink, fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            content: Text(
              '电脑「${peer.name}」当前正被另一台平板或电脑远控中。\n多台设备同时连接会共用并争抢同一个鼠标光标，确定仍要接入吗？',
              style: const TextStyle(color: GlacierColors.sub, fontSize: 13, height: 1.45),
            ),
            actions: [
              TextButton(
                onPressed: () => safePopRoute(ctx, false),
                child: const Text('暂不连接'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFF59E0B),
                  foregroundColor: const Color(0xFF1F1300),
                ),
                onPressed: () => safePopRoute(ctx, true),
                child: const Text('仍要接入', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ],
          ),
        );
        if (proceed != true || !mounted) return;
      }
    }

    final refreshedPeer = await _preparePeerRoute(peer, latest);
    if (refreshedPeer == null || !mounted) return;
    await store.activateServerForPeer(refreshedPeer);
    await store.upsertComputer(id: refreshedPeer.id, password: refreshedPeer.password, name: refreshedPeer.name);
    if (latest != null && latest.online && latest.displayOff && refreshedPeer.password.trim().isNotEmpty) {
      final targetHost = refreshedPeer.effectiveServerHost(store.serverHost);
      unawaited(RemoteSessionController.sendPeerPowerCommand(
        client: _httpClient,
        serverHost: targetHost,
        peerId: refreshedPeer.id,
        password: refreshedPeer.password,
        action: 'screen_on',
        mobileCode: store.mobileAccessCode,
        mobileUid: store.clientUid,
      ));
    }
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => RemoteSessionScreen(
          store: store,
          peerId: refreshedPeer.id,
          initialPassword: refreshedPeer.password,
          peerTitle: refreshedPeer.name,
          recoverPeerRoute: (failedHost) => _recoverPeerRoute(refreshedPeer.id, failedHost),
        ),
      ),
    );
    } finally {
      _launchingSession = false;
    }
    if (mounted) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      unawaited(
        RemoteSessionController.hostChannel
            .invokeMethod<dynamic>('setOrientation', 'auto')
            .timeout(const Duration(milliseconds: 400), onTimeout: () => null),
      );
      setState(() => _peerStatuses.remove(peer.id));
      _scheduleForcedHomeRepaint();
      unawaited(_refreshAllPeerStatuses());
    }
  }

  void _openServerConfigDialog() {
    final hostCtl = TextEditingController(
        text: store.serverHost.isEmpty ? (store.knownClusterHosts.firstOrNull ?? '') : store.serverHost);
    final keyCtl = TextEditingController(text: store.serverKey);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xF5081222),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: GlacierColors.glassBorder),
        ),
        title: const Text('多云 200M 专线服务器配置',
            style: TextStyle(color: GlacierColors.ink, fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: hostCtl,
              style: const TextStyle(color: GlacierColors.ink),
              decoration: const InputDecoration(
                labelText: '中转服务器地址 (Host / Relay)',
                labelStyle: TextStyle(color: GlacierColors.muted),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: keyCtl,
              style: const TextStyle(color: GlacierColors.ink, fontSize: 13),
              decoration: const InputDecoration(
                labelText: '服务器公钥 (Key)',
                labelStyle: TextStyle(color: GlacierColors.muted),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => safePopRoute(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GlacierColors.accent,
              foregroundColor: GlacierColors.accentInk,
            ),
            onPressed: () async {
              final h = hostCtl.text.trim();
              final k = keyCtl.text.trim();
              if (h.isEmpty || k.isEmpty) return;
              await store.saveServerConfig(host: h, relay: h, publicKey: k);
              if (ctx.mounted) safePopRoute(ctx);
              _toast('已保存上海专线服务器配置');
            },
            child: const Text('保存', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    ).whenComplete(() {
      Future<void>.delayed(const Duration(milliseconds: 280), () {
        hostCtl.dispose();
        keyCtl.dispose();
      });
    });
  }

  void _openEditPeerDialog(SavedComputer peer) {
    final nameCtl = TextEditingController(text: peer.name);
    final pwCtl = TextEditingController(text: peer.password);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xF5081222),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: GlacierColors.glassBorder),
        ),
        title: Text('编辑设备 ${peer.id}',
            style: const TextStyle(color: GlacierColors.ink, fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: nameCtl,
              style: const TextStyle(color: GlacierColors.ink),
              decoration: const InputDecoration(
                labelText: '电脑备注名称',
                labelStyle: TextStyle(color: GlacierColors.muted),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: pwCtl,
              style: const TextStyle(color: GlacierColors.ink),
              decoration: const InputDecoration(
                labelText: '固定无人值守密码',
                labelStyle: TextStyle(color: GlacierColors.muted),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await store.removeComputer(peer.id);
              if (ctx.mounted) safePopRoute(ctx);
            },
            child: const Text('删除设备', style: TextStyle(color: GlacierColors.danger)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GlacierColors.accent,
              foregroundColor: GlacierColors.accentInk,
            ),
            onPressed: () async {
              await store.upsertComputer(
                id: peer.id,
                password: pwCtl.text.trim(),
                name: nameCtl.text.trim(),
              );
              if (ctx.mounted) safePopRoute(ctx);
            },
            child: const Text('保存', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    ).whenComplete(() {
      Future<void>.delayed(const Duration(milliseconds: 280), () {
        nameCtl.dispose();
        pwCtl.dispose();
      });
    });
  }

  Future<void> _submitMobileAccessActivation() async {
    if (_activatingMobileCode) return;
    final code = _mobileCodeCtl.text.trim().toUpperCase();
    if (code.isEmpty) {
      setState(() => _localMobileAuthErr = '请输入机主发放的 RDM- 开头手机专属授权码');
      return;
    }
    setState(() {
      _activatingMobileCode = true;
      _localMobileAuthErr = '';
    });
    final res = await store.activateMobileAccessCode(
      code,
      appVer: RemoteSessionController.installedAppVersion,
    );
    if (!mounted) return;
    setState(() {
      _activatingMobileCode = false;
      _localMobileAuthErr = res.ok ? '' : res.error;
    });
    if (res.ok) {
      _mobileCodeCtl.clear();
      _toast('手机授权激活成功！${store.computers.isNotEmpty ? "原有保存的电脑记录已恢复" : "现在可扫码连接电脑"}');
      unawaited(_refreshAllPeerStatuses());
    }
  }

  Widget _buildMobileAuthGateView() {
    final errMsg = _localMobileAuthErr.isNotEmpty ? _localMobileAuthErr : store.mobileAuthError;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_remoteLatestVer.isNotEmpty &&
                  RemoteSessionController.isNewerVersion(_remoteLatestVer)) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 14),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  decoration: BoxDecoration(
                    color: const Color(0x332DD4BF),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0x885EEAD4)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.system_update_rounded, color: GlacierColors.accent, size: 20),
                          const SizedBox(width: 9),
                          Expanded(
                            child: ValueListenableBuilder<({double progress, String text})>(
                              valueListenable: _otaProgressNotifier,
                              builder: (context, ota, _) => Text(
                                _otaDownloading && ota.text.isNotEmpty ? ota.text : '发现新版 v$_remoteLatestVer',
                                style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600),
                              ),
                            ),
                          ),
                          if (!_otaDownloading)
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: GlacierColors.accent,
                                foregroundColor: GlacierColors.accentInk,
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: _downloadLatestMobileApk,
                              child: const Text('立即更新', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
                            )
                          else
                            TextButton(
                              style: TextButton.styleFrom(
                                foregroundColor: const Color(0xFFFDA4AF),
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: _cancelOtaDownload,
                              child: const Text('取消', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
                            ),
                        ],
                      ),
                      if (_otaDownloading) ...[
                        const SizedBox(height: 8),
                        ValueListenableBuilder<({double progress, String text})>(
                          valueListenable: _otaProgressNotifier,
                          builder: (context, ota, _) => LinearProgressIndicator(
                            value: ota.progress > 0.02 ? ota.progress : null,
                            backgroundColor: const Color(0x2EFFFFFF),
                            color: GlacierColors.accent,
                            minHeight: 4,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              GlacierGlassCard(
                padding: const EdgeInsets.fromLTRB(22, 26, 22, 22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: const Color(0x265EEAD4),
                        border: Border.all(color: const Color(0x775EEAD4)),
                      ),
                      child: const Icon(Icons.verified_user_rounded, color: GlacierColors.accent, size: 30),
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'RemoteDesk 移动端授权验证 (v${RemoteSessionController.installedAppVersion})',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '为防止安装包或电脑配对码外泄造成他人盗连，本软件需输入机主发放的「手机/平板专属授权码 (RDM-)」激活后方可使用。',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: GlacierColors.sub, fontSize: 12.6, height: 1.48),
                    ),
                    if (store.computers.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                        decoration: BoxDecoration(
                          color: const Color(0x2234D399),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0x6634D399)),
                        ),
                        child: Text(
                          '✅ 本机已保存的 ${store.computers.length} 台电脑记录完好无损，输入授权码解锁后即可直接连接',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Color(0xFFA7F3D0), fontSize: 12, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    TextField(
                      controller: _mobileCodeCtl,
                      textCapitalization: TextCapitalization.characters,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace',
                        letterSpacing: 1.1,
                      ),
                      decoration: InputDecoration(
                        hintText: '例如：RDM-8F3K-92MA',
                        hintStyle: const TextStyle(color: GlacierColors.muted, fontSize: 14),
                        filled: true,
                        fillColor: const Color(0xAA040A16),
                        suffixIcon: IconButton(
                          tooltip: '粘贴剪贴板授权码',
                          icon: const Icon(Icons.content_paste_rounded, color: GlacierColors.accent, size: 20),
                          onPressed: () async {
                            final clip = await Clipboard.getData(Clipboard.kTextPlain);
                            final txt = clip?.text?.trim() ?? '';
                            if (txt.isNotEmpty) {
                              _mobileCodeCtl.text = txt.toUpperCase();
                            }
                          },
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(color: GlacierColors.glassBorder),
                        ),
                      ),
                      onSubmitted: (_) => _submitMobileAccessActivation(),
                    ),
                    if (errMsg.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0x33F43F5E),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0x88FB7185)),
                        ),
                        child: Text(
                          '⚠️ $errMsg',
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Color(0xFFFECDD3), fontSize: 12.2, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      height: 46,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: GlacierColors.accent,
                          foregroundColor: GlacierColors.accentInk,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13)),
                        ),
                        onPressed: _activatingMobileCode ? null : _submitMobileAccessActivation,
                        icon: _activatingMobileCode
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2.2, color: GlacierColors.accentInk),
                              )
                            : const Icon(Icons.lock_open_rounded, size: 19),
                        label: Text(
                          _activatingMobileCode ? '正在连接云端验证授权...' : '立即验证并解锁 App',
                          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '本机标识：${store.deviceModelName} (${store.clientUid})',
                      style: const TextStyle(color: GlacierColors.muted, fontSize: 11.2, fontFamily: 'monospace'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openMobileAuthInfoDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xF5081222),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: GlacierColors.glassBorder),
        ),
        title: const Text('移动端授权状态', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
        content: Text(
          '当前授权码：${store.mobileAccessCode}\n'
          '授权备注：${store.mobileAccessLabel.isEmpty ? "已激活" : store.mobileAccessLabel}\n'
          '绑定设备：${store.deviceModelName}',
          style: const TextStyle(color: GlacierColors.sub, fontSize: 13, height: 1.55),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              final ok = await showDialog<bool>(
                context: ctx,
                builder: (confirmCtx) => AlertDialog(
                  backgroundColor: const Color(0xF5081222),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                    side: const BorderSide(color: GlacierColors.glassBorder),
                  ),
                  title: const Text('确认更换手机授权码？', style: TextStyle(color: Colors.white, fontSize: 15.5, fontWeight: FontWeight.w700)),
                  content: const Text(
                    '更换后需要重新输入新的 RDM- 授权码才能使用 App，已保存的电脑连接记录会完整保留。',
                    style: TextStyle(color: GlacierColors.sub, fontSize: 13),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => safePopRoute(confirmCtx, false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: GlacierColors.warn,
                        foregroundColor: const Color(0xFF1F1300),
                      ),
                      onPressed: () => safePopRoute(confirmCtx, true),
                      child: const Text('确认退出并更换', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                  ],
                ),
              );
              if (ok != true) return;
              if (ctx.mounted) safePopRoute(ctx);
              await store.markMobileAccessRevoked('已退出当前授权码，请重新输入新授权码');
            },
            child: const Text('更换授权码', style: TextStyle(color: GlacierColors.warn)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GlacierColors.accent,
              foregroundColor: GlacierColors.accentInk,
            ),
            onPressed: () => safePopRoute(ctx),
            child: const Text('确定', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: GlacierColors.bgBase,
      body: GlacierScaffoldBackground(
        child: SafeArea(
          child: ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              if (!store.prefsLoaded) {
                return const Center(
                  child: CircularProgressIndicator(color: GlacierColors.accent),
                );
              }
              if (!store.isMobileAuthorized) {
                return _buildMobileAuthGateView();
              }
              return RefreshIndicator(
                color: GlacierColors.accent,
                backgroundColor: const Color(0xFF0B1626),
                onRefresh: _refreshAllPeerStatuses,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 880),
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
                    children: [
                      // Top Status Header (wraps cleanly on narrow phones & iPad Split View)
                      GlacierGlassCard(
                        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
                        borderRadius: 22,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          alignment: WrapAlignment.spaceBetween,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 10,
                                  height: 10,
                                  decoration: const BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: GlacierColors.accent,
                                    boxShadow: [
                                      BoxShadow(color: GlacierColors.accent, blurRadius: 10),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 9),
                                Flexible(
                                  child: Text(
                                    'RemoteDesk · 远控端 v${RemoteSessionController.installedAppVersion}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: GlacierColors.ink,
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                GlacierPill(
                                  icon: Icons.verified_user_rounded,
                                  text: store.mobileAccessLabel.isNotEmpty
                                      ? store.mobileAccessLabel
                                      : '已授权',
                                  active: true,
                                  onTap: _openMobileAuthInfoDialog,
                                ),
                                GlacierPill(
                                  icon: store.hasServerConfigured
                                      ? Icons.bolt_rounded
                                      : Icons.qr_code_2_rounded,
                                  text: store.hasServerConfigured
                                      ? (store.knownClusterHosts.length > 1
                                          ? '多云 200M (${store.knownClusterHosts.length}节点)'
                                          : '200M 专线已就绪')
                                      : '点此或扫码配私服',
                                  active: store.hasServerConfigured,
                                  warning: !store.hasServerConfigured,
                                  onTap: _openServerConfigDialog,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),

                  const SizedBox(height: 16),

                  if (_remoteLatestVer.isNotEmpty &&
                      RemoteSessionController.isNewerVersion(_remoteLatestVer)) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0x382DD4BF), Color(0x2838BDF8)],
                        ),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0x885EEAD4)),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.system_update_rounded,
                                  color: GlacierColors.accent, size: 22),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '发现新版移动端 RemoteDesk v$_remoteLatestVer',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    ValueListenableBuilder<({double progress, String text})>(
                                      valueListenable: _otaProgressNotifier,
                                      builder: (context, ota, _) => Text(
                                        _otaDownloading && ota.text.isNotEmpty
                                            ? ota.text
                                            : (Platform.isIOS
                                                ? '应用内 200M 极速下载新版 IPA 并一键调起 TrollStore / SideStore 升级'
                                                : '应用内直下并直弹安装（不跳浏览器 · 安装后自动清理零残留）'),
                                        style: const TextStyle(
                                            color: Color(0xFFD8E8F8), fontSize: 11.5),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: GlacierColors.accent,
                                  foregroundColor: GlacierColors.accentInk,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 8),
                                ),
                                onPressed:
                                    _otaDownloading ? null : _downloadLatestMobileApk,
                                child: _otaDownloading
                                    ? ValueListenableBuilder<({double progress, String text})>(
                                        valueListenable: _otaProgressNotifier,
                                        builder: (context, ota, _) => Text(
                                          '${(ota.progress * 100).round()}%',
                                          style: const TextStyle(
                                              fontWeight: FontWeight.w700, fontSize: 12.5),
                                        ),
                                      )
                                    : const Text(
                                        '一键更新',
                                        style: TextStyle(
                                            fontWeight: FontWeight.w700, fontSize: 12.5),
                                      ),
                              ),
                            ],
                          ),
                          if (_otaDownloading) ...[
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Expanded(
                                  child: ValueListenableBuilder<({double progress, String text})>(
                                    valueListenable: _otaProgressNotifier,
                                    builder: (context, ota, _) => LinearProgressIndicator(
                                      value: ota.progress > 0.02 ? ota.progress : null,
                                      backgroundColor: const Color(0x2EFFFFFF),
                                      color: GlacierColors.accent,
                                      minHeight: 4,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                TextButton(
                                  style: TextButton.styleFrom(
                                    foregroundColor: const Color(0xFFFDA4AF),
                                    visualDensity: VisualDensity.compact,
                                    minimumSize: const Size(0, 26),
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                  ),
                                  onPressed: _cancelOtaDownload,
                                  child: const Text('取消', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],

                  // 1-Scan Auto-Bind Card
                  GlacierGlassCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '一码秒连电脑（144 帧硬解 · 零敏感权限）',
                          style: TextStyle(
                            color: GlacierColors.ink,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 5),
                        const Text(
                          '对准电脑 RemoteDesk 窗口右侧二维码扫一次，自动识别并绑定上海/杭州/北京多云 200M 节点密钥、电脑 ID 与密码。',
                          style: TextStyle(
                            color: GlacierColors.muted,
                            fontSize: 12.5,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            Expanded(
                              flex: 6,
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: GlacierColors.accent,
                                  foregroundColor: GlacierColors.accentInk,
                                  padding: const EdgeInsets.symmetric(vertical: 13),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(13),
                                  ),
                                ),
                                onPressed: _scanQrAndConnect,
                                icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
                                label: const Text(
                                  '扫码一键绑定电脑',
                                  style: TextStyle(
                                      fontWeight: FontWeight.w700, fontSize: 14),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 4,
                              child: OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: GlacierColors.ink,
                                  side: const BorderSide(color: Color(0x36FFFFFF)),
                                  padding: const EdgeInsets.symmetric(vertical: 13),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(13),
                                  ),
                                ),
                                onPressed: _importFromClipboard,
                                icon: const Icon(Icons.content_paste_rounded, size: 18),
                                label: const Text(
                                  '剪贴板导入',
                                  style: TextStyle(
                                      fontWeight: FontWeight.w600, fontSize: 13),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),

                  // Saved Computers Section
                  if (store.computers.isNotEmpty) ...[
                    const Padding(
                      padding: EdgeInsets.only(left: 4, bottom: 8),
                      child: Text(
                        '我的电脑（点一下直连）',
                        style: TextStyle(
                          color: GlacierColors.sub,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    for (final peer in store.computers)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: GlacierGlassCard(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 15, vertical: 13),
                          child: LayoutBuilder(
                            builder: (context, cardConstraints) {
                              final narrow = cardConstraints.maxWidth < 470;
                              final infoRow = Row(
                                children: [
                                  Container(
                                    width: 42,
                                    height: 42,
                                    decoration: BoxDecoration(
                                      color: const Color(0x222DD4BF),
                                      borderRadius: BorderRadius.circular(12),
                                      border:
                                          Border.all(color: const Color(0x445EEAD4)),
                                    ),
                                    child: const Icon(Icons.laptop_windows_rounded,
                                        color: GlacierColors.accent, size: 22),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          peer.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: GlacierColors.ink,
                                            fontSize: 15,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        const SizedBox(height: 3),
                                        Wrap(
                                          spacing: 6,
                                          runSpacing: 4,
                                          crossAxisAlignment: WrapCrossAlignment.center,
                                          children: [
                                            Text(
                                              'ID: ${peer.id}',
                                              style: const TextStyle(
                                                color: GlacierColors.muted,
                                                fontSize: 12.2,
                                                fontFamily: 'monospace',
                                              ),
                                            ),
                                            if (_peerStatuses[peer.id] != null) ...[
                                              if (_peerStatuses[peer.id]!.online &&
                                                  _peerStatuses[peer.id]!.inSession)
                                                Container(
                                                  padding: const EdgeInsets.symmetric(
                                                      horizontal: 7, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: const Color(0x33F97316),
                                                    borderRadius: BorderRadius.circular(999),
                                                    border: Border.all(
                                                        color: const Color(0x88FB923C)),
                                                  ),
                                                  child: const Text(
                                                    '正在被控制',
                                                    style: TextStyle(
                                                      color: Color(0xFFFED7AA),
                                                      fontSize: 10.5,
                                                      fontWeight: FontWeight.w700,
                                                    ),
                                                  ),
                                                )
                                              else if (_peerStatuses[peer.id]!.online)
                                                Container(
                                                  padding: const EdgeInsets.symmetric(
                                                      horizontal: 7, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: const Color(0x262DD4BF),
                                                    borderRadius: BorderRadius.circular(999),
                                                    border: Border.all(
                                                        color: const Color(0x665EEAD4)),
                                                  ),
                                                  child: Text(
                                                    _peerStatuses[peer.id]!.lidClosed
                                                        ? '已合盖 · 在线可控'
                                                        : (_peerStatuses[peer.id]!.displayOff
                                                            ? (_peerStatuses[peer.id]!.screenLocked
                                                                ? '已锁屏 · 电源息屏'
                                                                : '在线 · 电源息屏')
                                                            : (_peerStatuses[peer.id]!.screenLocked
                                                                ? '在线 · 已锁屏'
                                                                : '空闲在线')),
                                                    style: const TextStyle(
                                                      color: Color(0xFFCCFBF1),
                                                      fontSize: 10.5,
                                                      fontWeight: FontWeight.w600,
                                                    ),
                                                  ),
                                                )
                                              else
                                                Container(
                                                  padding: const EdgeInsets.symmetric(
                                                      horizontal: 7, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: const Color(0x14FFFFFF),
                                                    borderRadius: BorderRadius.circular(999),
                                                    border: Border.all(
                                                        color: const Color(0x24FFFFFF)),
                                                  ),
                                                  child: const Text(
                                                    '离线',
                                                    style: TextStyle(
                                                      color: GlacierColors.muted,
                                                      fontSize: 10.5,
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              );
                              final actionWrap = Wrap(
                                spacing: 4,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                alignment: WrapAlignment.end,
                                children: [
                                  if (_peerStatuses[peer.id]?.online == true &&
                                      _peerStatuses[peer.id]?.lidClosed != true)
                                    IconButton(
                                      tooltip: (_peerStatuses[peer.id]?.displayOff == true)
                                          ? '远程点亮屏幕'
                                          : '远程电源息屏',
                                      onPressed: () => _toggleHomePeerDisplayPower(peer),
                                      icon: Icon(
                                        (_peerStatuses[peer.id]?.displayOff == true)
                                            ? Icons.wb_sunny_rounded
                                            : Icons.bedtime_outlined,
                                        color: (_peerStatuses[peer.id]?.displayOff == true)
                                            ? const Color(0xFFFBBF24)
                                            : GlacierColors.sub,
                                        size: 20,
                                      ),
                                    ),
                                  IconButton(
                                    tooltip: '编辑/删除',
                                    onPressed: () => _openEditPeerDialog(peer),
                                    icon: const Icon(Icons.more_horiz_rounded,
                                        color: GlacierColors.muted),
                                  ),
                                  Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      OutlinedButton.icon(
                                        style: OutlinedButton.styleFrom(
                                          foregroundColor: Colors.white,
                                          side: const BorderSide(color: Color(0x555EEAD4)),
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 10, vertical: 9),
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(11),
                                          ),
                                        ),
                                        onPressed: () => _openHomePeerHub(peer),
                                        icon: const Icon(Icons.forum_outlined,
                                            color: GlacierColors.accent, size: 16),
                                        label: const Text(
                                          '互通',
                                          style: TextStyle(
                                              fontWeight: FontWeight.w700, fontSize: 12.5),
                                        ),
                                      ),
                                      if ((_peerStatuses[peer.id]?.hubLatestTs ?? 0.0) >
                                          _getHubSeenTs(peer.id))
                                        Positioned(
                                          right: -2,
                                          top: -2,
                                          child: Container(
                                            width: 9,
                                            height: 9,
                                            decoration: const BoxDecoration(
                                              color: Color(0xFFF43F5E),
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                  FilledButton(
                                    style: FilledButton.styleFrom(
                                      backgroundColor: (_peerStatuses[peer.id]?.inSession == true)
                                          ? const Color(0xFFF59E0B)
                                          : GlacierColors.accent,
                                      foregroundColor: (_peerStatuses[peer.id]?.inSession == true)
                                          ? const Color(0xFF1F1300)
                                          : GlacierColors.accentInk,
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 15, vertical: 10),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(11),
                                      ),
                                    ),
                                    onPressed: () {
                                      unawaited(HapticFeedback.lightImpact());
                                      _launchSession(peer);
                                    },
                                    child: Text(
                                      (_peerStatuses[peer.id]?.inSession == true)
                                          ? '被控制中'
                                          : (_peerStatuses[peer.id]?.displayOff == true
                                              ? '唤醒并远控'
                                              : '立即远控'),
                                      style: const TextStyle(fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                ],
                              );
                              if (narrow) {
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    infoRow,
                                    const SizedBox(height: 10),
                                    actionWrap,
                                  ],
                                );
                              }
                              return Row(
                                children: [
                                  Expanded(child: infoRow),
                                  const SizedBox(width: 10),
                                  actionWrap,
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    const SizedBox(height: 6),
                  ],

                  // Manual ID Connect Card
                  GlacierGlassCard(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        InkWell(
                          onTap: () =>
                              setState(() => _showManualExpand = !_showManualExpand),
                          child: Row(
                            children: [
                              const Icon(Icons.dialpad_rounded,
                                  color: GlacierColors.sub, size: 18),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text(
                                  '手动输入设备 ID 连接其他电脑',
                                  style: TextStyle(
                                    color: GlacierColors.ink,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              Icon(
                                _showManualExpand
                                    ? Icons.expand_less_rounded
                                    : Icons.expand_more_rounded,
                                color: GlacierColors.muted,
                              ),
                            ],
                          ),
                        ),
                        if (_showManualExpand || store.computers.isEmpty) ...[
                          const SizedBox(height: 12),
                          TextField(
                            controller: _manualIdCtl,
                            keyboardType: TextInputType.number,
                            style: const TextStyle(
                                color: GlacierColors.ink, fontFamily: 'monospace'),
                            decoration: InputDecoration(
                              labelText: '电脑 9 位设备 ID（如 160102674）',
                              labelStyle:
                                  const TextStyle(color: GlacierColors.muted, fontSize: 13),
                              filled: true,
                              fillColor: const Color(0x66030812),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _manualPwCtl,
                            obscureText: !_manualPwVisible,
                            style: const TextStyle(color: GlacierColors.ink),
                            decoration: InputDecoration(
                              labelText: '连接密码',
                              labelStyle:
                                  const TextStyle(color: GlacierColors.muted, fontSize: 13),
                              filled: true,
                              fillColor: const Color(0x66030812),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              suffixIcon: IconButton(
                                icon: Icon(
                                  _manualPwVisible ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                                  color: GlacierColors.muted,
                                  size: 20,
                                ),
                                onPressed: () => setState(() => _manualPwVisible = !_manualPwVisible),
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          TextField(
                            controller: _manualNameCtl,
                            style: const TextStyle(color: GlacierColors.ink),
                            decoration: InputDecoration(
                              labelText: '电脑名称备注（可选，如 宿舍台式机）',
                              labelStyle:
                                  const TextStyle(color: GlacierColors.muted, fontSize: 13),
                              filled: true,
                              fillColor: const Color(0x66030812),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                          FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: GlacierColors.accent,
                              foregroundColor: GlacierColors.accentInk,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                            ),
                            onPressed: () async {
                              FocusScope.of(context).unfocus();
                              final id =
                                  _manualIdCtl.text.replaceAll(' ', '').trim();
                              final pw = _manualPwCtl.text.trim();
                              if (id.length < 6) {
                                _toast('请输入有效的电脑设备 ID');
                                return;
                              }
                              final saved = await store.upsertComputer(
                                id: id,
                                password: pw,
                                name: _manualNameCtl.text.trim(),
                              );
                              _launchSession(saved);
                            },
                            child: const Text('保存并立即连接',
                                style: TextStyle(fontWeight: FontWeight.w700)),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
                ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}
