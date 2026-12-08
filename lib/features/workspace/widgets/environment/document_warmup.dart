/// 文档能力的"入口预热"。
///
/// 背景：`DocumentEnvironment.ensureReady()` 原本只由 `document_render` 在**失败之后**
/// 触发（workspace_tools_service.dart:1640-1652），用户看到的顺序是
/// "等模型 → 拿到一句英文报错 → 才知道要装环境"。这里把同一个 `ensureReady()`
/// 提前到"用户明确表示要用工具"的那一刻，让它跟用户的下一步操作并行跑。
///
/// 安全性**完全依赖 ensureReady 自身**，本文件不加任何平台判断：
///   * `DocumentEnvironment` 为 null（iOS / 桌面 / workspace 栈还没建好）
///     → 直接 return，不碰磁盘。
///   * 非 Android arm64 → `BundledRootfs.isUsable` 为 false（bundled_rootfs.dart:72-78），
///     `ensureReady` 立刻返回 false 且不写盘，`warmup` 落到 `unsupported`。
///   * 同一时刻重复调用 → `ensureReady` 内部 `_installing` 去重
///     （document_environment.dart 的 `_installing`），并发挂载点不会装两次。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/models/environment_state.dart';
import 'package:Kelivo/core/providers/environment_provider.dart';
import 'package:Kelivo/core/services/documents/document_environment.dart';
import 'package:Kelivo/core/services/logging/flutter_logger.dart';
import 'package:Kelivo/core/services/sandbox/rootfs_source.dart';
import 'package:Kelivo/features/workspace/workspace_navigation.dart';
import 'package:Kelivo/features/workspace/widgets/environment/environment_labels.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/animated_progress_bar.dart';

/// 进入"可能会用到文档能力"的界面时调用：没装就开始装，装过就立刻返回。
///
/// fire-and-forget：不 await，不阻塞 build，异常只进日志。
///
/// 只在下面这些条件**全部**成立时才真正开跑，其余情况静默返回：
///   1. `warmup.phase != installing` —— 正在装时不重复触发；已就绪 / 已失败 /
///      不支持都允许再进来探一次（`ensureReady()` 就绪时只是两三次 `existsSync`
///      直接返回 true，没有开销），这样用户修好环境后那条红色横幅能自然消失。
///   2. `env.downloadSource == automatic` —— 用户手动选了官方镜像或自定义镜像时，
///      不能拿内置镜像去"抢装"（那会把用户的选择覆盖掉）。
///   3. `env.state.phase` 是 `notInstalled` / `error`，**或者**是 `ready` 但
///      [DocumentEnvironment.isReady] 为 false —— 正在下载/解压/校验时让位给安装器
///      自己，`needsRestart` 时没必要动。
///
/// 第 3 条里那个 `ready && !isReady` 分支不是冗余：安装器装官方 base 镜像
/// （ubuntu-base / alpine-minirootfs / debian）同样会把 phase 写成 `ready`，
/// 那些 rootfs 没有 python3，`isReady` 会因为缺 `usr/bin/python3` 返回 false
/// （见 document_environment.dart 里 `_hasDocRuntime` 的注释）。此时正是最该
/// 补装内置镜像的时候，如果只认 `notInstalled`/`error`，这些用户会被永久卡住。
void warmupDocumentEnvironment(BuildContext context) {
  // 首帧可能还没拿到实例（main.dart:1104-1106 的 ProxyProvider 依赖异步建栈）。
  final documents = _readOrNull<DocumentEnvironment>(context);
  if (documents == null) return;

  if (documents.warmup.value.phase == DocgenWarmupPhase.installing) return;

  final env = _readOrNull<EnvironmentProvider>(context);
  if (env == null) return;

  if (env.downloadSource != RootfsDownloadSource.automatic) {
    FlutterLogger.log(
      'warmup skipped: downloadSource=${env.downloadSource.name}',
      tag: 'DocumentWarmup',
    );
    return;
  }

  final phase = env.state.phase;
  final phaseAllows =
      phase == EnvironmentPhase.notInstalled ||
      phase == EnvironmentPhase.error ||
      // 官方 base 镜像装完也是 ready，但没有 python3，需要补装内置镜像。
      (phase == EnvironmentPhase.ready && !documents.isReady);
  if (!phaseAllows) {
    FlutterLogger.log(
      'warmup skipped: env phase=${phase.name}',
      tag: 'DocumentWarmup',
    );
    return;
  }

  unawaited(_ensure(documents));
}

