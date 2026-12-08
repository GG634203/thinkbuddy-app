import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'package:Kelivo/core/models/environment_state.dart';
import 'package:Kelivo/core/providers/environment_provider.dart';
import 'package:Kelivo/core/services/sandbox/environment_installer.dart';
import 'package:Kelivo/core/services/sandbox/rootfs_source.dart';
import 'package:Kelivo/core/services/sandbox/workspace_channel.dart';
import 'package:Kelivo/core/services/logging/flutter_logger.dart';

/// 内置烘焙镜像：解压即用的唯一入口。
///
/// 设计前提（方案 §5.5）：
///   * 镜像里已经装好 python3 + python-docx/pptx/fpdf2/lxml/Pillow，
///     所以安装完成 = 可用，**没有任何后续 pip / apt 步骤，也没有预热**。
///   * 只支持 arm64。v7a / x86_64 走 L2（CDN 下载）或 L3（官方源），
///     不自带镜像（三 ABI 各塞一份会把包体顶到 200MB+）。
///
/// 这个类只做四件事：判断能不能用、把 asset 落到磁盘、校验、交给安装器。
/// 编排细节（什么时候调）由 DocumentEnvironment 决定。
class BundledRootfs {
  BundledRootfs._();

  /// APK 内路径。放在 android/app/src/main/assets/ 下，不进 flutter_assets。
  ///
  /// 名字是 `.rtar` 而不是 `.tar.gz`，不是笔误：aapt/AGP 对 assets 下的 `*.gz` 有特殊
  /// 处理，会把 `docgen-arm64.tar.gz` 改名成 `docgen-arm64.tar` 并把 gzip 解开
  /// （mergeReleaseAssets 的 merger.xml 里记着这条改名）。那样 APK 里只剩一个 227MB
  /// 裸 tar、62MB 压缩包不存在，这里的路径就永远打不开。内容仍然是 gzip tar，
  /// 解压格式见下面的 [format]。
  static const String assetPath = 'rootfs/docgen-arm64.rtar';

  /// 压缩格式，RootfsSource.archiveFormat 认这个后缀。
  static const String format = 'tar.gz';

  /// 由 docgen-ci/apply-image.sh 手动回写（CI 出 tar → 本地跑脚本落地）。
  /// 想手工改也可以，但**不要动 _checksumUnset**：两者占位值是同一个 64 个 0
  /// 字面量，把哨兵一起改掉会让下面的"是否已设置"判断恒真/恒假。
  /// 这是"镜像没被截断/没被替换"的唯一保险，不能省。
  static const String _expectedSha256 =
      '66c6554875b76874058b2fcde19c2e25b6a1cd6cf7dfcefb114af9159fc5fe2a';
  static const String _checksumUnset =
      '0000000000000000000000000000000000000000000000000000000000000000';
  static const int _expectedBytes = 65403079;

  /// 解压后体积的经验倍数（gz → 解压文件系统）。
  /// 实测 48.3MB gz → 207.4MB 解压 = 4.3 倍（见 docgen-ci/MEASUREMENTS.md），取 5 留余量。
  static const int _extractFactor = 5;

  /// 存储下限。低于这个值不尝试安装，直接给用户可执行的提示。
  static const int _minFreeBytes = 700 * 1024 * 1024;

  /// 当前进程的 ABI 标签，和 build.gradle.kts:31 的 abiFilters 同名。
  ///
  /// 注意：dart:ffi 的 `Abi` 没有 `Abi.arm64` 这种平台无关写法，
  /// 只有 `Abi.androidArm64` / `Abi.linuxArm64` 这类平台限定常量，
  /// 所以这里必须显式映射一次（和 update_manifest.dart:47-51 保持一致）。
  static String get abiTag {
    if (kIsWeb || !Platform.isAndroid) return 'none';
    return switch (Abi.current()) {
      Abi.androidArm => 'armeabi-v7a',
      Abi.androidArm64 => 'arm64-v8a',
      Abi.androidX64 => 'x86_64',
      _ => 'unknown',
    };
  }

  /// 是否应该走内置镜像这条路。
  static bool get isUsable {
    if (kIsWeb) return false;
    if (!Platform.isAndroid) return false;
    // 只认 arm64-v8a。v7a 真机已极少，x86_64 是模拟器（常见于 CI/开发机），
    // 这两种都走 L2 下载，不自带镜像。
    return Abi.current() == Abi.androidArm64;
  }

  static int get expectedBytes => _expectedBytes;

  /// 最近一次安装失败的真实原因（给 UI 用）。
  ///
  /// 存在的理由：`install()` 返回 bool，而 `env.state.errorMessage` 只承载安装器
  /// 自己的机器码；失败发生在"拷贝 asset / sha 校验 / 空间预检"这三段时它永远是
  /// 空的，UI 只能显示"校验不符或拷贝失败"这种把三种原因混在一起的兜底文案，
  /// 现场无从判断。这里把 PlatformException 的 message（例如
  /// "destination outside app storage"）原样留下，让报错卡片能说人话。
  static String? lastError;

  /// 安装所需空间（压缩 + 解压 + 余量）。
  static int requiredBytes() {
    // 构建脚本会把真实值回写进 _expectedBytes；没回写时按实测基线 48MB 估。
    final gz = _expectedBytes > 0 ? _expectedBytes : 50 * 1024 * 1024;
    final need = gz * _extractFactor;
    return need > _minFreeBytes ? need : _minFreeBytes;
  }

