import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/auth/tokengine_auth_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../theme/app_semantic_colors.dart';
import '../controllers/remote_controller.dart';
import '../remote_navigation.dart';
import '../remote_open.dart';
import '../widgets/remote_device_list_view.dart';

export '../widgets/remote_device_list_view.dart'
    show
        RemoteDevicePresence,
        remoteDevicePresenceOf,
        RemoteDevicePresenceMark,
        RemoteDeviceListView;

/// "Remote computer": the full-page shell around [RemoteDeviceListView].
///
/// v2 has no pairing code: computers on the same account with 「允许移动设备
/// 远程连接」 switched on are discovered from `GET /relay/devices` and connected
/// with one tap.
class RemoteDevicesPage extends StatefulWidget {
  const RemoteDevicesPage({super.key});

  @override
  State<RemoteDevicesPage> createState() => _RemoteDevicesPageState();
}

class _RemoteDevicesPageState extends State<RemoteDevicesPage> {
  @override
  void initState() {
    super.initState();
    final controller = context.read<RemoteController>();
    controller.start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(controller.refreshDevices());
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final signedIn =
        TokengineSession.instance.credentials?.accessToken.isNotEmpty ?? false;

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: IosIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(l10n.remoteTitle),
        actions: [
          IosIconButton(
            icon: Lucide.RefreshCw,
            color: cs.onSurface,
            size: 20,
            tooltip: l10n.remoteDeviceRefresh,
            onTap: () => unawaited(controller.refreshDevices()),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: controller.refreshDevices,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            Text(
              l10n.remoteSectionSubtitle,
              style: TextStyle(
                fontSize: 13,
                height: 1.35,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            if (!signedIn)
              _Notice(
                icon: Lucide.BadgeInfo,
                text: l10n.remoteSignInRequired,
                tone: _NoticeTone.warning,
              ),
            RemoteDeviceListView(
              currentDeviceId: controller.activeDeviceId,
              showLocalOption: false,
              showManageButton: false,
              padding: EdgeInsets.zero,
              onSelectDevice: (deviceId) => unawaited(
                openRemoteDeviceConversation(context, deviceId),
              ),
              onConnectDevice: (deviceId) => unawaited(
                connectAndOpenRemoteDevice(context, deviceId),
              ),
              onSelectLocal: () =>
                  unawaited(switchToLocalConversation(context)),
              onManage: () {},
              onUnpair: (desktop) =>
                  confirmUnpairDesktop(context, desktop, controller),
            ),
            if (controller.desktops.isNotEmpty) const SizedBox(height: 4),
            if (controller.desktops.isEmpty &&
                controller.discovered.isEmpty &&
                controller.connecting)
              const Padding(
                padding: EdgeInsets.only(top: 12),
                child: Center(child: CircularProgressIndicator()),
              ),
          ],
        ),
      ),
    );
  }
}

enum _NoticeTone { info, warning, error }

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text, required this.tone});

  final IconData icon;
  final String text;
  final _NoticeTone tone;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final foreground = switch (tone) {
      _NoticeTone.info => cs.onSurface,
      _NoticeTone.warning => colors.onWarningContainer,
      _NoticeTone.error => cs.onErrorContainer,
    };
    final background = switch (tone) {
      _NoticeTone.info => colors.surfaceCardFill,
      _NoticeTone.warning => colors.warningContainer,
      _NoticeTone.error => cs.errorContainer,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.hairline),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: foreground),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 13, height: 1.35, color: foreground),
            ),
          ),
        ],
      ),
    );
  }
}