Future<void> _ensure(DocumentEnvironment documents) async {
  try {
    final ok = await documents.ensureReady(
      onStatus: (status) =>
          FlutterLogger.log('warmup: $status', tag: 'DocumentWarmup'),
    );
    FlutterLogger.log('warmup: ensureReady -> $ok', tag: 'DocumentWarmup');
  } catch (error, stackTrace) {
    // 预热是尽力而为的旁路：失败留给 `document_render` 自己报错，不要炸在这里。
    FlutterLogger.log(
      'warmup failed: $error\n$stackTrace',
      tag: 'DocumentWarmup',
    );
  }
}

/// 预装进度条。数据源优先级：
///   1. `EnvironmentProvider.state` —— bundled 安装时安装器每次 `_setPhase` 都会
///      `env.setState`（environment_installer.dart:734-737），所以进度是真的在动。
///   2. `DocumentEnvironment.warmup` —— 补充"缺少 python3""设备不支持"这类
///      `EnvironmentState` 表达不出来的文案。
///
/// 进度必须支持**不确定态**：解压开始时安装器会 `clearProgress` 且 `bytesTotal`
/// 恒为 null（environment_installer.dart:457-464），此时
/// [workspaceEnvProgressFraction] 返回 null，[AnimatedProgressBar] 渲染扫光条。
/// 如果这时退回 0%，用户会以为卡住了。
class DocumentWarmupBar extends StatelessWidget {
  const DocumentWarmupBar({
    super.key,
    this.padding = const EdgeInsets.fromLTRB(12, 4, 12, 10),
  });

  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final documents = _readOrNull<DocumentEnvironment>(context);
    // 实例是异步建的：首帧为 null 时整行不占位，下一帧再画。
    if (documents == null) return const SizedBox.shrink();

    return ValueListenableBuilder<DocgenWarmupStatus>(
      // warmup 是 ValueNotifier，不是 ChangeNotifier。
      valueListenable: documents.warmup,
      builder: (context, warmup, _) {
        switch (warmup.phase) {
          // 没事发生 / 已就绪 / 设备不支持：都不该占版面。
          case DocgenWarmupPhase.idle:
          case DocgenWarmupPhase.ready:
          case DocgenWarmupPhase.unsupported:
            return const SizedBox.shrink();
          case DocgenWarmupPhase.failed:
            return _FailedLine(padding: padding, message: warmup.message);
          case DocgenWarmupPhase.installing:
            // watch：安装器每推进一次 phase 都要重画这一行。
            final state = _watchOrNull<EnvironmentProvider>(context)?.state;
            return _ProgressLine(
              padding: padding,
              state: state,
              message: warmup.message,
            );
        }
      },
    );
  }
}

class _ProgressLine extends StatelessWidget {
  const _ProgressLine({
    required this.padding,
    required this.state,
    required this.message,
  });

  final EdgeInsetsGeometry padding;

  /// null 表示还没读到 `EnvironmentProvider`（首帧 / 无 Provider 的测试环境）。
  final EnvironmentState? state;

  /// `warmup.message` 是内部日志风格的短句（"正在拷贝运行时"这种），
  /// 直接透传给用户会看不懂上下文，所以只在 l10n 标签后面以 `·` 缀接，
  /// 由前面的标签负责说明"这是在准备什么"。
  final String? message;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final current = state;
    final fraction = current == null
        ? null
        : workspaceEnvProgressFraction(current);
    final percent = current == null
        ? null
        : workspaceEnvInstallPercent(current);
    final label = percent == null
        ? l10n.docgenWarmupPreparing
        : l10n.docgenWarmupPreparingPercent(percent);
    final detail = (message ?? '').trim();

    return Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AnimatedProgressBar(fraction: fraction),
          const SizedBox(height: 6),
          Text(
            detail.isEmpty
                ? label
                : '$label · ${l10n.workspaceEnvRuntimeReason(detail)}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              height: 1.3,
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ),
    );
  }
}

/// 失败时只留一行可点文案，点击去环境页手动处理（重装 / 清理空间）。
class _FailedLine extends StatelessWidget {
  const _FailedLine({required this.padding, this.message});

  final EdgeInsetsGeometry padding;
  final String? message;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final detail = (message ?? '').trim();
    final text = detail.isEmpty
        ? l10n.docgenWarmupFailed
        : '${l10n.docgenWarmupFailed} · ${l10n.workspaceEnvRuntimeReason(detail)}';
    return Padding(
      padding: padding,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () {
          if (!context.mounted) return;
          WorkspaceNavigation.openEnvironmentPage(context);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(Lucide.CircleAlert, size: 14, color: cs.error),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, height: 1.3, color: cs.error),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

T? _readOrNull<T>(BuildContext context) {
  try {
    return context.read<T>();
  } on ProviderNotFoundException {
    return null;
  }
}

T? _watchOrNull<T>(BuildContext context) {
  try {
    return context.watch<T>();
  } on ProviderNotFoundException {
    return null;
  }
}
