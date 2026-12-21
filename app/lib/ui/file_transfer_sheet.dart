import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/remote_inbox_resolver.dart';
import '../session/remote_session_controller.dart';
import 'glass_widgets.dart';

class FileTransferSheet extends StatefulWidget {
  final RemoteSessionController controller;
  final String peerTitle;
  final String serverHostOverride;
  final ValueChanged<double>? onMarkReadTs;

  const FileTransferSheet({
    super.key,
    required this.controller,
    this.peerTitle = '电脑端',
    this.serverHostOverride = '',
    this.onMarkReadTs,
  });

  @override
  State<FileTransferSheet> createState() => _FileTransferSheetState();
}

class _FileTransferSheetState extends State<FileTransferSheet> with WidgetsBindingObserver {
  RemoteSessionController get ctl => widget.controller;
  final TextEditingController _msgInputCtl = TextEditingController();
  final ScrollController _chatScrollCtl = ScrollController();
  Timer? _sessionHubPollTimer;
  bool _sheetAppResumed = true;
  int _activeTab = 0; // 0 = 💬 可视化互通收发台, 1 = 🗂️ 电脑全盘浏览 (U盘模式)
  bool _sendingText = false;
  int _lastMsgCount = 0;

  void _startHubPollTimer() {
    _sessionHubPollTimer?.cancel();
    _sessionHubPollTimer = Timer.periodic(const Duration(milliseconds: 2400), (_) {
      if (mounted && _sheetAppResumed) {
        unawaited(_refreshHub(silent: true));
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refreshHub());
    _startHubPollTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _sheetAppResumed = state == AppLifecycleState.resumed;
    if (!_sheetAppResumed) {
      _sessionHubPollTimer?.cancel();
      _sessionHubPollTimer = null;
    } else {
      _startHubPollTimer();
      unawaited(_refreshHub(silent: true));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sessionHubPollTimer?.cancel();
    _inSheetToastTimer?.cancel();
    _inSheetToastNotifier.dispose();
    _msgInputCtl.dispose();
    _chatScrollCtl.dispose();
    super.dispose();
  }

  Future<void> _refreshHub({bool silent = false}) async {
    await ctl.fetchHubMessages(
      serverHostOverride: widget.serverHostOverride,
      silent: silent,
    );
    if (!mounted) return;
    if (ctl.hubMessages.isNotEmpty) {
      widget.onMarkReadTs?.call(ctl.hubMessages.last.ts);
    }
    if (ctl.hubMessages.length != _lastMsgCount) {
      final wasNearBottom = !_chatScrollCtl.hasClients ||
          (_chatScrollCtl.position.maxScrollExtent - _chatScrollCtl.offset) <= 120.0 ||
          _lastMsgCount == 0;
      _lastMsgCount = ctl.hubMessages.length;
      if (wasNearBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_chatScrollCtl.hasClients) {
            _chatScrollCtl.animateTo(
              _chatScrollCtl.position.maxScrollExtent,
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
            );
          }
        });
      }
    }
  }

  final ValueNotifier<String?> _inSheetToastNotifier = ValueNotifier<String?>(null);
  Timer? _inSheetToastTimer;

