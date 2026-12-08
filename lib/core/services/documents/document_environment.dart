import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'package:Kelivo/core/models/environment_state.dart';
import 'package:Kelivo/core/providers/environment_provider.dart';
import 'package:Kelivo/core/services/logging/flutter_logger.dart';
import 'package:Kelivo/core/services/sandbox/bundled_rootfs.dart';
import 'package:Kelivo/core/services/sandbox/environment_installer.dart';
import 'package:Kelivo/core/services/sandbox/workspace_channel.dart';
import 'package:Kelivo/core/services/skills/skills_service.dart';
import 'package:Kelivo/core/services/workspace/workspace_runtime.dart';

/// 文档环境预热的阶段。
///
/// 只描述"能不能用"这一件事，不描述进度细节；进度文案放在
/// [DocgenWarmupStatus.message] 里，直接给 UI 显示。
enum DocgenWarmupPhase {
  /// 还没问过 / 还没开始。
  idle,

  /// 正在拷贝 + 解压内置镜像（几十秒量级）。
  installing,

  /// 运行时可用，可以放心起 python3。
  ready,

  /// 装失败了（空间不足 / 镜像校验不符 / 安装器报错）。
  failed,

  /// 当前设备没有内置镜像（非 Android arm64），走 L2/L3。
  unsupported,
}

/// 给 UI 观察的预热状态快照。不可变，便于 `ValueListenableBuilder` 直接比较。
@immutable
class DocgenWarmupStatus {
  const DocgenWarmupStatus(this.phase, {this.message});

  final DocgenWarmupPhase phase;

  /// 人话文案，可能为空（例如 [DocgenWarmupPhase.idle]）。
  final String? message;

  @override
  bool operator ==(Object other) =>
      other is DocgenWarmupStatus &&
      other.phase == phase &&
      other.message == message;

  @override
  int get hashCode => Object.hash(phase, message);

  @override
  String toString() => 'DocgenWarmupStatus(${phase.name}, $message)';
}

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
///
/// 预热状态通过 [warmup] 暴露给 UI（`ValueNotifier`）。本类与 App 同生命周期，
/// 所以**没有** `dispose()` 去释放它 —— 不是漏了，`ValueNotifier` 随进程一起结束。
class DocumentEnvironment {
  DocumentEnvironment({
    required this.channel,
    required this.installer,
    required this.env,
    required this.runtime,
    required this.environmentDir,
    required this.skillsGuestDir,
    required this.skillsHostDir,
  });

  final WorkspaceChannel channel;
  final EnvironmentInstaller installer;
  final EnvironmentProvider env;
  final WorkspaceRuntime runtime;
  final Directory environmentDir;

  /// guest 内 skill 的落地目录，默认 `/skills/documents`（workspace_paths.dart:79）。
  final String skillsGuestDir;

  /// [skillsGuestDir] 在宿主侧对应的目录（`<appData>/skills/documents`）。
  ///
  /// render 前会按 [kDocumentSkillFiles] 检查它，缺文件就从 asset 补一份。
  /// 这一步不能省：`SkillsService` 的 seed 有自己的 receipt 机制和失败路径，
  /// 一旦它没跑成（升级、目录被清、recover 中断），proot 里就只剩一句
  /// `can't open file '/skills/documents/render.py'`，对用户完全不可解释。
  final String skillsHostDir;

  /// 同一时刻只允许一次安装，避免用户连点两次触发两次解压。
  Future<bool>? _installing;

  /// UI 可观察的预热状态。字段类型固定，UI 侧已按这个名字接好。
  final ValueNotifier<DocgenWarmupStatus> warmup = ValueNotifier(
    const DocgenWarmupStatus(DocgenWarmupPhase.idle),
  );

  /// 安装器写过版本戳没有。注意：**这不等于能用** —— 官方 base 镜像
  /// （ubuntu-base / alpine-minirootfs / debian）装完同样会写这个文件。
  bool _hasVersionStamp() => File(
    p.join(environmentDir.path, 'rootfs', kKelivoVersionFile),
  ).existsSync();

  /// 内置文档镜像里有 python3；官方 ubuntu-base / alpine-minirootfs / debian
  /// 这些 base rootfs 都没有，但它们同样会写 .kelivo-version，所以"装过"不等于"能用"。
  ///
  /// 解压后的 rootfs 是宿主侧可见的普通目录树（environment_installer.dart:527-532
  /// 用 `staging.rename(rootfsDir.path)` 原子替换），所以直接 stat 即可，
  /// 不需要起子进程、不需要 runtime。合并 /usr 与未合并两种布局都认。
  bool _hasDocRuntime() {
    final root = p.join(environmentDir.path, 'rootfs');
    return File(p.join(root, 'usr', 'bin', 'python3')).existsSync() ||
        File(p.join(root, 'bin', 'python3')).existsSync();
  }

