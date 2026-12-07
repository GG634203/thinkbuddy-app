# 字体（可选，默认不放进镜像）

PDF 是三种格式里唯一**必须有字体文件**的：
docx 只写字体名，由 Word/WPS 自己去找；pptx 同理；
fpdf2 出 PDF 必须把 TTF/TTC 子集嵌进文件，没有字体就是满页方框或直接报错。

所以 `render_pdf.py` 的策略是：**找不到就失败（退出码 3），不降级成方框。**

## 查找顺序

`render_pdf.py` 的 `FONT_DIRS`，从上到下：

| 顺序 | 位置 | 体积成本 | 说明 |
|---|---|---|---|
| 1 | 环境变量 `DOCGEN_FONT` | 0 | 调试/特殊 ROM 用，不作默认 |
| 2 | 本目录（`assets/skills/documents/fonts/`） | +2~11MB | 只有发布档"带字体保险"时才存在 |
| 3 | 镜像 `/usr/share/fonts/truetype`、`/usr/share/fonts` | 0 | L3 装过 `fonts-noto-cjk` 就有 |
| 4 | **`/system/fonts`（宿主绑定）** | **0** | 主力路径，见下 |
| 5 | `C:/Windows/Fonts` | 0 | 仅本地开发，guest 里不存在，白跑一次 `isdir` |

## 为什么主力是第 4 项

`ProotCommand.kt` 只需要多一行：

```kotlin
argv += listOf("-b", "/system/fonts")
```

任何能正常显示中文的 Android 设备，`/system/fonts` 里必然有 CJK 字体
（否则系统 UI 自己就是方框）。常见的有：

- `NotoSansCJK-Regular.ttc`（AOSP 原生）
- `NotoSansSC-Regular.otf` / `.ttf`（部分 OEM）
- `DroidSansFallback.ttf`（老 ROM）

TTC 也能用：fpdf2 走 fonttools，取第 0 个 face。本地已用 `msyh.ttc` 验证过能正常嵌入。

## 如果要放字体进本目录

只有两种情况需要：

1. 发布档做"字体保险"——某些精简 ROM 把 `/system/fonts` 裁得只剩 Latin，
   PDF 会稳定失败。此时在镜像里塞一个子集字体（`build-image.sh --with-font`）。
2. 需要统一观感——不想让用户的 PDF 一半设备是思源、一半是雅黑。

放的时候只放一个，命名必须是下面之一（`FONT_NAMES` 精确匹配）：

- `NotoSansSC-Regular.ttf`
- `SourceHanSansSC-Regular.ttf`
- `NotoSansCJKsc-Regular.ttf`
- `NotoSansCJK-Regular.ttc`
- `DroidSansFallback.ttf`

**授权注意**：Noto / 思源是 OFL，可随包分发；`simhei.ttf`（黑体）、
`msyh.ttc`（微软雅黑）**不可分发**，只能在本地开发时用 `DOCGEN_FONT` 指过去。

## 子集化（把 10MB 压到 2~3MB）

```bash
# 把要保留的字符写进一个文本文件（这里取整个 CJK 基本区 + ASCII）
python3 - <<'PY'
chars = ''.join(chr(c) for c in range(0x4e00, 0xa000))
chars += ''.join(chr(c) for c in range(0x20, 0x7f))
chars += '　、。，．·；：？！…—～《》〈〉「」『』（）【】〔〕'
open('/tmp/keep.txt', 'w', encoding='utf-8').write(chars)
PY

pyftsubset NotoSansSC-Regular.ttf \
  --text-file=/tmp/keep.txt \
  --output-file=NotoSansSC-subset.ttf \
  --no-hinting --desubroutinize --drop-tables+=DSIG --layout-features='*'

mv NotoSansSC-subset.ttf NotoSansSC-Regular.ttf   # 文件名必须是 FONT_NAMES 里的
```

实测：SimHei 从 9.7MB → 7.0MB（全 20902 个汉字）；只保留 GB2312 的 6763 字可到 2.5MB 左右。
**不建议**只留 GB2312——生僻字（人名、地名）会变成 .notdef 空框，这比字体大几 MB 更难解释。