  /// 拷贝 + 校验 + 安装。成功返回 true。
  ///
  /// 注意清理：安装器的收尾逻辑对 local 源**不会**删 downloadsDir
  /// （environment_installer.dart:545-549，那是为了不误删用户自己导入的文件），
  /// 所以我们拷进去的那份必须在 finally 里自己删。
  static Future<bool> install({
    required WorkspaceChannel channel,
    required EnvironmentInstaller installer,
    required EnvironmentProvider env,
    required Directory environmentDir,
    void Function(double progress)? onProgress,
  }) async {
    // 必须放在 bundled-tmp/ 下：安装器收尾时按这个目录名清理
    // （environment_installer.dart 的 local 源清理分支），两处必须对齐。
    final tmpDir = Directory(p.join(environmentDir.path, 'bundled-tmp'));
    if (!await tmpDir.exists()) await tmpDir.create(recursive: true);
    final target = File(p.join(tmpDir.path, 'bundled-rootfs.$format'));
    var ok = false;
    lastError = null;
    try {
      onProgress?.call(0.05);

      // ① 空间预检。必须在这里做，不能只依赖安装器——
      //    安装器原来的 local 公式是 max(64MB, len×4)，对内置镜像不够，会在解压
      //    中途 ENOSPC（方案 §5.5.7①，已在安装器里改成 700MB/×5+100MB 双保险）。
      final space = await channel.freeSpace(environmentDir.path);
      final need = requiredBytes();
      if (space.freeBytes < need) {
        lastError = '存储空间不足（需 ${_mb(need)}MB，剩余 ${_mb(space.freeBytes)}MB）';
        FlutterLogger.log(
          'bundled rootfs: need ${_mb(need)}MB free, have ${_mb(space.freeBytes)}MB',
          tag: 'BundledRootfs',
        );
        return false;
      }

      // ② 落地（流式，峰值内存与文件大小无关）
      if (!await target.exists() || await target.length() == 0) {
        final r = await channel.copyBundledAsset(
          assetPath: assetPath,
          destPath: target.path,
        );
        onProgress?.call(0.25);
        final got = r.sha256.toLowerCase();
        if (_expectedSha256 != _checksumUnset && got != _expectedSha256) {
          // 截断或替换。删掉，让上层走 L2 重下，不要硬装一个坏镜像。
          await _deleteQuietly(target);
          final shortSha = got.length > 12 ? got.substring(0, 12) : got;
          lastError = '镜像校验不符（拷贝 ${r.bytes} 字节，sha256 $shortSha…）';
          FlutterLogger.log(
            'bundled rootfs: checksum mismatch expected=$_expectedSha256 got=$got',
            tag: 'BundledRootfs',
          );
          return false;
        }
      }

      // ③ 交给既有安装器。它会：解压到 staging → inspect → patch → 原子换 → 写版本戳。
      //    我们只提供"本地 tar 路径"这一个信息。
      await env.setRootfsSelection(
        imageId: imageIdOrFallback(env),
        source: RootfsDownloadSource.local,
        localArchivePath: target.path,
      );
      onProgress?.call(0.35);
      await installer.install();
      onProgress?.call(0.98);

      ok = env.state.phase == EnvironmentPhase.ready;
    } catch (e, s) {
      // 这一段最常见的是 PlatformException（Kotlin 侧拒绝写入目标路径 / asset 打不开）
      // 和解压期的 IOException。把 message 提出来，别让它只躺在日志里。
      lastError = _describe(e);
      FlutterLogger.log(
        'bundled rootfs install failed: $e\n$s',
        tag: 'BundledRootfs',
      );
      ok = false;
    } finally {
      // ④ 一定要删：50~100MB 的临时副本，不清就是每用户白占一份。
      await _deleteQuietly(target);
      // 无论成败都把选择还原成 automatic：成功后留着 local 会让预热守卫永久失效
      // （document_warmup.dart 要求 downloadSource == automatic），并留一个指向已
      // 删除临时文件的 localArchivePath（环境页点"安装"会因此静默失败）。
      await _resetSelectionQuietly(env);
    }
    return ok;
  }

  /// 安装器要求 imageId 必须存在于 RootfsCatalog。内置镜像本质是"自定义镜像"，
  /// 但 catalog 只有官方那几个，所以借用默认 image 的 id 只为让校验通过——
  /// 真实 distro/version 由 inspectRootfs 从镜像内 /etc/os-release 读出来覆盖，
  /// 不会因此被误判成 ubuntu 24.04.3（见方案 §5.5.6）。
  static String imageIdOrFallback(EnvironmentProvider env) {
    try {
      return env.rootfsImage.id;
    } catch (_) {
      return RootfsCatalog.defaultImage.id;
    }
  }

  static Future<void> _resetSelectionQuietly(EnvironmentProvider env) async {
    try {
      await env.setRootfsSelection(
        imageId: imageIdOrFallback(env),
        source: RootfsDownloadSource.automatic,
      );
    } catch (_) {
      // 重置失败不影响主流程，下次 install 会重新设置
    }
  }

  static Future<void> _deleteQuietly(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  static String _mb(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(0);

  /// 把异常压成一行给用户看的原因，去掉栈和冗长的类型前缀。
  static String _describe(Object e) {
    final raw = e.toString();
    // PlatformException.toString() 形如
    //   PlatformException(bundled_asset_failed, destination outside ..., null, null)
    final m = RegExp(r'PlatformException\(([^)]*)\)').firstMatch(raw);
    final text = m != null ? m.group(1)! : raw;
    final trimmed = text
        .split('\n')
        .first
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return trimmed.length > 160 ? '${trimmed.substring(0, 160)}…' : trimmed;
  }
}
