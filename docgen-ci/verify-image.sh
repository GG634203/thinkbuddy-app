#!/usr/bin/env bash
# 解压自检：把产出的 tar.gz 解到临时目录，检查"解压即用"的四个硬条件。
# 这一步不依赖 docker，只验证 tar 本身——因为用户设备上做的就是这件事。
set -euo pipefail

TAR="${1:?usage: verify-image.sh <path/to/docgen-arm64.tar.gz>}"
[ -f "$TAR" ] || { echo "missing $TAR" >&2; exit 2; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
D="$TMPD/rootfs"
mkdir -p "$D"

echo "  -> 解压到 $D"
tar -xzf "$TAR" -C "$D"

fail=0
chk() { if eval "$2"; then echo "  [ok]   $1"; else echo "  [FAIL] $1"; fail=1; fi; }

# ① RootfsInfo.inspect 的硬校验：/bin/sh 可执行、小端 ELF
chk "/bin/sh 存在且可执行"      "[ -x '$D/bin/sh' ]"
chk "/bin/sh 是 ELF"            "head -c4 '$D/bin/sh' | grep -q ELF"

# ② python3 可执行（PRoot 里靠 mode 位，解压丢了就废）
chk "python3 存在且可执行"      "[ -x '$D/usr/bin/python3' ] || [ -x '$D/usr/local/bin/python3' ]"

# ③ 五个库文件真的在（按 import 路径查，不靠 pip list）
chk "python-docx 落地"          "ls '$D'/usr/local/lib/python3*/dist-packages/docx >/dev/null 2>&1"
chk "python-pptx 落地"          "ls '$D'/usr/local/lib/python3*/dist-packages/pptx >/dev/null 2>&1"
chk "fpdf2 落地"                "ls '$D'/usr/local/lib/python3*/dist-packages/fpdf >/dev/null 2>&1"
chk "lxml(so) 落地"             "ls '$D'/usr/local/lib/python3*/dist-packages/lxml/etree*.so >/dev/null 2>&1"
chk "Pillow 落地"               "ls '$D'/usr/local/lib/python3*/dist-packages/PIL >/dev/null 2>&1"

# ④ os-release 必须还在，否则 inspect 会判成 distro=custom（方案 §5.5.6）
chk "/etc/os-release 存在"      "[ -f '$D/etc/os-release' ]"
chk "os-release 有 ID"          "grep -q '^ID=' '$D/etc/os-release'"

# ⑤ 没有残留的 apt 索引（体积白占）
chk "apt lists 已清"            "[ ! -d '$D/var/lib/apt/lists' ] || [ -z \"\$(ls -A '$D/var/lib/apt/lists' 2>/dev/null)\" ]"

SIZE=$(du -sm "$D" | cut -f1)
echo "  -> 解压后占用 ${SIZE}MB（设备上按这个数字算存储预检）"
if [ "$SIZE" -gt 400 ]; then
  echo "  [warn] 解压后 >400MB，低端机存储预检要相应调高"
fi

[ "$fail" -eq 0 ] || { echo "  !! 自检失败，不要发版" >&2; exit 1; }
echo "  -> 自检通过"
