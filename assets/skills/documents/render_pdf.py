"""pdf 渲染器（fpdf2）。

选 fpdf2 而不是 reportlab/weasyprint 的原因：
  * reportlab 的 CJK 要额外打字体包，中文字体嵌入 API 很别扭；
  * weasyprint 依赖 cairo/pango 原生库，PRoot 里基本装不上；
  * fpdf2 是纯 Python，只要有一个 TTF 就能出中文，且没有 HTML 引擎依赖。

字体是唯一的外部依赖：需要 assets/skills/documents/fonts/ 下有一个 CJK TTF。
没有字体时**不静默降级成方框**——直接抛错，让上层提示"修复环境"。
"""
from __future__ import annotations

import os

from fpdf import FPDF
from fpdf.enums import XPos, YPos

HERE = os.path.dirname(os.path.abspath(__file__))

# 查找顺序 = 体积顺序，也 = 可靠性倒序：
#   1) DOCGEN_FONT 显式指定（调试/特殊 ROM 用）
#   2) 镜像自带 fonts/（如果发布档打了"字体保险"）
#   3) 镜像 /usr/share/fonts（L3 装过 fonts-noto-cjk 就有）
#   4) 宿主 /system/fonts —— ProotCommand 用 -b 绑进来的 Android 系统字体。
#      （proot 的 -b 没有只读选项，但 guest 内无 root，改不动系统字体）
#      任何能显示中文的 Android 设备必然有，0 字节成本，所以放进来当主力。
FONT_DIRS = [
    os.path.join(HERE, "fonts"),
    "/skills/documents/fonts",
    "/usr/share/fonts/truetype",
    "/usr/share/fonts",
    "/system/fonts",
    # 仅本地开发用；guest 里这些路径不存在，白跑一次 isdir 而已
    "C:/Windows/Fonts",
]

# 先精确名，再模糊匹配。ttc 也能用——fpdf2 走 fonttools，取第 0 个 face
FONT_NAMES = [
    "NotoSansSC-Regular.ttf",
    "SourceHanSansSC-Regular.ttf",
    "NotoSansCJKsc-Regular.ttf",
    "NotoSansCJK-Regular.ttc",     # Android /system/fonts 的标准名
    "DroidSansFallback.ttf",
    "simhei.ttf",
    "msyh.ttc",
]

_FUZZY = ("cjk", "hans", "hei", "fallback", "msyh", "sourcehan")
_MAGIC = (b"\x00\x01\x00\x00", b"true", b"ttcf", b"OTTO")


def _plausible(path):
    """毫秒级预筛：0 字节占位、空壳、非字体文件直接跳过。

    这里**不做** add_font 试加载——大字体解析一次要几百毫秒到几秒，
    在手机上挨个试会拖慢首次出 PDF。真加载放到 render() 里做，
    失败了再换下一个候选。
    """
    try:
        if os.path.getsize(path) < 64 * 1024:
            return False
        with open(path, "rb") as f:
            head = f.read(4)
    except OSError:
        return False
    return head in _MAGIC


def _font_candidates():
    """按优先级产出候选路径（已过 _plausible），去重。"""
    seen = set()
    override = os.environ.get("DOCGEN_FONT")
    ordered = [override] if override else []
    for d in FONT_DIRS:
        if not os.path.isdir(d):
            continue
        for name in FONT_NAMES:
            ordered.append(os.path.join(d, name))
        try:
            names = sorted(os.listdir(d))
        except OSError:
            names = []
        for fn in names:
            low = fn.lower()
            if not (low.endswith(".ttf") or low.endswith(".ttc")):
                continue
            if any(k in low for k in _FUZZY):
                ordered.append(os.path.join(d, fn))
    for p in ordered:
        if not p or p in seen:
            continue
        seen.add(p)
        if os.path.isfile(p) and _plausible(p):
            yield p


def _find_font():
    """只要第一个可用候选路径，找不到返回 None。真加载在 render() 里做。"""
    for p in _font_candidates():
        return p
    return None


class _Doc(FPDF):
    footer_text = ""

    def footer(self):
        if not self.footer_text:
            return
        self.set_y(-15)
        self.set_font(self._font_family, "", 8)
        self.set_text_color(120, 120, 120)
        self.cell(0, 8, f"第 {self.page_no()} 页", align="C")


