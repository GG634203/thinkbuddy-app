#!/usr/bin/env bash
# 把 CI（GitHub Actions artifact）下载回来的镜像（docgen-arm64.rtar，早期版本叫 .tar.gz）
# 装进 APK 资源目录，并把 sha256 / 字节数回写进 Dart 常量。
# **只手动跑**：不参与 CI、不联网、不需要 docker、不动 git。
#
#   ./docgen-ci/apply-image.sh <path/to/docgen-arm64.rtar>      # 或旧的 .tar.gz，都认
#
# 为什么需要：镜像由 CI 构建、tar 是下载回来的，三份数据必须一致 ——
# ① assets/rootfs/docgen-arm64.rtar ② 同目录 .sha256 ③ bundled_rootfs.dart 的
# _expectedSha256 / _expectedBytes。①③ 不一致时 BundledRootfs 会把好镜像判成
# checksum mismatch，或（常量还是占位值时）让完整性校验整段失效。手工算 sha 必错。
# 退出码: 0 成功 / 1 校验或回写失败 / 2 用法错误
set -euo pipefail
# 落地后的资产名**故意不叫 .tar.gz**：aapt/AGP 对 assets 下 `*.gz` 有特殊处理，
# 会把 docgen-arm64.tar.gz 改名成 docgen-arm64.tar 并把 gzip 解开（实测 mergeReleaseAssets
# 的 merger.xml 里就记着 `name="rootfs/docgen-arm64.tar" path="...docgen-arm64.tar.gz"`）。
# 结果是 APK 里躺一个 227MB 裸 tar、62MB 的压缩包反而不存在，BundledRootfs.assetPath 找不到。
# 换成 .rtar（内容是 gzip tar，名字不带 .gz）即可绕过，体积和 openFd 零拷贝都保住。
TAR_NAME='docgen-arm64.rtar'
ABS_MIN=$((1048576)); ABS_MAX=$((1048576 * 200))       # 硬拒：明显不是镜像（防 .sha256 / 半截下载）
SOFT_MIN=$((1048576 * 30)); SOFT_MAX=$((1048576 * 90)) # 只警告（实测基线 48.3MB）
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/android/app/src/main/assets/rootfs"
DART="$ROOT/lib/core/services/sandbox/bundled_rootfs.dart"
die() { local c="$1"; shift; printf '✗ %s\n' "$*" >&2; exit "$c"; }
mb() { awk -v b="$1" 'BEGIN{printf "%.1f", b/1048576}'; }
usage() {
  cat <<'EOF'
把 CI 下载的 docgen-arm64.tar.gz 装进 android/app/src/main/assets/rootfs/docgen-arm64.rtar，
并回写 lib/core/services/sandbox/bundled_rootfs.dart 的 _expectedSha256 / _expectedBytes。
（源文件叫 .tar.gz，落地改叫 .rtar：aapt 会把 assets 下的 .gz 改名并解压，见脚本内注释）
用法:   ./docgen-ci/apply-image.sh <path/to/docgen-arm64.tar.gz>
示例:   ./docgen-ci/apply-image.sh ~/Downloads/docgen-arm64-v3/docgen-arm64.tar.gz
步骤:   ① 检查源文件（存在/非空/体积合理/gzip 魔数 1f 8b）② 有兄弟 .sha256 就比对下载完整性
        ③ 拷进 assets ④ 重算 sha256 并写 .sha256 ⑤ 回写 Dart 两个常量 ⑥ 打印下一步命令
退出码: 0 成功 / 1 校验或回写失败 / 2 用法错误
EOF
}
[ "$#" -ge 1 ] || { usage >&2; exit 2; }
case "$1" in -h|--help) usage; exit 2 ;; esac
[ "$#" -eq 1 ] || { echo "✗ 只接受一个参数，收到 $# 个" >&2; usage >&2; exit 2; }
SRC="$1"

