import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/database/remote_repository.dart';
import '../../l10n/app_localizations.dart';
import 'controllers/remote_controller.dart';
import 'pages/remote_devices_page.dart';
import 'remote_open.dart';
import 'widgets/remote_device_list_view.dart';

/// Opens the bottom device-switch sheet (v2 §6.3).
///
/// Returns a future that completes once the sheet closed and the chosen action
/// (switch/connect/local/manage) has been started.
Future<void> showRemoteDeviceSheet(
  BuildContext context, {
  String? currentDeviceId,
  bool replaceCurrent = false,
}) async {
  final result = await showModalBottomSheet<_SheetResult>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => _RemoteDeviceSheetBody(
      currentDeviceId: currentDeviceId,
    ),
  );
  if (result == null || !context.mounted) return;
  switch (result.kind) {
    case _SheetResultKind.local:
      await switchToLocalConversation(context);
    case _SheetResultKind.manage:
      unawaited(
        Navigator.of(context).push<void>(
          MaterialPageRoute(builder: (_) => const RemoteDevicesPage()),
        ),
      );
    case _SheetResultKind.device:
      final deviceId = result.deviceId;
      if (deviceId == null) return;
      if (result.needsConnect) {
        await connectAndOpenRemoteDevice(
          context,
          deviceId,
          replace: replaceCurrent,
        );
      } else {
        await openRemoteDeviceConversation(
          context,
          deviceId,
          replace: replaceCurrent,
        );
      }
  }
}

enum _SheetResultKind { local, device, manage }

class _SheetResult {
  const _SheetResult.local()
    : kind = _SheetResultKind.local,
      deviceId = null,
      needsConnect = false;
  const _SheetResult.manage()
    : kind = _SheetResultKind.manage,
      deviceId = null,
      needsConnect = false;
  const _SheetResult.device(this.deviceId, {required this.needsConnect})
    : kind = _SheetResultKind.device;

  final _SheetResultKind kind;
  final String? deviceId;
  final bool needsConnect;
}

class _RemoteDeviceSheetBody extends StatelessWidget {
  const _RemoteDeviceSheetBody({this.currentDeviceId});

  final String? currentDeviceId;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final maxHeight = MediaQuery.sizeOf(context).height * 0.78;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.remoteDeviceSheetTitle,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.remoteDeviceClose,
                    icon: Icon(
                      Icons.close,
                      size: 20,
                      color: cs.onSurfaceVariant,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: RemoteDeviceListView(
                  currentDeviceId: currentDeviceId,
                  showLocalOption: true,
                  padding: EdgeInsets.zero,
                  onSelectDevice: (deviceId) => Navigator.of(context).pop(
                    _SheetResult.device(deviceId, needsConnect: false),
                  ),
                  onConnectDevice: (deviceId) => Navigator.of(context).pop(
                    _SheetResult.device(deviceId, needsConnect: true),
                  ),
                  onSelectLocal: () =>
                      Navigator.of(context).pop(const _SheetResult.local()),
                  onManage: () =>
                      Navigator.of(context).pop(const _SheetResult.manage()),
                  onUnpair: (desktop) =>
                      confirmUnpairDesktop(context, desktop, controller),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Long-press unpair confirmation shared by the sheet and the devices page.
Future<void> confirmUnpairDesktop(
  BuildContext context,
  PairedDesktop desktop,
  RemoteController controller,
) async {
  final l10n = AppLocalizations.of(context)!;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(l10n.remoteUnpairConfirm),
      content: Text(desktop.displayName),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(l10n.remoteCancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(l10n.remoteUnpair),
        ),
      ],
    ),
  );
  if (confirmed != true) return;
  await controller.unpair(desktop.deviceId);
}
