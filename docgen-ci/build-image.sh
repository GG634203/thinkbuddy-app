#!/usr/bin/env bash
# 构建 Kelivo 文档能力烘焙镜像（arm64），产物直接落到安卓 assets。
#
# 用法:
#   ./build-image.sh                  # 默认 arm64, version=1
#   ./build-image.sh arm64 3          # 指定版本号（改了依赖/字体必须 +1）
#   ./build-image.sh --dry-run        # 只做前置检查 + 打印将要执行的命令
#
# 前置: docker + buildx。x86 机器构建 arm64 走 QEMU，慢（10~20 分钟）但结果正确。
#       本机没有 docker 时脚本会立刻停下并给出三条替代路径，不会产出一个假镜像。
#
# 体积基线: 48.3MB (gzip -9)，见 ci/MEASUREMENTS.md。超过 60MB 说明裁剪没生效。
set -euo pipefail

ARCH="arm64"; VER="1"; DRY=0
for a in "$@"; do
  case "$a" in
    --dry-run|-n) DRY=1 ;;
    arm64|armhf) ARCH="$a" ;;
    [0-9]*) VER="$a" ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$ROOT/../android/app/src/main/assets/rootfs"
PKG="$ROOT/../assets/skills/documents"
IMG="kelivo-docgen:${ARCH}-v${VER}"
TAR="docgen-${ARCH}.tar.gz"

case "$ARCH" in
  arm64) PLATFORM="linux/arm64" ;;
  armhf) PLATFORM="linux/arm/v7" ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 2 ;;
esac

# ---------------------------------------------------------------- 前置检查
preflight() {
  local bad=0
  if ! command -v docker >/dev/null 2>&1; then
    echo "✗ 没有 docker" >&2; bad=1
  elif ! docker info >/dev/null 2>&1; then
    echo "✗ docker 装了但 daemon 没起来（Docker Desktop 是否在运行？）" >&2; bad=1
  elif ! docker buildx version >/dev/null 2>&1; then
    echo "✗ 没有 buildx 插件（docker buildx install）" >&2; bad=1
  fi
  if [ "$bad" = 0 ] && [ "$PLATFORM" != "linux/amd64" ]; then
    if ! docker buildx ls 2>/dev/null | grep -q 'linux/arm64'; then
      echo "! buildx 没看到 arm64 支持，跨架构构建会失败或走慢速 QEMU" >&2
      echo "  （apt install qemu-user-static binfmt-support，或 docker run --privileged tonistiigi/binfmt --install arm64）" >&2
    fi
  fi
  if [ "$bad" = 1 ]; then
    cat >&2 <<'EOF'

这台机器无法构建镜像。三条可行路径，按推荐排序：

  1. 用 CI（仓库已带 .github/workflows/build-docgen-image.yml，推 tag 即出 arm64 产物）
  2. 任意一台装了 Docker 的 Linux 机器（含 WSL2），把 docgen-impl/ 整个目录拷过去跑本脚本
  3. 云构建：docker buildx build --platform linux/arm64 --push 到自己的 registry

不要在没有 docker 的机器上"想办法拼一个"——Windows/macOS 落盘会丢软链和权限位，
拼出来的 tar 看着像镜像，装到手机上 /bin/sh 不可执行，报的是 invalidRootfs。
EOF
    exit 3
  fi
}

# ---------------------------------------------------------------- 主流程
run() {
  if [ "$DRY" = 1 ]; then echo "  + $*"; return 0; fi
  "$@"
}

preflight
[ "$DRY" = 1 ] && echo "== 前置检查通过（dry-run，不实际构建）=="

if [ "$DRY" = 0 ]; then mkdir -p "$OUT"; fi
TMPD="$(mktemp -d)"
CID=""
cleanup() {
  [ -n "$CID" ] && docker rm -f "$CID" >/dev/null 2>&1 || true
  rm -rf "$TMPD"
}
trap cleanup EXIT