echo "==> [1/6] 检查源文件"
[ -e "$SRC" ] || die 1 "源文件不存在: $SRC —— 下一步: 确认 artifact 已解压、路径没打错（Git Bash 写 /d/xxx 或 'C:/xxx'）"
[ -f "$SRC" ] || die 1 "不是普通文件（是目录？）: $SRC —— 下一步: 参数要指向 artifact 里的 docgen-arm64.tar.gz 本身"
SIZE="$(wc -c < "$SRC" | tr -d ' \t')"
[ "$SIZE" -gt 0 ] || die 1 "源文件 0 字节，下载没成功 —— 下一步: 重新从 Actions artifact 下载"
if [ "$SIZE" -lt "$ABS_MIN" ] || [ "$SIZE" -gt "$ABS_MAX" ]; then
  die 1 "体积 $(mb "$SIZE")MB（$SIZE bytes）明显不对（合理区间 1~200MB，基线 48.3MB）—— 下一步: 多半是把 .sha256（文本文件）或半截下载当成了镜像，重新下载 artifact"
fi
{ [ "$SIZE" -ge "$SOFT_MIN" ] && [ "$SIZE" -le "$SOFT_MAX" ]; } ||
  echo "  ! 体积 $(mb "$SIZE")MB 偏离基线 48.3MB（30~90MB 之外），继续，但请确认没传错文件" >&2
echo "  ok  $SIZE bytes"
echo "==> [2/6] 校验 gzip 魔数"
MAGIC="$(od -An -tx1 -N2 "$SRC" | tr -d ' \n')"
[ "$MAGIC" = '1f8b' ] || die 1 "前两字节是 '$MAGIC'，不是 gzip 魔数 1f 8b —— 下一步: 这不像 .tar.gz，确认下载的是 docgen-arm64.tar.gz 而不是 docgen-arm64.tar.gz.sha256"
echo "  ok  1f 8b（gzip）"
echo "==> [3/6] 比对下载完整性"
SRC_SHA="$(sha256sum "$SRC" | cut -d' ' -f1)"
if [ -f "$SRC.sha256" ]; then
  EXP="$(awk 'NR==1{print $1}' "$SRC.sha256" | tr 'A-Z' 'a-z')"
  [ "$EXP" = "$SRC_SHA" ] || die 1 "下载不完整：expected=$EXP got=$SRC_SHA（对照 $SRC.sha256）—— 下一步: 重新下载 artifact，被截断的文件不要拿去打包"
  echo "  ok  与 .sha256 一致"
else
  echo "  · 未找到 $SRC.sha256，跳过下载完整性比对"
fi
echo "==> [4/6] 落地到 assets"
mkdir -p "$OUT"; DST="$OUT/$TAR_NAME"
if [ -f "$DST" ] && [ "$SRC" -ef "$DST" ]; then
  echo "  · 源文件就是目标文件，跳过拷贝"
else
  cp -f "$SRC" "$DST"
fi
SHA="$(sha256sum "$DST" | cut -d' ' -f1)"
BYTES="$(wc -c < "$DST" | tr -d ' \t')"
printf '%s  %s\n' "$SHA" "$TAR_NAME" > "$DST.sha256"   # 格式与 build-image.sh 一致
echo "  ok  $TAR_NAME  $(mb "$BYTES")MB / $BYTES bytes；$TAR_NAME.sha256 已写"
echo "==> [5/6] 回写 Dart 常量"
PY="$(command -v python3 || command -v python || true)"
[ -f "$DART" ] || die 1 "找不到 $DART —— 确认本脚本位于仓库的 docgen-ci/ 下（按脚本自身位置定位仓库根）"
[ -n "$PY" ] || die 1 "没找到 python3/python，无法安全回写常量。不要用 sed 凑：_expectedSha256 的声明跨两行
  （= 后面换行），sed 逐行匹配不到；且替换 0 处时 sed 退出码仍是 0 —— 会静默把完整性校验关掉
  （build-image.sh 正是因此删掉了回写）。请手动改 $DART 两处:
    _expectedSha256 -> $SHA
    _expectedBytes  -> $BYTES
  （_checksumUnset 必须保持 64 个 0，不要动。）"
