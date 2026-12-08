import 'package:flutter/material.dart';

import 'package:Kelivo/features/settings/widgets/custom_theme_widgets.dart';
import 'package:Kelivo/features/workspace/pages/environment_page_desktop_layout.dart';
import 'package:Kelivo/features/workspace/pages/environment_page_mobile_layout.dart';
import 'package:Kelivo/features/workspace/widgets/environment/environment_pane.dart';
import 'package:Kelivo/features/workspace/widgets/environment/document_warmup.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/features/workspace/workspace_layout.dart';

export 'package:Kelivo/features/workspace/widgets/environment/environment_pane.dart';
export 'package:Kelivo/features/workspace/widgets/environment/environment_status_chip.dart';

/// Environment / sandbox settings. Use [EnvironmentPane] to embed the same
/// body in a desktop settings column.
class EnvironmentPage extends StatefulWidget {
  const EnvironmentPage({super.key});

  @override
  State<EnvironmentPage> createState() => _EnvironmentPageState();
}

class _EnvironmentPageState extends State<EnvironmentPage> {
  /// 进页面预热一次。用户已经走到环境页，就是要处理"环境没就绪"这件事。
  /// 与 [EnvironmentPane] 的预热互为兜底：两边都只触发一次，且
  /// `ensureReady()` 内部去重（document_environment.dart 的 `_installing`），
  /// 所以同时命中也不会装两遍。
  bool _warmed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _warmed) return;
      _warmed = true;
      warmupDocumentEnvironment(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (useDesktopWorkspaceLayout(context)) {
      return const EnvironmentPageDesktopLayout();
    }
    return const EnvironmentPageMobileLayout();
  }
}

/// Mobile: push [EnvironmentPage]. Desktop: a ~640 × 80% dialog of the pane.
Future<void> openEnvironmentPage(BuildContext context) {
  if (useDesktopWorkspaceLayout(context)) {
    final l10n = AppLocalizations.of(context)!;
    final height = MediaQuery.sizeOf(context).height * 0.8;
    return showAppDialog<void>(
      context,
      maxWidth: 640,
      child: SizedBox(
        height: height,
        child: Column(
          children: [
            AppDialogHeader(title: l10n.workspaceEnvTitle),
            const Expanded(child: EnvironmentPane()),
          ],
        ),
      ),
    );
  }
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (_) => const EnvironmentPage()),
  );
}