def _rgb(hexstr, default=(34, 34, 34)):
    h = (hexstr or "").lstrip("#")
    if len(h) != 6:
        return default
    return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def _runs_text(pdf, runs, base_pt, theme):
    """fpdf2 没有"run"概念，用 write() 逐段写，靠 set_font 切换样式。"""
    for r in runs:
        bold = bool(r.get("b"))
        if r.get("code"):
            pdf.set_font(theme["_mono_family"], "", base_pt - 0.5)
            pdf.set_text_color(*_rgb(theme["primary"]))
        else:
            pdf.set_font(theme["_font_family"], "B" if bold else "", base_pt)
            pdf.set_text_color(*_rgb(theme["text"]))
        pdf.write(base_pt * 0.62, r["t"])
    pdf.ln(base_pt * 0.62 * 0.6)


def render(doc_ir, out_path):
    theme = dict(doc_ir["theme"])
    meta = doc_ir["meta"]

    pdf = _Doc(format="A4", unit="mm")
    pdf.set_margins(20, 20, 20)
    pdf.set_auto_page_break(True, margin=20)

    # 真加载：第一个能 add_font 成功的候选胜出。ROM 上的 ttc 空壳、
    # 半截下载的字体都会在这里被换掉，而不是产出一份全方框的 PDF。
    family = "cjk"
    font_path, errors = None, []
    for cand in _font_candidates():
        try:
            pdf.add_font(family, "", cand)
        except Exception as e:                       # noqa: BLE001
            errors.append(f"{cand}: {type(e).__name__}")
            continue
        font_path = cand
        break
    if font_path is None:
        # 明确失败，不降级成空白方块。code=3，Dart 侧提示修环境而不是重试。
        raise RuntimeError(
            "缺少可用的中文字体：已查找 " + ", ".join(FONT_DIRS) + "；"
            "请确认 /system/fonts 已绑定进沙箱，或用 DOCGEN_FONT 指定一个 TTF/TTC"
            + (("；尝试记录：" + "; ".join(errors[:4])) if errors else "")
        )

    # 粗体：没有独立字体文件时 fpdf2 会做描边伪粗，观感可接受
    try:
        pdf.add_font(family, "B", font_path)
    except Exception:                                # noqa: BLE001
        pass
    pdf._font_family = family
    pdf.footer_text = meta.get("title", "")

    mono_path = font_path                         # 等宽用同一个，中文本来也没有等宽
    pdf.add_font("mono", "", mono_path)
    theme["_font_family"] = family
    theme["_mono_family"] = "mono"

    primary = _rgb(theme["primary"])
    muted = _rgb(theme["muted"])
    head_sizes = {1: 18, 2: 14, 3: 12, 4: 11}
    body = 10.5

    # 封面标题
    if meta.get("title"):
        pdf.add_page()
        pdf.ln(40)
        pdf.set_font(family, "B", 22)
        pdf.set_text_color(*primary)
        pdf.multi_cell(0, 10, meta["title"], align="C",
                       new_x=XPos.LMARGIN, new_y=YPos.NEXT)
        if meta.get("author"):
            pdf.ln(4)
            pdf.set_font(family, "", 11)
            pdf.set_text_color(*muted)
            pdf.multi_cell(0, 7, meta["author"], align="C",
                           new_x=XPos.LMARGIN, new_y=YPos.NEXT)
        pdf.add_page()
    else:
        pdf.add_page()

    for b in doc_ir["blocks"]:
        t = b["type"]

        if t == "heading":
            lvl = b["level"]
            pdf.ln(4 if lvl <= 2 else 2)
            pdf.set_font(family, "B", head_sizes[lvl])
            pdf.set_text_color(*(primary if lvl <= 2 else _rgb(theme["text"])))
            pdf.multi_cell(0, head_sizes[lvl] * 0.55, b["text"],
                           new_x=XPos.LMARGIN, new_y=YPos.NEXT)
            pdf.ln(1.5)

        elif t == "paragraph":
            pdf.set_font(family, "", body)
            _runs_text(pdf, b["runs"], body, theme)
            pdf.ln(1)

        elif t == "quote":
            pdf.set_fill_color(245, 247, 250)
            x = pdf.get_x()
            pdf.set_x(x + 3)
            pdf.set_font(family, "", body)
            pdf.set_text_color(*muted)
            pdf.multi_cell(0, 6, "".join(r["t"] for r in b["runs"]), fill=True,
                           new_x=XPos.LMARGIN, new_y=YPos.NEXT)
            pdf.set_text_color(*_rgb(theme["text"]))
            pdf.ln(2)

        elif t == "bullets":
            for it in b["items"]:
                indent = 4 + 4 * it["level"]
                pdf.set_x(20 + indent)
                mark = f"{indent // 4}." if b.get("ordered") else "•"
                pdf.set_font(family, "", body)
                pdf.cell(5, 6, mark)
                _runs_text(pdf, it["runs"], body, theme)
            pdf.ln(1)

        elif t == "code":
            pdf.set_fill_color(246, 248, 250)
            pdf.set_font("mono", "", 9)
            pdf.set_text_color(36, 41, 47)
            pdf.multi_cell(0, 5, b["text"], fill=True,
                           new_x=XPos.LMARGIN, new_y=YPos.NEXT)
            pdf.set_text_color(*_rgb(theme["text"]))
            pdf.ln(2)

        elif t == "table":
            _table(pdf, b, theme, family)
            pdf.ln(3)

        elif t == "kpi":
            _kpi(pdf, b, theme, family)

        elif t == "image":
            if os.path.isfile(b["path"]):
                pdf.ln(2)
                try:
                    pdf.image(b["path"], w=b["widthMm"])
                except Exception:                    # noqa: BLE001
                    pdf.set_font(family, "", 9)
                    pdf.set_text_color(*muted)
                    pdf.multi_cell(0, 5, f"[图片无法解码：{b['path']}]",
                                   new_x=XPos.LMARGIN, new_y=YPos.NEXT)
                if b.get("caption"):
                    pdf.set_font(family, "", 8.5)
                    pdf.set_text_color(*muted)
                    pdf.multi_cell(0, 5, b["caption"], align="C",
                                   new_x=XPos.LMARGIN, new_y=YPos.NEXT)
            else:
                pdf.set_font(family, "", 9)
                pdf.set_text_color(*muted)
                pdf.multi_cell(0, 5, f"[图片缺失：{b['path']}]",
                               new_x=XPos.LMARGIN, new_y=YPos.NEXT)

        elif t == "pageBreak":
            pdf.add_page()

        elif t == "toc":
            # fpdf2 没有域，也没法两遍排版（内容流已经写了）。
            # 这里只标注一句，不假装有目录 —— 假装比没有更糟。
            pdf.set_font(family, "", 9)
            pdf.set_text_color(*muted)
            pdf.multi_cell(0, 5, "（PDF 版不生成目录；需要目录请导出 Word）",
                           new_x=XPos.LMARGIN, new_y=YPos.NEXT)
            pdf.set_text_color(*_rgb(theme["text"]))
            pdf.ln(2)

    pdf.output(out_path)
    return out_path


