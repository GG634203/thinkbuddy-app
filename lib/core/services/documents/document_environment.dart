import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:Kelivo/core/models/environment_state.dart';
import 'package:Kelivo/core/providers/environment_provider.dart';
import 'package:Kelivo/core/services/logging/flutter_logger.dart';
import 'package:Kelivo/core/services/sandbox/bundled_rootfs.dart';
import 'package:Kelivo/core/services/sandbox/environment_installer.dart';
import 'package:Kelivo/core/services/sandbox/workspace_channel.dart';
import 'package:Kelivo/core/services/workspace/workspace_runtime.dart';

/// 文档能力的运行时编排。
///
/// 只有两个职责，刻意不做第三件事：
///   1. `ensureReady()` —— 环境没装就装（惰性），装好就什么都不做。
///   2. `render()` —— 起一次 python，把 JSON 行流转成进度和结果。
///
/// **不做的事**（这是"解压即用"的核心）：
///   * 不调 `EnvironmentDependencies.install()` —— 它无条件 `apt-get update`
///     （environment_dependencies.dart:98-104），一次就把离线变在线。
///   * 不跑 pip —— 镜像里已经有全部依赖，render.py 的 import 守卫会证明这一点。
///   * 不做预热 —— 首次渲染时才装，装完直接继续本次请求。
class DocumentEnvironment {
  DocumentEnvironment({
    required this.channel,
    required this.installer,
    required this.env,
    required this.runtime,
    required this.environmentDir,
    required this.skillsGuestDir,
  });

  final WorkspaceChannel channel;
  final EnvironmentInstaller installer;
  final EnvironmentProvider env;
  final WorkspaceRuntime runtime;
  final Directory environmentDir;

  /// guest 内 skill 的落地目录，默认 `/skills/documents`（workspace_paths.dart:79）。
  final String skillsGuestDir;

  /// 同一时刻只允许一次安装，避免用户连点两次触发两次解压。
  Future<bool>? _installing;

  bool get isReady =>
      env.state.phase == EnvironmentPhase.ready &&
      File(p.join(environmentDir.path, 'rootfs', kKelivoVersionFile)).existsSync();

  /// 确保环境可用。返回 false 表示这次拿不到环境（存储不足 / 镜像损坏 / 用户拒绝）。
  ///
  /// 行为矩阵：
  ///   已就绪           -> 立刻 true（0 开销，不发任何子进程）
  ///   未装 + arm64     -> 拷内置镜像 + 解压（40~90s，带进度）
  ///   未装 + 非 arm64  -> false，交由上层走 L2/L3
  Future<bool> ensureReady({void Function(String status)? onStatus}) {
    if (isReady) return Future.value(true);
    final inflight = _installing;
    if (inflight != null) return inflight;

    final task = _installOnce(onStatus: onStatus).whenComplete(() {
      _installing = null;
    });
    _installing = task;
    return task;
  }

  Future<bool> _installOnce({void Function(String)? onStatus}) async {
    if (!BundledRootfs.isUsable) {
      FlutterLogger.log(
        'document env: no bundled image for abi=${BundledRootfs.abiTag}',
        tag: 'DocumentEnv',
      );
      return false;
    }
    onStatus?.call('正在准备环境（约 1 分钟）');
    final ok = await BundledRootfs.install(
      channel: channel,
      installer: installer,
      env: env,
      environmentDir: environmentDir,
      onProgress: (v) {
        if (v < 0.3) {
          onStatus?.call('正在拷贝运行时');
        } else if (v < 0.95) {
          onStatus?.call('正在解压（${(v * 100).round()}%）');
        }
      },
    );
    if (!ok) {
      // 埋点：区分"存储不足"和"镜像损坏"，这两个的运营动作完全不同
      FlutterLogger.log(
        'document env: bundled install failed, phase=${env.state.phase.name} '
        'err=${env.state.errorMessage}',
        tag: 'DocumentEnv',
      );
    } else {
      onStatus?.call('环境就绪');
    }
    return ok;
  }