"$PY" - "$DART" "$SHA" "$BYTES" <<'PY'
import re, sys

path, sha, nbytes = sys.argv[1], sys.argv[2], sys.argv[3]
ZERO = '0' * 64
# 三个正则都按**标识符名**定位；re.S 让 \s 跨过换行（声明是 `= ` 后换行）。
# 为什么不能"把 64 个 0 换成新 sha"：_expectedSha256 和 _checksumUnset 的占位值是
# 同一个字面量，全局替换会把哨兵一起改掉，`_expectedSha256 != _checksumUnset` 就恒真/恒假。
RE_SHA = re.compile(r"(_expectedSha256\s*=\s*')([0-9a-f]{64})(')", re.S)
RE_BYTES = re.compile(r"(_expectedBytes\s*=\s*)(\d+)(\s*;)", re.S)
RE_UNSET = re.compile(r"(_checksumUnset\s*=\s*')([0-9a-f]{64})(')", re.S)

def die(msg):
    sys.stderr.write('✗ %s\n' % msg)
    sys.exit(1)
with open(path, 'rb') as fh:   # 按字节读写：文件含中文注释，文本模式在 Windows 上会改行尾
    text = fh.read().decode('utf-8')
for regex, name in ((RE_SHA, '_expectedSha256'), (RE_BYTES, '_expectedBytes'), (RE_UNSET, '_checksumUnset')):
    if not regex.search(text):  # 命不中 = 结构变了（脚本过时），不是"已是最新值"，不能宽容跳过
        die('在 %s 里找不到 %s 的声明 —— 下一步: 它被改名/改格式了，看一眼那几行再同步本脚本的正则' % (path, name))
new = RE_SHA.sub(lambda m: m.group(1) + sha + m.group(3), text, count=1)
new = RE_BYTES.sub(lambda m: m.group(1) + nbytes + m.group(3), new, count=1)
# 写前自检：五条全过才落盘，绝不写一半
bad = [msg for ok, msg in (
    (RE_SHA.search(new).group(2) == sha, '_expectedSha256 没变成新值'),
    (RE_BYTES.search(new).group(2) == nbytes, '_expectedBytes 没变成新值'),
    (RE_UNSET.search(new).group(2) == ZERO, '_checksumUnset 被改了，必须保持 64 个 0'),
    (sha in new, '新 sha 没出现在文件里'),
    (len(new.splitlines()) == len(text.splitlines()), '行数变了，替换动到了声明之外'),
) if not ok]
if bad: die('回写自检失败，文件未写入:\n  - ' + '\n  - '.join(bad))
if new == text:
    print('  · 两个常量已是目标值（幂等，未改动文件）')
else:
    with open(path, 'wb') as fh:
        fh.write(new.encode('utf-8'))
    print('  ok  _expectedSha256 / _expectedBytes 已回写（_checksumUnset 未动）')
PY
cat <<EOF
==> [6/6] 完成
  asset : android/app/src/main/assets/rootfs/$TAR_NAME
  体积  : $(mb "$BYTES") MB ($BYTES bytes)
  sha256: $SHA

下一步：
  flutter build apk --release --split-per-abi --target-platform android-arm64

（--split-per-abi 不能省：build.gradle.kts 的 abiFilters 列了三个 ABI，
只写 --target-platform 会被它覆盖成 fat APK；两个一起用才只出 arm64-v8a 一个包。）

打包后确认 APK 里含 assets/rootfs/$TAR_NAME（unzip -l xxx.apk | grep rootfs）。
提醒：镜像升级要把镜像版本号 +1，checkForUpdate() 靠它判断要不要更新。
EOF
