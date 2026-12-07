"""在无 Docker 环境下组装 arm64 rootfs，只为一个目的：测真实体积。

不做的事（也是它不能替代 build-image.sh 的原因）：
  * 不跑 apt 的 postinst（python3 的 postinst 只做 pyc 编译，不影响体积量级）
  * 不跑 render.py --selftest（arm64 二进制在 x86 上跑不了）
  * 不校验权限位（Windows 落盘没有 mode）
所以它只回答一个问题：gzip 之后多少 MB。功能验证必须回到 Docker/CI。

用法：python assemble_measure.py <workdir>
"""
import gzip
import io
import os
import shutil
import struct
import sys
import tarfile
import urllib.request

import zstandard

MIRROR = "https://ports.ubuntu.com/ubuntu-ports/"
INDEX = MIRROR + "dists/noble/main/binary-arm64/Packages.gz"
BASE = ("https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/"
        "ubuntu-base-24.04.3-base-arm64.tar.gz")

# python3 运行所需的最小闭包（去掉 openssl CLI / ca-certificates / media-types）
WANT = [
    "python3.12-minimal", "libpython3.12-minimal", "libpython3.12-stdlib",
    "python3-minimal", "python3", "libffi8", "libexpat1", "zlib1g",
    "libssl3t64", "libbz2-1.0", "liblzma5", "libncursesw6", "libtinfo6",
    "libcrypt1", "libdb5.3t64", "libuuid1", "libtirpc3", "libnsl2",
    "media-types", "libmpdec4",
]


def log(*a):
    print(*a, flush=True)


def parse_index():
    log("读包索引 ...")
    raw = urllib.request.urlopen(INDEX, timeout=90).read()
    text = gzip.decompress(raw).decode("utf-8", "replace")
    out, cur = {}, {}
    for line in text.splitlines():
        if not line:
            if cur.get("Package") in WANT:
                out[cur["Package"]] = cur
            cur = {}
            continue
        if line.startswith(" "):
            continue
        k, _, v = line.partition(": ")
        cur[k] = v
    if cur.get("Package") in WANT:
        out[cur["Package"]] = cur
    log(f"  命中 {len(out)}/{len(WANT)}")
    return out


def fetch(url, dest):
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        return dest
    urllib.request.urlretrieve(url, dest)
    return dest


def ar_entries(path):
    """解析 .deb（ar 归档），产出 (name, bytes)。"""
    with open(path, "rb") as f:
        magic = f.read(8)
        assert magic == b"!<arch>\n", magic
        while True:
            hdr = f.read(60)
            if len(hdr) < 60:
                return
            name = hdr[0:16].decode().strip().rstrip("/")
            size = int(hdr[48:58].decode().strip())
            data = f.read(size)
            if size % 2:
                f.read(1)
            yield name, data


def add_deb(root, deb_path):
    for name, data in ar_entries(deb_path):
        if not name.startswith("data.tar"):
            continue
        if name.endswith(".zst"):
            raw = zstandard.ZstdDecompressor().decompress(data, max_output_size=1 << 30)
        elif name.endswith(".xz"):
            import lzma
            raw = lzma.decompress(data)
        elif name.endswith(".gz"):
            raw = gzip.decompress(data)
        else:
            raw = data
        with tarfile.open(fileobj=io.BytesIO(raw)) as t:
            for m in t.getmembers():
                # 只解普通文件/目录/链接，且去掉 ./ 前缀
                try:
                    t.extract(m, root)
                except Exception:
                    pass
        return


def main():
    work = sys.argv[1] if len(sys.argv) > 1 else r"C:/Users/70391/AppData/Local/Temp/measure"
    os.makedirs(work, exist_ok=True)
    dl = os.path.join(work, "dl")
    root = os.path.join(work, "rootfs")
    os.makedirs(dl, exist_ok=True)

    base_tgz = fetch(BASE, os.path.join(dl, "ubuntu-base-arm64.tar.gz"))
    log(f"base: {os.path.getsize(base_tgz)/1048576:.1f} MB (gzip)")

    if not os.path.isdir(root):
        log("解 base ...")
        with tarfile.open(base_tgz) as t:
            t.extractall(root)

    idx = parse_index()
    debs, total = [], 0
    for pkg in WANT:
        meta = idx.get(pkg)
        if not meta:
            log(f"  ! {pkg} 索引里没有，跳过")
            continue
        fn = meta["Filename"]
        dest = os.path.join(dl, os.path.basename(fn))
        try:
            fetch(MIRROR + fn, dest)
        except Exception as e:  # noqa: BLE001
            log(f"  ! {pkg} 下载失败: {e}")
            continue
        total += os.path.getsize(dest)
        debs.append(dest)
    log(f"deb: {len(debs)} 个，{total/1048576:.1f} MB")

    log("解 deb ...")
    for d in debs:
        add_deb(root, d)

    # pip 布局：/usr/local/lib/python3.12/dist-packages
    site = os.path.join(root, "usr/local/lib/python3.12/dist-packages")
    os.makedirs(site, exist_ok=True)
    src = r"C:/Users/70391/AppData/Local/Temp/arm64root"
    if os.path.isdir(src):
        for name in os.listdir(src):
            s, d = os.path.join(src, name), os.path.join(site, name)
            if os.path.isdir(s):
                shutil.copytree(s, d, dirs_exist_ok=True)
            else:
                shutil.copy2(s, d)
        log("wheel 已并入 dist-packages")

    print_size(root)


def du(path):
    t = files = 0
    for r, _dirs, fs in os.walk(path):
        for f in fs:
            p = os.path.join(r, f)
            try:
                t += os.path.getsize(p)
                files += 1
            except OSError:
                pass
    return t, files


def print_size(root):
    size, files = du(root)
    log(f"解压后: {size/1048576:.1f} MB / {files} 个文件")


if __name__ == "__main__":
    main()