  /// 跑一次渲染。
  ///
  /// [specPath] / [outBase] / 图片路径都必须是 **guest 路径**
  /// （`/chat/outputs/...`、`/workspace/...`），不用宿主路径。
  Future<RenderOutcome> render({
    required String specPath,
    required String outBase,
    required List<String> formats,
    Duration timeout = const Duration(seconds: 180),
    void Function(int pct, String msg)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final watch = Stopwatch()..start();
    final runId = 'docgen-${const Uuid().v4()}';
    final cmd = 'python3 $skillsGuestDir/render.py '
        '--spec ${_q(specPath)} '
        '--format ${formats.join(',')} '
        '--out ${_q(outBase)}';

    final stdoutBuf = StringBuffer();
    final stderrBuf = StringBuffer();
    CommandExited? exit;
    final files = <String>[];
    Map<String, dynamic>? done;
    Map<String, dynamic>? failure;

    await for (final ev in runtime.run(CommandRequest(
      runId: runId,
      command: cmd,
      cwd: '/',
      timeout: timeout,
      isCancelled: isCancelled,
      env: const {'PYTHONIOENCODING': 'utf-8', 'PYTHONUNBUFFERED': '1'},
    ))) {
      if (ev is CommandOutput) {
        final chunk = utf8.decode(ev.bytes, allowMalformed: true);
        if (ev.kind == OutputStreamKind.stdout) {
          stdoutBuf.write(chunk);
          // python 侧每行一个 JSON；按行消费，避免半行被解析
          var text = stdoutBuf.toString();
          var nl = text.indexOf('\n');
          while (nl >= 0) {
            final line = text.substring(0, nl).trim();
            text = text.substring(nl + 1);
            nl = text.indexOf('\n');
            if (line.isEmpty) continue;
            final msg = _tryJson(line);
            if (msg == null) continue;
            switch (msg['t']) {
              case 'progress':
                onProgress?.call(
                  (msg['pct'] as num?)?.toInt() ?? 0,
                  (msg['msg'] as String?) ?? '',
                );
              case 'done':
                done = msg;
                final list = msg['files'];
                if (list is List) files.addAll(list.map((e) => '$e'));
              case 'error':
                failure = msg;
            }
          }
          // 只留残余不完整的一行
          stdoutBuf
            ..clear()
            ..write(text);
        } else {
          stderrBuf.write(chunk);
        }
      } else if (ev is CommandExited) {
        exit = ev;
      }
    }

    if (exit == null) {
      return RenderOutcome.failure(
        code: RenderErrorCode.crashed,
        message: '渲染进程没有返回退出码',
        durationMs: watch.elapsedMilliseconds,
      );
    }
    if (exit.cancelled) {
      return RenderOutcome.failure(
        code: RenderErrorCode.cancelled,
        message: '已取消',
        durationMs: watch.elapsedMilliseconds,
      );
    }
    if (exit.timedOut) {
      return RenderOutcome.failure(
        code: RenderErrorCode.timeout,
        message: '渲染超时（${timeout.inSeconds}s），请减少页数或图片数',
        durationMs: watch.elapsedMilliseconds,
      );
    }

    if (exit.exitCode == 0 && done != null) {
      return RenderOutcome.success(
        files: files.isEmpty ? _guessFiles(outBase, formats) : files,
        stats: (done['stats'] as Map?)?.cast<String, dynamic>() ?? const {},
        warnings: (done['warnings'] as List?)?.map((e) => '$e').toList() ??
            const [],
        durationMs: watch.elapsedMilliseconds,
      );
    }

    // 退出码语义见 assets/skills/documents/render.py 头部注释
    final code = switch (exit.exitCode) {
      3 => RenderErrorCode.environmentBroken,
      4 => RenderErrorCode.badSpec,
      5 => RenderErrorCode.diskFull,
      _ => RenderErrorCode.crashed,
    };
    final msg = (failure?['msg'] as String?)?.trim().isNotEmpty == true
        ? failure!['msg'] as String
        : (stderrBuf.isNotEmpty
            ? _tail(stderrBuf.toString())
            : '渲染失败（exit ${exit.exitCode}）');
    return RenderOutcome.failure(
      code: code,
      message: msg,
      exitCode: exit.exitCode,
      durationMs: watch.elapsedMilliseconds,
    );
  }

  static String _q(String s) => "'${s.replaceAll("'", "'\\''")}'";

  static Map<String, dynamic>? _tryJson(String line) {
    try {
      final v = jsonDecode(line);
      return v is Map<String, dynamic> ? v : null;
    } catch (_) {
      return null;
    }
  }

  static String _tail(String s) {
    final t = s.trim();
    return t.length <= 800 ? t : '…${t.substring(t.length - 800)}';
  }

  static List<String> _guessFiles(String base, List<String> formats) {
    final noExt = base.endsWith('.') ? base.substring(0, base.length - 1) : base;
    return [for (final f in formats) '$noExt.$f'];
  }
}

enum RenderErrorCode {
  /// 依赖缺失 —— 镜像坏了，让用户"修复环境"，不要重试
  environmentBroken,

  /// IR 有问题 —— 把 message 回喂给模型让它改
  badSpec,

  /// 磁盘满
  diskFull,

  /// 超时
  timeout,

  /// 用户取消
  cancelled,

  /// 进程异常退出
  crashed,
}

class RenderOutcome {
  const RenderOutcome._({
    required this.ok,
    this.files = const [],
    this.stats = const {},
    this.warnings = const [],
    this.code,
    this.message = '',
    this.exitCode,
    this.durationMs = 0,
  });

  factory RenderOutcome.success({
    required List<String> files,
    Map<String, dynamic> stats = const {},
    List<String> warnings = const [],
    int durationMs = 0,
  }) =>
      RenderOutcome._(
        ok: true,
        files: files,
        stats: stats,
        warnings: warnings,
        durationMs: durationMs,
      );

  factory RenderOutcome.failure({
    required RenderErrorCode code,
    required String message,
    int? exitCode,
    int durationMs = 0,
  }) =>
      RenderOutcome._(
        ok: false,
        code: code,
        message: message,
        exitCode: exitCode,
        durationMs: durationMs,
      );

  final bool ok;
  final List<String> files;
  final Map<String, dynamic> stats;
  final List<String> warnings;
  final RenderErrorCode? code;
  final String message;
  final int? exitCode;

  /// 工具卡片上显示"耗时 3.2s"用；也用于埋点区分"慢"是环境还是内容。
  final int durationMs;

  /// 给模型看的错误文本：必须可执行，不能是"渲染失败"这种废话。
  String get modelFacingError => switch (code) {
        RenderErrorCode.badSpec =>
          'IR 不合法：$message。请修正后重试，不要换一种格式重试。',
        RenderErrorCode.environmentBroken =>
          '文档运行环境损坏（依赖缺失）。请提示用户在设置中"修复文档环境"，不要重试本次生成。',
        RenderErrorCode.diskFull => '存储空间不足，请提示用户清理后重试。',
        RenderErrorCode.timeout => '渲染超时：$message',
        RenderErrorCode.cancelled => '用户取消了生成。',
        _ => '渲染进程异常退出（code=$exitCode）：$message',
      };
}