  /// 真正的"可用"：安装器说 ready、版本戳在、并且文档运行时确实躺在里面。
  ///
  /// 第三个条件才是关键修复点：只判前两个的话，装过官方 base 镜像的机器会被
  /// 误判成就绪，`ensureReady()` 直接返回 true，内置镜像永远不装 -> 没有 python3
  /// -> render.py 退出码 127。这里只做两次 `existsSync`，不掺重活。
  bool get isReady =>
      env.state.phase == EnvironmentPhase.ready &&
      _hasVersionStamp() &&
      _hasDocRuntime();

  /// 写预热状态。相同状态不重复推送，免得 UI 因同一句进度文案狂重建。
  void _setWarmup(DocgenWarmupPhase phase, [String? message]) {
    final next = DocgenWarmupStatus(phase, message: message);
    if (next == warmup.value) return;
    warmup.value = next;
  }

  /// 确保环境可用。返回 false 表示这次拿不到环境（存储不足 / 镜像损坏 / 用户拒绝）。
  ///
  /// 行为矩阵：
  ///   已就绪           -> 立刻 true（0 开销，不发任何子进程）
  ///   未装 + arm64     -> 拷内置镜像 + 解压（40~90s，带进度）
  ///   未装 + 非 arm64  -> false，交由上层走 L2/L3
  Future<bool> ensureReady({void Function(String status)? onStatus}) {
    if (isReady) {
      _setWarmup(DocgenWarmupPhase.ready, '环境就绪');
      return Future.value(true);
    }
    final inflight = _installing;
    // 复用已在途的安装：不要把 phase 退回 idle，否则 UI 会闪一下"没在装"。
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
      _setWarmup(DocgenWarmupPhase.unsupported, '当前设备不支持内置文档运行时');
      return false;
    }
    // 版本戳在、但 rootfs 里没有 python3：几乎可以肯定是用户此前从
    // "设置 -> 沙箱环境"装过官方 base 镜像，那种 rootfs 不带 python3。
    // 这条日志专门用来把"为什么又要重装一遍"钉死在现场。
    if (_hasVersionStamp() && !_hasDocRuntime()) {
      FlutterLogger.log(
        'document env: installed rootfs has no python3 (official base image?) -> reinstalling bundled image',
        tag: 'DocumentEnv',
      );
    }
    _setWarmup(DocgenWarmupPhase.installing, '正在准备环境（约 1 分钟）');
    onStatus?.call('正在准备环境（约 1 分钟）');
    final installed = await BundledRootfs.install(
      channel: channel,
      installer: installer,
      env: env,
      environmentDir: environmentDir,
      onProgress: (v) {
        if (v < 0.3) {
          _setWarmup(DocgenWarmupPhase.installing, '正在拷贝运行时');
          onStatus?.call('正在拷贝运行时');
        } else if (v < 0.95) {
          final msg = '正在解压（${(v * 100).round()}%）';
          _setWarmup(DocgenWarmupPhase.installing, msg);
          onStatus?.call(msg);
        }
      },
    );
    // 不信 install 的返回值：旧 rootfs 存在时安装器 _fail() 会把 phase 保持成
    // ready（environment_installer.dart:722-732），而"用户机器上已有一套官方 base
    // rootfs"正是目标场景（_previousState 只在版本戳存在时非 null）。那样解压到
    // 一半失败也会返回 true，会被误判成成功并继续 render → 退出码 127。以"宿主侧
    // 真的有 python3"为准。
    final ok = installed && isReady;
    if (!ok) {
      // 埋点：区分"存储不足"和"镜像损坏"，这两个的运营动作完全不同
      FlutterLogger.log(
        'document env: bundled install failed, installed=$installed '
        'isReady=$isReady phase=${env.state.phase.name} '
        'err=${env.state.errorMessage}',
        tag: 'DocumentEnv',
      );
      _setWarmup(DocgenWarmupPhase.failed, await _failureMessage());
    } else {
      _setWarmup(DocgenWarmupPhase.ready, '环境就绪');
      onStatus?.call('环境就绪');
    }
    return ok;
  }

  /// 安装失败时给 UI 的可读原因。
  ///
  /// `BundledRootfs.install()` 只返回 bool，真实原因留在 `env.state.errorMessage`
  /// （`EnvironmentError` 的机器码）里；如果那里是空的，说明失败发生在
  /// `installer.install()` 之前（内置镜像自己的空间预检或 sha256 校验），
  /// 这时探一次剩余空间，把"空间不足"和"镜像不可用"分开。
  Future<String> _failureMessage() async {
    final err = env.state.errorMessage;
    final byCode = switch (err) {
      EnvironmentError.insufficientDisk => '存储空间不足，无法解压文档运行时，请清理后重试',
      EnvironmentError.checksumMismatch => '内置镜像校验不符，请重装应用后重试',
      EnvironmentError.unsupportedAbi ||
      EnvironmentError.architectureMismatch => '当前设备架构不支持内置文档运行时',
      EnvironmentError.extractFailed ||
      EnvironmentError.invalidRootfs ||
      EnvironmentError.patchFailed => '内置镜像损坏或无法解压，请重装应用后重试',
      _ => null,
    };
    if (byCode != null) return byCode;

    final need = BundledRootfs.requiredBytes();
    try {
      final space = await channel.freeSpace(environmentDir.path);
      if (space.freeBytes < need) {
        return '存储空间不足（需 ${_mb(need)}MB，'
            '剩余 ${_mb(space.freeBytes)}MB），请清理后重试';
      }
    } catch (_) {
      // 探测失败不影响主流程，落到下面的通用文案
    }
    // 兜底文案本身不携带信息（它把"校验不符"和"拷贝失败"混在一起），
    // 所以优先把 BundledRootfs 记下的真实原因贴出来，现场才好判断是路径、权限
    // 还是镜像本身的问题。
    final detail = BundledRootfs.lastError;
    if (detail != null && detail.isNotEmpty) {
      return '内置文档镜像不可用：$detail';
    }
    return '内置文档镜像不可用（校验不符或拷贝失败），请重装应用后重试';
  }

  static String _mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(0);

  /// 渲染前保证 skill 文件真的躺在宿主目录里。
  ///
  /// 正常情况下 `SkillsService` 在启动时就把 `assets/skills/documents/*`
  /// 落盘了（`_bundledSkillFiles` + receipt 机制）。但那条路径有自己的中断恢复
  /// 和"用户删过就不再装"的语义，任何一环没走完，proot 里拿到的就是
  /// `python3: can't open file '/skills/documents/render.py'` —— 用户看到的是
  /// 一个既不像环境问题也不像权限问题的死胡同。
  ///
  /// 补写是幂等的：文件齐了就只是几次 `existsSync`；缺了就按清单从 asset 补，
  /// 已存在的文件一律不覆盖，用户对 SKILL.md 的编辑不会被冲掉。
  Future<void> _ensureSkillFiles() async {
    final dir = Directory(p.join(skillsHostDir, 'documents'));
    var complete = true;
    for (final rel in SkillsService.documentsSkillFiles) {
      if (!File(p.join(dir.path, rel)).existsSync()) {
        complete = false;
        break;
      }
    }
    if (complete) return;
    try {
      for (final rel in SkillsService.documentsSkillFiles) {
        final out = File(p.join(dir.path, rel));
        if (out.existsSync()) continue;
        final data = await rootBundle.load('assets/skills/documents/$rel');
        await out.parent.create(recursive: true);
        await out.writeAsBytes(data.buffer.asUint8List(), flush: true);
      }
      FlutterLogger.log(
        'docgen: skill files repaired under ${dir.path}',
        tag: 'DocumentEnv',
      );
    } catch (e) {
      // 补不上就继续往下跑：render.py 会以更具体的方式失败
      FlutterLogger.log('docgen: skill repair failed: $e', tag: 'DocumentEnv');
    }
  }

  /// 跑一次渲染。
  ///
  /// [specPath] / [outBase] / 图片路径都必须是 **guest 路径**
  /// （`/chat/outputs/...`、`/workspace/...`），不用宿主路径。
  Future<RenderOutcome> render({
    required String specPath,
    required String outBase,
    required List<String> formats,
    required List<Mount> mounts,
    Duration timeout = const Duration(seconds: 180),
    void Function(int pct, String msg)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final watch = Stopwatch()..start();
    final runId = 'docgen-${const Uuid().v4()}';

    // proot 里 `/skills`、`/chat`、`/workspace`、`/tmp` 全是 bind 出来的，
    // rootfs 本身没有这些目录。CommandRequest.mounts 默认是空列表
    // （workspace_runtime.dart:50），不显式传就是零 bind —— 表现正好是
    // "python3: can't open file '/skills/documents/render.py': No such file"。
    // 所以 mounts 是必需参数，由调用方从 WorkspacePaths.mounts 传进来。
    if (mounts.isEmpty) {
      FlutterLogger.log(
        'docgen: render has no mounts; guest will not see $skillsGuestDir',
        tag: 'DocumentEnv',
      );
    }
    await _ensureSkillFiles();

    final cmd =
        'python3 $skillsGuestDir/render.py '
        '--spec ${_q(specPath)} '
        '--format ${formats.join(',')} '
        '--out ${_q(outBase)}';

    final stdoutBuf = StringBuffer();
    final stderrBuf = StringBuffer();
    CommandExited? exit;
    final files = <String>[];
    Map<String, dynamic>? done;
    Map<String, dynamic>? failure;

    await for (final ev in runtime.run(
      CommandRequest(
        runId: runId,
        command: cmd,
        cwd: '/',
        timeout: timeout,
        isCancelled: isCancelled,
        mounts: mounts,
        env: const {'PYTHONIOENCODING': 'utf-8', 'PYTHONUNBUFFERED': '1'},
      ),
    )) {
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
        warnings:
            (done['warnings'] as List?)?.map((e) => '$e').toList() ?? const [],
        durationMs: watch.elapsedMilliseconds,
      );
    }

    // 退出码语义见 assets/skills/documents/render.py 头部注释
    final stderrText = stderrBuf.toString();
    // 127 = shell 找不到 python3（`python3: not found` 也会带这段 stderr）。
    // 这既可能是 rootfs 里根本没有解释器（用户装的是官方 base 镜像），
    // 也可能是 PATH / 符号链接坏了 —— 两种情况都是"环境坏了"，
    // 要给出"重新安装环境"的指引，而不是含糊的 crashed。
    final runtimeMissing =
        exit.exitCode == 127 ||
        RegExp(r'(?:python3?|sh|env):[^\n]*not found').hasMatch(stderrText);
    // render.py 自己不在 guest 里：`/skills` 没 bind，或者 skill 没落盘。
    // 这类失败 exitCode 是 2，如果不单独认出来就会落到 crashed，模型收到
    // "渲染进程异常退出（code=2）"后会认为可以自救 —— 去 shell 里翻目录、
    // 甚至用 python-docx 手搓一份。既拖住了工具卡片（用户看到的就是
    // "一直卡在 document_render"），产物排版也和渲染器不一致。
    // 它的本质是环境问题，必须归到 environmentBroken 并禁止重试。
    final skillMissing =
        stderrText.contains('render.py') &&
        (stderrText.contains('No such file') ||
            stderrText.contains("can't open file"));
    final code = (runtimeMissing || skillMissing)
        ? RenderErrorCode.environmentBroken
        : switch (exit.exitCode) {
            3 => RenderErrorCode.environmentBroken,
            4 => RenderErrorCode.badSpec,
            5 => RenderErrorCode.diskFull,
            _ => RenderErrorCode.crashed,
          };
    final msg = (failure?['msg'] as String?)?.trim().isNotEmpty == true
        ? failure!['msg'] as String
        : (stderrText.isNotEmpty
              ? _tail(stderrText)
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
    final noExt = base.endsWith('.')
        ? base.substring(0, base.length - 1)
        : base;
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
  }) => RenderOutcome._(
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
  }) => RenderOutcome._(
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
    RenderErrorCode.badSpec => 'IR 不合法：$message。请修正后重试，不要换一种格式重试。',
    RenderErrorCode.environmentBroken =>
      '文档运行环境不可用（$message）。请让用户在"设置 → 工作区与环境 → 环境"里重装环境，'
          '然后重新发起本次生成。'
          '**不要**在 shell 里自己找脚本，**不要**用 python-docx/python-pptx 手写文件，'
          '也**不要**重试本工具 —— 这些路都会产出与渲染器不一致的残次品。',
    RenderErrorCode.diskFull => '存储空间不足，请提示用户清理后重试。',
    RenderErrorCode.timeout => '渲染超时：$message',
    RenderErrorCode.cancelled => '用户取消了生成。',
    _ => '渲染进程异常退出（code=$exitCode）：$message',
  };
}