echo "==> [1/6] build $IMG ($PLATFORM)"
# context 是 impl 根目录，Dockerfile 在 ci/ 下：
# 这样 Dockerfile 里能直接 COPY assets/skills/documents/requirements.txt
run docker buildx build \
  --platform "$PLATFORM" \
  --build-arg VER="$VER" \
  -f "$ROOT/Dockerfile.docgen" \
  -t "$IMG" \
  --load \
  "$ROOT/.."

echo "==> [2/6] 依赖自检（build 期已断言，这里再验一次可执行路径）"
run docker run --rm --platform "$PLATFORM" "$IMG" python3 -c \
  "import docx, pptx, fpdf, lxml, PIL, fontTools.subset; print('image deps ok')"

echo "==> [3/6] 镜像内真跑一次 docx 渲染（这是 90% 风险的落点）"
run docker run --rm --platform "$PLATFORM" \
  -v "$PKG:/opt/docgen:ro" \
  "$IMG" \
  python3 /opt/docgen/render.py --selftest

if [ "$DRY" = 1 ]; then
  echo "==> [4/6] export / [5/6] 体积 / [6/6] 校验（dry-run 跳过）"
  exit 0
fi

echo "==> [4/6] export 一次到临时文件"
CID="$(docker create --platform "$PLATFORM" "$IMG")"
docker export "$CID" > "$TMPD/rootfs.tar"
RAW=$(wc -c < "$TMPD/rootfs.tar" | tr -d ' ')
gzip -9 -c "$TMPD/rootfs.tar" > "$OUT/$TAR"
GZ=$(wc -c < "$OUT/$TAR" | tr -d ' ')

echo "==> [5/6] 体积报告（基线 48.3MB）"
awk -v a="$GZ" -v b="$RAW" 'BEGIN{
  printf "    raw   %.1f MB\n    gzip  %.1f MB  (%.1f%% of raw)\n", b/1048576, a/1048576, 100*a/b
}'
if [ "$GZ" -gt $((80 * 1024 * 1024)) ]; then
  echo "    ✗ 超过 80MB：裁剪没生效。检查 Dockerfile 的 '瘦身' 段是否被执行" >&2
  exit 4
elif [ "$GZ" -gt $((60 * 1024 * 1024)) ]; then
  echo "    ! 超过 60MB（基线 48.3MB）：可能有新依赖被拉进来，先 diff requirements" >&2
elif [ "$GZ" -lt $((40 * 1024 * 1024)) ]; then
  echo "    ! 小于 40MB：不太可能，确认 render.py --selftest 真的过了" >&2
fi

echo "==> [6/6] 解压自检 + 校验和"
"$ROOT/verify-image.sh" "$OUT/$TAR"
SHA=$(sha256sum "$OUT/$TAR" | cut -d' ' -f1)
printf '%s  %s\n' "$SHA" "$TAR" > "$OUT/$TAR.sha256"

# Dart 常量是唯一的防篡改保险，构建时自动同步，避免人手抄错
DART="$ROOT/../lib/core/services/sandbox/bundled_rootfs.dart"
if [ -f "$DART" ]; then
  sed -i.bak -E "s|(static const String _expectedSha256 = ')[0-9a-f]*(';)|\\1${SHA}\\2|" "$DART"
  sed -i.bak -E "s|(static const int _expectedBytes = )[0-9]+(;)|\\1${GZ}\\2|" "$DART"
  rm -f "$DART.bak"
  echo "    -> 已回写 bundled_rootfs.dart"
fi

cat <<EOF

完成。
  asset : android/app/src/main/assets/rootfs/$TAR
  sha256: $SHA
  体积  : $GZ bytes ($(awk -v a="$GZ" 'BEGIN{printf "%.1f", a/1048576}') MB)

提醒：镜像升级必须 VER+1，否则 checkForUpdate() 认不出来。
EOF