  void _sheetToast(String msg) {
    if (!mounted) return;
    _inSheetToastTimer?.cancel();
    _inSheetToastNotifier.value = msg;
    _inSheetToastTimer = Timer(const Duration(milliseconds: 1850), () {
      if (mounted) _inSheetToastNotifier.value = null;
    });
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  String _formatClock(double ts) {
    if (ts <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
  }

  bool _isArchiveName(String name) {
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

  Future<void> _sendTextNow() async {
    final raw = _msgInputCtl.text.trim();
    if (raw.isEmpty || _sendingText) return;
    setState(() => _sendingText = true);
    _msgInputCtl.clear();
    final ok = await ctl.sendHubTextMessage(
      raw,
      serverHostOverride: widget.serverHostOverride,
    );
    if (!mounted) return;
    setState(() => _sendingText = false);
    if (!ok) {
      if (_msgInputCtl.text.isEmpty) _msgInputCtl.text = raw;
      _sheetToast('发送失败：请确认已保存电脑连接密码且云服务器在线');
      return;
    }
    if (ctl.hubMessages.isNotEmpty) {
      widget.onMarkReadTs?.call(ctl.hubMessages.last.ts);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScrollCtl.hasClients) {
        _chatScrollCtl.jumpTo(_chatScrollCtl.position.maxScrollExtent);
      }
    });
  }

  Future<void> _promptCreateNewFolder(BuildContext context) async {
    final nameCtl = TextEditingController();
    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xF5081222),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: const BorderSide(color: GlacierColors.glassBorder),
          ),
          title: const Text(
            '在电脑当前目录新建文件夹',
            style: TextStyle(color: GlacierColors.ink, fontSize: 15, fontWeight: FontWeight.w700),
          ),
          content: TextField(
            controller: nameCtl,
            autofocus: true,
            style: const TextStyle(color: GlacierColors.ink),
            decoration: const InputDecoration(
              hintText: '输入新文件夹名称',
              hintStyle: TextStyle(color: GlacierColors.muted, fontSize: 13),
            ),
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
                final raw = nameCtl.text.trim();
                if (raw.isEmpty) return;
                safePopRoute(ctx);
                await ctl.createNewRemoteFolder(raw);
              },
              child: const Text('新建', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      );
    } finally {
      Future<void>.delayed(const Duration(milliseconds: 280), nameCtl.dispose);
    }
  }

  Future<bool> _confirmIfLargeDownload({
    required String name,
    required int sizeBytes,
  }) async {
    if (sizeBytes < 50 * 1024 * 1024) return true;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xF5081222),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: const BorderSide(color: GlacierColors.glassBorder),
        ),
        title: const Text('下载较大文件确认', style: TextStyle(color: Colors.white, fontSize: 15.5, fontWeight: FontWeight.w700)),
        content: Text(
          '「$name」大小约为 ${_formatBytes(sizeBytes)}，确认下载保存到本设备吗？',
          style: const TextStyle(color: GlacierColors.sub, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => safePopRoute(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: GlacierColors.accent, foregroundColor: GlacierColors.accentInk),
            onPressed: () => safePopRoute(ctx, true),
            child: const Text('开始下载', style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    return go == true && mounted;
  }

  @override
  Widget build(BuildContext context) {
    final kbInset = MediaQuery.viewInsetsOf(context).bottom;
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final screenSize = MediaQuery.sizeOf(context);
    final bottomSafe = kbInset > 0 ? kbInset : bottomPad;
    final availH = math.max(120.0, screenSize.height - kbInset - topPad);
    final sheetH = (availH * 0.88).clamp(math.min(180.0, availH), availH).toDouble();
    final bubbleMaxW = screenSize.width * 0.72;
    return SafeArea(
      top: false,
      bottom: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomSafe),
        child: Stack(
          children: [
            Container(
              height: sheetH,
              decoration: const BoxDecoration(
                color: Color(0xF507101E),
                borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                border: Border(top: BorderSide(color: GlacierColors.glassBorder)),
              ),
              padding: const EdgeInsets.fromLTRB(16, 13, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Header + Segmented Mode Switch (wraps cleanly on narrow phones / Split View)
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.forum_rounded, color: GlacierColors.accent, size: 20),
                          const SizedBox(width: 7),
                          Flexible(
                            child: Text(
                              '${widget.peerTitle} · 互通收发台',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              color: const Color(0x88020710),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: const Color(0x28FFFFFF)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _ModeTabChip(
                                  label: '💬 消息收发',
                                  selected: _activeTab == 0,
                                  onTap: () => setState(() => _activeTab = 0),
                                ),
                                _ModeTabChip(
                                  label: '🗂️ 电脑全盘',
                                  selected: _activeTab == 1,
                                  onTap: () {
                                    setState(() => _activeTab = 1);
                                    if (ctl.remoteEntries.isEmpty && !ctl.loadingRemoteDir) {
                                      ctl.openRemoteFolder(
                                        ctl.remoteCurrentPath.isEmpty ? null : ctl.remoteCurrentPath,
                                      );
                                    }
                                  },
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: '关闭',
                            onPressed: () => safePopRoute(context),
                            icon: const Icon(Icons.close_rounded, color: GlacierColors.sub, size: 20),
                          ),
                        ],
                      ),
                    ],
                  ),

                  // Live Transfer Progress Bar (scoped to transferNotifier so 90ms ticks never rebuild lists)
                  ValueListenableBuilder<int>(
                    valueListenable: ctl.transferNotifier,
                    builder: (context, _, __) {
                      final transfer = ctl.activeTransfer;
                      if (transfer == null) return const SizedBox.shrink();
                      return Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0x282DD4BF),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0x665EEAD4)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      transfer.error.isNotEmpty
                                          ? '传输失败：${transfer.error}'
                                          : transfer.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: transfer.error.isNotEmpty
                                            ? const Color(0xFFFDA4AF)
                                            : Colors.white,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  if (transfer.speedText.isNotEmpty)
                                    Text(
                                      transfer.speedText,
                                      style: const TextStyle(
                                          color: GlacierColors.accent, fontSize: 12),
                                    ),
                                  if (!transfer.done &&
                                      transfer.error.isEmpty &&
                                      transfer.jobId > 0) ...[
                                    const SizedBox(width: 6),
                                    TextButton(
                                      style: TextButton.styleFrom(
                                        foregroundColor: const Color(0xFFFDA4AF),
                                        visualDensity: VisualDensity.compact,
                                        minimumSize: const Size(0, 26),
                                        padding: const EdgeInsets.symmetric(horizontal: 8),
                                      ),
                                      onPressed: () => unawaited(ctl.cancelActiveTransfer()),
                                      child: const Text('取消', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 6),
                              LinearProgressIndicator(
                                value: transfer.error.isNotEmpty
                                    ? 1.0
                                    : (transfer.done ? 1.0 : (transfer.progress > 0 ? transfer.progress : null)),
                                backgroundColor: const Color(0x33FFFFFF),
                                color: transfer.error.isNotEmpty ? const Color(0xFFFF6B81) : GlacierColors.accent,
                                minHeight: 5,
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),

                  const SizedBox(height: 10),
                  Expanded(
                    child: IndexedStack(
                      index: _activeTab,
                      children: [
                        RepaintBoundary(
                          child: ValueListenableBuilder<int>(
                            valueListenable: ctl.hubVersionNotifier,
                            builder: (context, _, __) => _buildInteractiveHubView(bubbleMaxW),
                          ),
                        ),
                        RepaintBoundary(
                          child: ListenableBuilder(
                            listenable: ctl,
                            builder: (context, _) => _buildRemoteDiskBrowserView(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            ValueListenableBuilder<String?>(
              valueListenable: _inSheetToastNotifier,
              builder: (context, msg, _) {
                if (msg == null) return const SizedBox.shrink();
                return Positioned(
                  left: 20,
                  right: 20,
                  bottom: 18,
                  child: IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                        decoration: BoxDecoration(
                          color: const Color(0xF50D1F36),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0x775EEAD4)),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x77000000),
                              blurRadius: 14,
                              offset: Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Text(
                          msg,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12.8,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInteractiveHubView(double bubbleMaxWidth) {
    final msgs = ctl.hubMessages;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Quick Action Strip
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0x282DD4BF), Color(0x1D38BDF8)],
            ),
            borderRadius: BorderRadius.circular(13),
            border: Border.all(color: const Color(0x555EEAD4)),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text(
                '双向实时同步至电脑桌面『RemoteDesk文件收发』与互通台',
                style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: GlacierColors.accent,
                      foregroundColor: GlacierColors.accentInk,
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                    onPressed: () async {
                      final cnt = await ctl.importPhoneFilesToPcInbox();
                      if (cnt > 0) {
                        _sheetToast('正在发送 $cnt 个文件至电脑收发台...');
                      }
                    },
                    icon: const Icon(Icons.file_present_rounded, size: 15),
                    label: const Text('发文件/压缩包',
                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 11.8)),
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF38BDF8),
                      foregroundColor: const Color(0xFF041322),
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                    onPressed: () async {
                      final ok = await ctl.importPhoneFolderToPcInbox();
                      if (ok) {
                        _sheetToast('正在发送整个文件夹至电脑收发台...');
                      }
                    },
                    icon: const Icon(Icons.drive_folder_upload_rounded, size: 15),
                    label: const Text('发整个文件夹',
                        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 11.8)),
                  ),
                  if (msgs.isNotEmpty)
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFFDA4AF),
                        side: const BorderSide(color: Color(0x55F43F5E)),
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                      ),
                      onPressed: () async {
                        final confirm = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            backgroundColor: const Color(0xF5081222),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(18),
                              side: const BorderSide(color: GlacierColors.glassBorder),
                            ),
                            title: const Text('确认清空互通记录？',
                                style: TextStyle(color: GlacierColors.ink, fontSize: 15.5, fontWeight: FontWeight.w700)),
                            content: const Text(
                              '只会清空聊天记录列表，电脑桌面『RemoteDesk文件收发』文件夹内的文件会完整保留。',
                              style: TextStyle(color: GlacierColors.sub, fontSize: 13),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => safePopRoute(ctx, false),
                                child: const Text('取消'),
                              ),
                              FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: GlacierColors.danger,
                                  foregroundColor: Colors.white,
                                ),
                                onPressed: () => safePopRoute(ctx, true),
                                child: const Text('确认清空'),
                              ),
                            ],
                          ),
                        );
                        if (confirm != true || !mounted) return;
                        final ok = await ctl.clearHubHistory(serverHostOverride: widget.serverHostOverride);
                        if (!mounted) return;
                        _sheetToast(ok
                            ? '已清空互通记录（电脑桌面收发文件夹内文件仍保留）'
                            : '清空失败，请检查网络连接后重试');
                      },
                      child: const Text('清空记录', style: TextStyle(fontSize: 11.5)),
                    ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),

        // Chat & File Timeline
        Expanded(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0x78030813),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0x1FFFFFFF)),
            ),
            child: ctl.loadingHub && msgs.isEmpty
                ? const Center(child: CircularProgressIndicator(color: GlacierColors.accent))
                : msgs.isEmpty
                    ? const Center(
                        child: Text(
                          '✨ 暂无互通消息\n可在下方直接发文字/网址给电脑，或点上方按钮互传任意文件、压缩包与文件夹！\n电脑端打开『💬 平板互通收发台』同样可一键把文字和文件推回本平板。',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: GlacierColors.muted, fontSize: 12.6, height: 1.55),
                        ),
                      )
                    : RefreshIndicator(
                        color: GlacierColors.accent,
                        backgroundColor: const Color(0xFF0B1626),
                        onRefresh: () => _refreshHub(silent: true),
                        child: ListView.builder(
                          key: const PageStorageKey<String>('hub_msgs_list'),
                          controller: _chatScrollCtl,
                          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                          physics: const AlwaysScrollableScrollPhysics(),
                          itemCount: msgs.length,
                          itemBuilder: (context, index) => _buildHubBubble(msgs[index], bubbleMaxWidth),
                        ),
                      ),
          ),
        ),
        const SizedBox(height: 8),

        // Bottom Text Composer
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _msgInputCtl,
                minLines: 1,
                maxLines: 3,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _sendTextNow(),
                style: const TextStyle(color: Colors.white, fontSize: 13.5),
                decoration: InputDecoration(
                  hintText: '输入文字、网址或代码发送给电脑...',
                  hintStyle: const TextStyle(color: GlacierColors.muted, fontSize: 12.8),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
                  filled: true,
                  fillColor: const Color(0xAA030915),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: Color(0x33FFFFFF)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: GlacierColors.accent),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: GlacierColors.accent,
                foregroundColor: GlacierColors.accentInk,
                padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: _sendingText ? null : _sendTextNow,
              icon: const Icon(Icons.send_rounded, size: 17),
              label: const Text('发送', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildHubBubble(PeerHubMessage m, double maxWidth) {
    final fromTablet = m.sender == 'tablet';
    final align = fromTablet ? CrossAxisAlignment.end : CrossAxisAlignment.start;
    final bubbleColor = fromTablet
        ? const Color(0xCC115E59)
        : const Color(0xE60F1E34);
    final borderColor = fromTablet
        ? const Color(0x775EEAD4)
        : const Color(0x33FFFFFF);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: align,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '${fromTablet ? "📱 本平板发送" : "💻 ${m.senderName.isEmpty ? widget.peerTitle : m.senderName}"} · ${_formatClock(m.ts)}',
              style: const TextStyle(color: GlacierColors.muted, fontSize: 10.8),
            ),
          ),
          const SizedBox(height: 3),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: bubbleColor,
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: borderColor),
              ),
              child: m.kind == 'text'
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(
                          m.text,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13.2,
                            height: 1.42,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Align(
                          alignment: Alignment.centerRight,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () async {
                              await Clipboard.setData(ClipboardData(text: m.text));
                              if (!mounted) return;
                              unawaited(HapticFeedback.selectionClick());
                              _sheetToast('已复制文字到平板剪贴板');
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: const Color(0x28FFFFFF),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.copy_rounded, size: 12, color: Colors.white),
                                  SizedBox(width: 4),
                                  Text(
                                    '复制文字',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              m.kind == 'folder'
                                  ? Icons.folder_rounded
                                  : (m.kind == 'archive' || _isArchiveName(m.fileName)
                                      ? Icons.folder_zip_rounded
                                      : Icons.insert_drive_file_rounded),
                              color: m.kind == 'folder'
                                  ? const Color(0xFFFBBF24)
                                  : const Color(0xFF5EEAD4),
                              size: 20,
                            ),
                            const SizedBox(width: 7),
                            Flexible(
                              child: Text(
                                m.fileName.isNotEmpty ? m.fileName : m.relPath,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.2,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          [
                            m.kind == 'folder'
                                ? '整个文件夹'
                                : (m.kind == 'archive' ? '压缩包' : '文件'),
                            if (m.fileSize > 0) _formatBytes(m.fileSize),
                            fromTablet ? '已存入电脑桌面收发夹' : '来自电脑互通收发台',
                          ].join(' · '),
                          style: const TextStyle(color: Color(0xFFD8E8F8), fontSize: 11.2),
                        ),
                        const SizedBox(height: 7),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: fromTablet
                                ? const Color(0x33FFFFFF)
                                : GlacierColors.accent,
                            foregroundColor: fromTablet
                                ? Colors.white
                                : GlacierColors.accentInk,
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                          ),
                          onPressed: () async {
                            final go = await _confirmIfLargeDownload(
                              name: m.fileName,
                              sizeBytes: m.fileSize,
                            );
                            if (!go) return;
                            await ctl.downloadInboxHubItemToPhone(m);
                          },
                          icon: const Icon(Icons.download_rounded, size: 15),
                          label: Text(
                            m.kind == 'folder' ? '整包保存到本平板' : '下载保存到本平板',
                            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRemoteDiskBrowserView() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Color(0x36FFFFFF)),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  ),
                  onPressed: ctl.uploadFilesToCurrentDir,
                  icon: const Icon(Icons.upload_file_rounded, size: 15),
                  label: const Text('传文件到此目录', style: TextStyle(fontSize: 11.5)),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Color(0x36FFFFFF)),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  ),
                  onPressed: ctl.uploadFolderToCurrentDir,
                  icon: const Icon(Icons.drive_folder_upload_rounded, size: 15),
                  label: const Text('传文件夹到此目录', style: TextStyle(fontSize: 11.5)),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Color(0x36FFFFFF)),
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                  ),
                  onPressed: () => _promptCreateNewFolder(context),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 15),
                  label: const Text('新建文件夹', style: TextStyle(fontSize: 11.5)),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: const Color(0x6602060E),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0x1FFFFFFF)),
          ),
          child: Row(
            children: [
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '上一级',
                onPressed: (ctl.remoteCurrentPath.isEmpty || ctl.remoteCurrentPath == '/')
                    ? null
                    : () {
                        final parent = ctl.parentRemotePath(ctl.remoteCurrentPath);
                        ctl.openRemoteFolder(parent);
                      },
                icon: const Icon(Icons.arrow_upward_rounded,
                    color: GlacierColors.accent, size: 18),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '打开电脑桌面 RemoteDesk文件收发 文件夹',
                onPressed: () async {
                  final dir = ctl.resolvedPcInboxDir;
                  await ctl.openRemoteFolder(dir);
                },
                icon: const Icon(Icons.move_to_inbox_rounded,
                    color: GlacierColors.accent, size: 18),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '用户主目录',
                onPressed: ctl.remoteHomePath.isEmpty
                    ? null
                    : () => ctl.openRemoteFolder(ctl.remoteHomePath),
                icon: const Icon(Icons.home_rounded,
                    color: GlacierColors.sub, size: 18),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  ctl.remoteCurrentPath.isEmpty ? '电脑磁盘根目录' : ctl.remoteCurrentPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: '刷新当前目录',
                onPressed: () => ctl.openRemoteFolder(ctl.remoteCurrentPath),
                icon: const Icon(Icons.refresh_rounded,
                    color: GlacierColors.sub, size: 18),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ctl.loadingRemoteDir
              ? const Center(
                  child: CircularProgressIndicator(color: GlacierColors.accent),
                )
              : ctl.fileErrorText.isNotEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            ctl.fileErrorText,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Color(0xFFFDA4AF),
                              fontSize: 13,
                            ),
                          ),
                          const SizedBox(height: 10),
                          OutlinedButton.icon(
                            onPressed: () => ctl.openRemoteFolder(
                              ctl.remoteCurrentPath.isEmpty ? null : ctl.remoteCurrentPath,
                            ),
                            icon: const Icon(Icons.refresh_rounded, size: 16),
                            label: const Text('重新加载目录'),
                          ),
                        ],
                      ),
                    )
                  : ctl.remoteEntries.isEmpty
                      ? Center(
                          child: Text(
                            ctl.remoteCurrentPath.contains(RemoteInboxResolver.inboxFolderName)
                                ? '『RemoteDesk文件收发』文件夹当前为空'
                                : '当前文件夹为空',
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: GlacierColors.muted, fontSize: 13),
                          ),
                        )
                      : RefreshIndicator(
                          color: GlacierColors.accent,
                          backgroundColor: const Color(0xFF0B1626),
                          onRefresh: () => ctl.openRemoteFolder(ctl.remoteCurrentPath),
                          child: ListView.separated(
                            key: const PageStorageKey<String>('remote_disk_list'),
                            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                            physics: const AlwaysScrollableScrollPhysics(),
                            itemCount: ctl.remoteEntries.length,
                          separatorBuilder: (_, __) =>
                              const Divider(height: 1, color: Color(0x14FFFFFF)),
                          itemBuilder: (context, idx) {
                            final item = ctl.remoteEntries[idx];
                            final isArc = !item.isDir && _isArchiveName(item.name);
                            return ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                              leading: Icon(
                                item.isDir
                                    ? Icons.folder_rounded
                                    : (isArc
                                        ? Icons.folder_zip_rounded
                                        : Icons.insert_drive_file_outlined),
                                color: item.isDir
                                    ? const Color(0xFFFBBF24)
                                    : (isArc
                                        ? const Color(0xFF38BDF8)
                                        : GlacierColors.sub),
                                size: 22,
                              ),
                              title: Text(
                                item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13.5,
                                ),
                              ),
                              subtitle: Text(
                                item.isDir
                                    ? '文件夹 · 点此进入 / 右侧可整包下载'
                                    : _formatBytes(item.size),
                                style: const TextStyle(
                                  color: GlacierColors.muted,
                                  fontSize: 11.2,
                                ),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: item.isDir ? '将整个文件夹下载到平板' : '下载到平板',
                                    onPressed: () async {
                                      if (!item.isDir &&
                                          !await _confirmIfLargeDownload(
                                            name: item.name,
                                            sizeBytes: item.size,
                                          )) {
                                        return;
                                      }
                                      await ctl.downloadRemoteFileToPhone(item);
                                    },
                                    icon: Icon(
                                      item.isDir
                                          ? Icons.downloading_rounded
                                          : Icons.download_rounded,
                                      color: GlacierColors.accent,
                                      size: 20,
                                    ),
                                  ),
                                  if (item.isDir)
                                    const Icon(Icons.chevron_right_rounded,
                                        color: GlacierColors.muted),
                                ],
                              ),
                              onTap: () async {
                                if (item.isDir) {
                                  final nextPath = ctl.joinRemotePath(
                                      ctl.remoteCurrentPath, item.name);
                                  unawaited(ctl.openRemoteFolder(nextPath));
                                } else {
                                  if (!await _confirmIfLargeDownload(
                                    name: item.name,
                                    sizeBytes: item.size,
                                  )) {
                                    return;
                                  }
                                  unawaited(ctl.downloadRemoteFileToPhone(item));
                                }
                              },
                            );
                          },
                        ),
                      ),
        ),
      ],
    );
  }
}

class _ModeTabChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ModeTabChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? GlacierColors.accent : Colors.transparent,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? GlacierColors.accentInk : Colors.white,
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}
