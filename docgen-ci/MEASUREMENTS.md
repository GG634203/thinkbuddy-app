# 体积实测（2026-12-07，无 Docker 环境）

方案里写的"70–100MB"是估算。这里是**实测**，结论差了一倍——所以先看数字，再改决策。

## 1. 方法和局限（先说清楚能信到什么程度）

本机没有 Docker、WSL 被安全策略拦住，所以用 `assemble_measure.py` 在 Windows 上"手工拼"一个 arm64 rootfs：

1. 拉 `ubuntu-base-24.04.3-base-arm64.tar.gz`（官方 28.5MB）
2. 从 `ports.ubuntu.com` 拉 python3 运行所需的 25 个 `.deb`（8.1MB + 补充 4.4MB），解 `data.tar.zst` 铺进去
3. 把 `pip download --platform manylinux_2_28_aarch64 --python-version 3.12` 拿到的 arm64 wheel 解到 `/usr/local/lib/python3.12/dist-packages`
4. 按 Dockerfile 的同一套规则裁剪
5. `tar -cf - . | gzip -9`

**能信的**：文件内容齐全、体积量级、各组件占比。
**不能信的**：这个 tar **不是可运行镜像**——Windows 落盘丢软链（`/bin → usr/bin`）和权限位，`/bin/sh` 变 644。功能验证必须回 Docker/CI。
另外没跑 deb 的 postinst（python3 的 postinst 只做 pyc 编译，影响 <1MB）。

## 2. 结果

| 项目 | 体积 |
|---|---|
| **全量（docx + pptx + pdf）gzip -9** | **48.3 MB** |
| 全量解压后 | 207.4 MB |
| **精简档（去掉 fpdf2/fontTools/Pillow，只留 docx+pptx）** | **42.0 MB** |
| ubuntu-base arm64 原包 | 28.5 MB |
| python3 依赖链（25 个 deb） | 12.5 MB 下载 / ~40 MB 装后 |

**方案里的 70–100MB 估算是错的，实际约 48MB。** 差在三点：base 只有 28.5MB、python3 闭包只有 40MB 装后、wheel 只有 16.3MB（解压 59.8MB）。

### 结论对决策的影响

| 原决策 | 实测后 |
|---|---|
| APK +70~100MB，>85MB 要发分档 | **+48MB，不需要分档** |
| PDF 档（fpdf2+fontTools+Pillow）成本高，考虑拆成"精简档/完整档" | **PDF 只多 5.2MB**（48.3 − 42.0），拆档毫无意义，三格式一起发 |
| 只有 arm64，v7a 走 CDN | 不变（三 ABI 叠加仍是 3 倍） |

## 3. 两个反直觉的发现

### 3.1 wheel 里混进了 C 源码

`fontTools` 的 manylinux wheel 把 Cython 生成的 `.c` 和 `.h` 一起打进去了：

```
fontTools 解压后 28.5MB，其中
  varLib/        8.97MB
  misc/          7.12MB
  ...
  纯 C 源码 .c    7.94MB   ← 死重
  .h 头文件        0.68MB   ← 死重
```

删掉后 fontTools 从 28.5MB → 20.9MB。**Dockerfile 已加 `find ... -name '*.c' -delete`。**

### 3.2 只有 10 个 fontTools 子包是真正需要的

用"跑一次真实 PDF 渲染，然后看 `sys.modules` 里有哪些 `fontTools.*`"实测得出（不是猜）：

加载的：`agl cffLib colorLib config designspaceLib encodings feaLib misc otlLib pens subset svgLib ttLib unicode unicodedata varLib`
未加载的：`qu2cu cu2qu voltLib ufoLib mtiLib t1Lib ttx tfmLib afmLib fontBuilder`

删掉未加载的再省 5.7MB。Dockerfile 里对应一段，并跟了一个 **import 断言**（15 个模块 + 5 个库），少一个就在 build 期失败，而不是发版后在用户手机上 exit 3。

> 注意 `svgLib` 看着无关，其实 fpdf2 在 import 阶段就用了（`fpdf/svg.py`），不能删。这就是为什么不能凭"名字像没用"来删包。

## 4. arm64 wheel 可解析性（顺带验证的第一大风险）

```
pip download --only-binary=:all: --python-version 3.12 --implementation cp --abi cp312 \
  --platform manylinux_2_28_aarch64 --platform manylinux2014_aarch64 --platform manylinux_2_17_aarch64
```

| wheel | 压缩 | 解压 |
|---|---|---|
| fonttools-4.69.1-cp312-…aarch64 | 6.49 MB | 28.71 MB |
| lxml-5.3.0-cp312-…aarch64 | 4.52 MB | 10.47 MB |
| pillow-10.4.0-cp312-…aarch64 | 4.17 MB | 15.96 MB |
| python_pptx-1.0.2-py3-none-any | 0.45 MB | 1.23 MB |
| python_docx-1.1.2-py3-none-any | 0.23 MB | 1.46 MB |
| fpdf2-2.7.9-py2.py3-none-any | 0.20 MB | 0.85 MB |
| xlsxwriter / typing_extensions / defusedxml | 0.24 MB | 1.12 MB |
| **合计** | **16.31 MB** | **59.81 MB** |

**五个包 + 四个传递依赖全都有 arm64 预编译 wheel，零源码编译。** 方案里"lxml 要现场编译"的风险不存在。

## 5. 还需 CI 复核的三件事

1. **`/bin/sh` 与 `/etc/os-release` 是否正常**（Windows 组装丢软链，只有真 docker export 才能验）
2. **`render.py --selftest` 在 arm64 上真跑**（本机 arm64 二进制跑不了）
3. **最终 gzip 是否落在 45–52MB**：Windows 组装缺 pyc 之外的少量元数据、以及 deb postinst 产物，CI 结果可能高出 2–4MB

复核命令就是 `./build-image.sh arm64 1`，脚本已内置 60MB/80MB 两道闸。