def _table(pdf, b, theme, family):
    import ir

    header, rows = b["header"], b["rows"]
    grid = [header] + rows
    ncols = b.get("ncols") or len(header)
    width = (210 - 40) / max(1, ncols)

    pdf.set_font(family, "", 9)
    pdf.set_draw_color(200, 205, 212)
    pdf.set_line_width(0.2)

    # 表头
    pdf.set_fill_color(*_rgb(theme["tableHeaderFill"]))
    pdf.set_text_color(*_rgb(theme["primary"]))
    pdf.set_font(family, "B", 9)
    for c in header:
        pdf.cell(width * c["colspan"], 8, c["text"], border=1, align="C", fill=True)
    pdf.ln(8)

    pdf.set_font(family, "", 9)
    pdf.set_text_color(*_rgb(theme["text"]))
    for row in rows:
        # 简单行（无合并）走快路径；有合并时按 colspan 累加宽度
        if all(c["colspan"] == 1 and c["rowspan"] == 1 for c in row):
            for c in row:
                pdf.cell(width, 7, c["text"], border=1)
        else:
            for c in row:
                pdf.cell(width * c["colspan"], 7, c["text"], border=1)
        pdf.ln(7)


def _kpi(pdf, b, theme, family):
    items = b["items"][:3]
    if not items:
        return
    w = (210 - 40) / len(items)
    y0 = pdf.get_y()
    for i, it in enumerate(items):
        x = 20 + i * w
        pdf.set_xy(x, y0)
        pdf.set_fill_color(*_rgb(theme["tableHeaderFill"]))
        pdf.cell(w - 2, 20, "", border=0, fill=True)
        pdf.set_xy(x + 2, y0 + 3)
        pdf.set_font(family, "B", 15)
        pdf.set_text_color(*_rgb(theme["primary"]))
        pdf.cell(w - 4, 7, it["value"], align="C")
        pdf.set_xy(x + 2, y0 + 11)
        pdf.set_font(family, "", 8.5)
        pdf.set_text_color(*_rgb(theme["muted"]))
        pdf.cell(w - 4, 5, it["label"], align="C")
    pdf.set_y(y0 + 24)
    pdf.set_text_color(*_rgb(theme["text"]))
