import 'dart:io';

import '../../core/services/remote/file_tunnel_client.dart';
import '../../l10n/app_localizations.dart';
import '../../utils/app_directories.dart';

/// Helpers shared by the remote files page and the generated-file cards in
/// the remote chat transcript.
///
/// One definition of the download folder, the duplicate-name policy, the
/// byte formatter and the failure-to-text mapping keeps the two surfaces from
/// drifting apart.

/// `remote_downloads/<safe deviceId>/` under the app data directory.
Future<Directory> remoteDownloadDirectory({required String deviceId}) async {
  final base = await AppDirectories.getAppDataDirectory();
  final device = remoteSafeSegment(deviceId);
  final dir = Directory(
    '${base.path}${Platform.pathSeparator}remote_downloads'
    '${Platform.pathSeparator}$device',
  );
  if (!await dir.exists()) await dir.create(recursive: true);
  return dir;
}

/// Target [File] for a download of [fileName] from [deviceId].
///
/// An existing name is never overwritten: `资料.docx` becomes `资料 (1).docx`,
/// `资料 (2).docx`, … so a second download of the same generated file keeps
/// both copies.
Future<File> remoteDownloadTargetFile({
  required String deviceId,
  required String fileName,
}) async {
  final dir = await remoteDownloadDirectory(deviceId: deviceId);
  final safe = remoteSafeFileName(fileName);
  final sep = Platform.pathSeparator;
  var candidate = File('${dir.path}$sep$safe');
  if (!await candidate.exists()) return candidate;
  final dot = safe.lastIndexOf('.');
  final stem = dot > 0 ? safe.substring(0, dot) : safe;
  final ext = dot > 0 ? safe.substring(dot) : '';
  for (var i = 1; i < 1000; i++) {
    candidate = File('${dir.path}$sep$stem ($i)$ext');
    if (!await candidate.exists()) return candidate;
  }
  return File('${dir.path}$sep${DateTime.now().millisecondsSinceEpoch}_$safe');
}

/// Makes a single path segment safe on every platform (device ids).
String remoteSafeSegment(String value) {
  final cleaned = value.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  return cleaned.isEmpty ? 'device' : cleaned;
}

/// Makes a downloaded file name safe on every platform, keeping CJK names.
String remoteSafeFileName(String name) {
  final cleaned = name
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return 'download';
  return cleaned;
}

/// Maps a tunnel failure to the user-facing sentence in [l10n].
String remoteFileFailureMessage(
  AppLocalizations l10n,
  RemoteFileTunnelFailure kind,
) {
  return switch (kind) {
    RemoteFileTunnelFailure.invalidPath => l10n.remoteFilesErrorInvalidPath,
    RemoteFileTunnelFailure.tooLarge => l10n.remoteFilesErrorTooLarge,
    RemoteFileTunnelFailure.rangeNotSatisfiable =>
      l10n.remoteFilesErrorMalformed,
    RemoteFileTunnelFailure.unreachable => l10n.remoteFilesErrorUnreachable,
    RemoteFileTunnelFailure.busy => l10n.remoteFilesErrorBusy,
    RemoteFileTunnelFailure.desktopTimeout => l10n.remoteFilesErrorTimeout,
    RemoteFileTunnelFailure.unauthorized => l10n.remoteFilesErrorUnauthorized,
    RemoteFileTunnelFailure.pairingRevoked =>
      l10n.remoteFilesErrorPairingRevoked,
    RemoteFileTunnelFailure.network => l10n.remoteFilesErrorNetwork,
    RemoteFileTunnelFailure.cancelled => l10n.remoteFilesErrorCancelled,
    RemoteFileTunnelFailure.malformed => l10n.remoteFilesErrorMalformed,
  };
}

/// `44.6 KB`-style size label.
String formatRemoteBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = <String>['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = value >= 100 || value == value.roundToDouble() ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}
