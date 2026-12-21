class FileSendPlan {
  final String path;
  final String to;

  /// Matches upstream RustDesk `flutter/lib/models/file_model.dart`:
  /// `isRemote` == `isRemoteToLocal` (`false` = Phone -> PC upload, `true` = PC -> Phone download).
  final bool isRemote;
  final bool isDir;

  const FileSendPlan({
    required this.path,
    required this.to,
    required this.isRemote,
    this.isDir = false,
  });
}

class RemoteInboxResolver {
  static const String inboxFolderName = 'RemoteDesk文件收发';

  static String resolveInboxDir({
    required String remoteHomePath,
    required Iterable<String> homeDirEntryNames,
  }) {
    final home = remoteHomePath.trim();
    if (home.isEmpty) {
      return inboxFolderName;
    }
    final sep = home.contains('\\') || home.contains(':') ? '\\' : '/';
    final cleanHome =
        home.endsWith(sep) ? home.substring(0, home.length - 1) : home;

    String? desktopChild;
    for (final name in homeDirEntryNames) {
      if (name.toLowerCase() == 'desktop' || name == '桌面') {
        desktopChild = name;
        break;
      }
    }

    if (desktopChild != null) {
      return '$cleanHome$sep$desktopChild$sep$inboxFolderName';
    }
    return '$cleanHome$sep$inboxFolderName';
  }

  static String buildTargetFilePath(String inboxDir, String fileName) {
    final sep = inboxDir.contains('\\') || inboxDir.contains(':') ? '\\' : '/';
    final base = inboxDir.endsWith(sep)
        ? inboxDir.substring(0, inboxDir.length - 1)
        : inboxDir;
    return '$base$sep$fileName';
  }

  static ({String dir, bool needsCreateDir}) resolveUploadTargetDir({
    required String currentDir,
    required String remoteHomePath,
    required Iterable<String> homeDirEntryNames,
  }) {
    final cleanCur = currentDir.trim();
    if (cleanCur.isEmpty || cleanCur == '/') {
      final inbox = resolveInboxDir(
        remoteHomePath: remoteHomePath,
        homeDirEntryNames: homeDirEntryNames,
      );
      return (dir: inbox, needsCreateDir: true);
    }
    return (
      dir: cleanCur,
      needsCreateDir: cleanCur.contains(inboxFolderName),
    );
  }

  static FileSendPlan planUploadToPc({
    required String localPhonePath,
    required String remotePcFilePath,
    bool isDir = false,
  }) {
    return FileSendPlan(
      path: localPhonePath,
      to: remotePcFilePath,
      isRemote: false,
      isDir: isDir,
    );
  }

  static FileSendPlan planDownloadToPhone({
    required String remotePcFilePath,
    required String localPhonePath,
    bool isDir = false,
  }) {
    return FileSendPlan(
      path: remotePcFilePath,
      to: localPhonePath,
      isRemote: true,
      isDir: isDir,
    );
  }
}
