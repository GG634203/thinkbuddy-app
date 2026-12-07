"""docx 渲染器。中文排版是这里的全部难点，逻辑本身很短。

三条不可省的规则：
  1. 每个 run / 每个 style 都要显式设 w:eastAsia，只设 latin 会在 Word 里
     回退成宋体、在 WPS 里显示方框。
  2. 表格必须 Table Grid + 表头底纹，否则 Word 里是一堆没框线的文字。
  3 light/深色都只用显式 RGB，不依赖主题色（手机端生成的文档会被到处转发，
    对方主题不一定有你依赖的那个 accent 色）。
"""
from __future__ import annotations

import os

from docx import Document
from docx.enum.section import WD_SECTION
from docx.enum.table import WD_ALIGN_VERTICAL, WD_TABLE_ALIGNMENT
from docx.enum.text import WD_ALIGN_PARAGRAPH, WD_BREAK
from docx.oxml import OxmlElement
from docx.oxml.ns import qn
from docx.shared import Cm, Mm, Pt, RGBColor

# 中文正文五号 = 10.5pt；标题按 22/16/14/12 递减
SIZES = {1: 22, 2: 16, 3: 14, 4: 12}
BODY_PT = 10.5
LINE_SPACING = 1.5


# --------------------------------------------------------------------------
# 底层工具
# --------------------------------------------------------------------------

def _rgb(hexstr):
    h = (hexstr or "").lstrip("#")
    if len(h) != 6:
        return RGBColor(0x22, 0x22, 0x22)
    return RGBColor(int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


def set_cjk(run, font, size=None, bold=None, italic=None, color=None, mono=False):
    """给单个 run 设字体，关键是 w:eastAsia —— 少了这一句中文就不对。"""
    name = font
    run.font.name = name
    rpr = run._element.get_or_add_rPr()
    rfonts = rpr.find(qn("w:rFonts"))
    if rfonts is None:
        rfonts = OxmlElement("w:rFonts")
        rpr.insert(0, rfonts)
    rfonts.set(qn("w:ascii"), name)
    rfonts.set(qn("w:hAnsi"), name)
    rfonts.set(qn("w:eastAsia"), name)          # ← 就这一行
    rfonts.set(qn("w:cs"), name)
    if size is not None:
        run.font.size = Pt(size)
    if bold is not None:
        run.font.bold = bold
    if italic is not None:
        run.font.italic = italic
    if color is not None:
        run.font.color.rgb = _rgb(color)


def style_cjk(style, font, size=None, bold=None, color=None):
    """给样式（Normal / Heading N）设字体，同样必须带 eastAsia。"""
    style.font.name = font
    rpr = style.element.get_or_add_rPr()
    rfonts = rpr.find(qn("w:rFonts"))
    if rfonts is None:
        rfonts = OxmlElement("w:rFonts")
        rpr.insert(0, rfonts)
    for attr in ("w:ascii", "w:hAnsi", "w:eastAsia", "w:cs"):
        rfonts.set(qn(attr), font)
    if size is not None:
        style.font.size = Pt(size)
    if bold is not None:
        style.font.bold = bold
    if color is not None:
        style.font.color.rgb = _rgb(color)


def shade(el, hexcolor):
    """底纹。用在单元格和段落（代码块）上。"""
    pr = el.get_or_add_tcPr() if el.tag.endswith("}tc") else el.get_or_add_pPr()
    sh = OxmlElement("w:shd")
    sh.set(qn("w:val"), "clear")
    sh.set(qn("w:color"), "auto")
    sh.set(qn("w:fill"), hexcolor.lstrip("#"))
    pr.append(sh)


def add_field(paragraph, instr, placeholder=""):
    """插入 Word 域。TOC 和页码都靠它，纯文本替代不了。"""
    run = paragraph.add_run()
    for tag, attrs, text in (
        ("w:fldChar", {"w:fldCharType": "begin"}, None),
        ("w:instrText", {"xml:space": "preserve"}, instr),
        ("w:fldChar", {"w:fldCharType": "separate"}, None),
        ("w:t", {}, placeholder),
        ("w:fldChar", {"w:fldCharType": "end"}, None),
    ):
        el = OxmlElement(tag)
        for k, v in attrs.items():
            el.set(qn(k), v)
        if text is not None:
            el.text = text
        run._r.append(el)
    return run


def _add_runs(p, runs, theme, base_pt=BODY_PT, force_bold=False):
    for r in runs:
        if r.get("code"):
            run = p.add_run(r["t"])
            set_cjk(run, theme["mono"], base_pt - 0.5,
                    bold=force_bold or r.get("b"), color=theme["primary"])
            shade(run._element, "F2F4F7")
        else:
            run = p.add_run(r["t"])
            set_cjk(run, theme["font"], base_pt,
                    bold=force_bold or bool(r.get("b")),
                    italic=bool(r.get("i")),
                    color=theme["text"])
            if r.get("link"):
                run.font.underline = True
                run.font.color.rgb = _rgb(theme["primary"])


# --------------------------------------------------------------------------
# 块渲染
# --------------------------------------------------------------------------

def _heading(doc, b, theme):
    p = doc.add_paragraph(style=f"Heading {b['level']}")
    p.paragraph_format.space_before = Pt(14 if b["level"] <= 2 else 10)
    p.paragraph_format.space_after = Pt(6)
    p.paragraph_format.keep_with_next = True       # 标题不能落在页脚孤立处
    run = p.add_run(b["text"])
    set_cjk(run, theme["font"], SIZES[b["level"]], bold=True,
            color=theme["primary"] if b["level"] <= 2 else theme["text"])
    return p


def _paragraph(doc, b, theme):
    p = doc.add_paragraph()
    p.paragraph_format.line_spacing = LINE_SPACING
    p.paragraph_format.space_after = Pt(6)
    p.alignment = WD_ALIGN_PARAGRAPH.JUSTIFY         # 中文两端对齐才整齐
    _add_runs(p, b["runs"], theme)
    if b["runs"] and b["runs"][0].get("i") and len(b["runs"]) == 1:
        p.paragraph_format.left_indent = Cm(0.8)
    return p


def _quote(doc, b, theme):
    p = doc.add_paragraph()
    pf = p.paragraph_format
    pf.left_indent = Cm(0.8)
    pf.right_indent = Cm(0.4)
    pf.space_before = Pt(6)
    pf.space_after = Pt(8)
    pf.line_spacing = LINE_SPACING
    pf.alignment = WD_ALIGN_PARAGRAPH.JUSTIFY
    _add_runs(p, b["runs"], theme, base_pt=BODY_PT - 0.5)
    for r in p.runs:
        r.font.italic = True
    pPr = p._p.get_or_add_pPr()
    borders = OxmlElement("w:pBdr")
    left = OxmlElement("w:left")
    left.set(qn("w:val"), "single")
    left.set(qn("w:sz"), "18")
    left.set(qn("w:space"), "8")
    left.set(qn("w:color"), theme["primary"].lstrip("#"))
    borders.append(left)
    pPr.append(borders)
    return p


def _bullets(doc, b, theme):
    style = "List Number" if b.get("ordered") else "List Bullet"
    out = []
    for it in b["items"]:
        lvl = it["level"]
        name = style if lvl == 0 else f"{style} {min(lvl + 1, 3)}"
        try:
            p = doc.add_paragraph(style=name)
        except KeyError:                       # 模板里没有多级样式就退化成一级
            p = doc.add_paragraph(style=style)
        p.paragraph_format.line_spacing = LINE_SPACING
        p.paragraph_format.space_after = Pt(2)
        p.paragraph_format.left_indent = Cm(0.75 * (lvl + 1))
        _add_runs(p, it["runs"], theme)
        out.append(p)
    return out


def _code(doc, b, theme):
    p = doc.add_paragraph()
    pf = p.paragraph_format
    pf.left_indent = Cm(0.4)
    pf.space_before = Pt(6)
    pf.space_after = Pt(8)
    pf.line_spacing = 1.15
    shade(p._p, "F6F8FA")
    for i, line in enumerate(b["text"].split("\n")):
        if i:
            p.add_run().add_break()
        set_cjk(p.add_run(line), theme["mono"], 9, color="24292F")
    return p


def _kpi(doc, b, theme, cols=3):
    items = b["items"]
    rows = (len(items) + cols - 1) // cols
    t = doc.add_table(rows=rows, cols=cols)
    t.style = "Table Grid"
    t.alignment = WD_TABLE_ALIGNMENT.CENTER
    for idx, it in enumerate(items):
        r, c = divmod(idx, cols)
        cell = t.cell(r, c)
        cell.vertical_alignment = WD_ALIGN_VERTICAL.CENTER
        shade(cell._tc, theme["tableHeaderFill"])
        p = cell.paragraphs[0]
        p.alignment = WD_ALIGN_PARAGRAPH.CENTER
        p.paragraph_format.space_before = Pt(4)
        set_cjk(p.add_run(it["value"]), theme["font"], 18, bold=True,
                color=theme["primary"])
        p2 = cell.add_paragraph()
        p2.alignment = WD_ALIGN_PARAGRAPH.CENTER
        p2.paragraph_format.space_after = Pt(4)
        set_cjk(p2.add_run(it["label"]), theme["font"], 9, color=theme["muted"])
        if it.get("hint"):
            p3 = cell.add_paragraph()
            p3.alignment = WD_ALIGN_PARAGRAPH.CENTER
            set_cjk(p3.add_run(it["hint"]), theme["font"], 8, color=theme["muted"])
    doc.add_paragraph().paragraph_format.space_after = Pt(2)
    return t


def _table(doc, b, theme):
    """表格。网格布局交给 ir.plan_table —— 它已经处理了"省略式 rowspan"。

    这里只负责画：建表、合并、填字、表头底纹。
    """
    import ir

    header, rows = b["header"], b["rows"]
    grid_rows = [header] + rows

    if b.get("mergeOk"):
        ncols, placements, ok = ir.plan_table(header, rows)
        if not ok:                                  # 理论上不会，normalize 已拦过
            b["mergeOk"] = False
    if not b.get("mergeOk"):
        ncols = len(header)
        placements = [(ri, ci, 1, 1, cell)
                      for ri, row in enumerate(grid_rows)
                      for ci, cell in enumerate(row)]

    t = doc.add_table(rows=len(grid_rows), cols=ncols)
    t.style = "Table Grid"
    t.alignment = WD_TABLE_ALIGNMENT.CENTER
    t.autofit = True

    # 合并必须按"先合并、后填字"的顺序做，否则文字会被 merge 吞掉
    for (ri, ci, cs, rs, cell) in placements:
        r_end = min(ri + rs - 1, len(grid_rows) - 1)
        c_end = min(ci + cs - 1, ncols - 1)
        if r_end > ri or c_end > ci:
            target = t.cell(ri, ci).merge(t.cell(r_end, c_end))
        else:
            target = t.cell(ri, ci)
        target.vertical_alignment = WD_ALIGN_VERTICAL.CENTER

        p = target.paragraphs[0]
        p.paragraph_format.space_before = Pt(2)
        p.paragraph_format.space_after = Pt(2)
        p.paragraph_format.line_spacing = 1.15
        is_head = ri == 0
        p.alignment = WD_ALIGN_PARAGRAPH.CENTER if is_head else WD_ALIGN_PARAGRAPH.LEFT
        run = p.add_run(cell["text"])
        set_cjk(run, theme["font"], 9.5, bold=is_head,
                color=theme["primary"] if is_head else theme["text"])
        if is_head:
            shade(target._tc, theme["tableHeaderFill"])

    doc.add_paragraph().paragraph_format.space_after = Pt(2)
    return t


def _image(doc, b, theme):
    path = b["path"]
    if not os.path.isfile(path):
        p = doc.add_paragraph()
        set_cjk(p.add_run(f"[图片缺失：{path}]"), theme["font"], 9,
                italic=True, color=theme["muted"])
        return p
    p = doc.add_paragraph()
    p.alignment = WD_ALIGN_PARAGRAPH.CENTER
    p.paragraph_format.space_before = Pt(6)
    p.add_run().add_picture(path, width=Mm(b["widthMm"]))
    if b.get("caption"):
        cap = doc.add_paragraph()
        cap.alignment = WD_ALIGN_PARAGRAPH.CENTER
        cap.paragraph_format.space_after = Pt(8)
        set_cjk(cap.add_run(b["caption"]), theme["font"], 9, color=theme["muted"])
    return p


# --------------------------------------------------------------------------
# 文档骨架
# --------------------------------------------------------------------------

def _setup(doc, theme, meta):
    # 页面：A4 + 常规页边距
    for s in doc.sections:
        s.page_width, s.page_height = Mm(210), Mm(297)
        s.top_margin = s.bottom_margin = Cm(2.2)
        s.left_margin = s.right_margin = Cm(2.4)

    normal = doc.styles["Normal"]
    style_cjk(normal, theme["font"], BODY_PT, color=theme["text"])
    normal.paragraph_format.line_spacing = LINE_SPACING

    for lvl in (1, 2, 3, 4):
        try:
            st = doc.styles[f"Heading {lvl}"]
        except KeyError:
            continue
        style_cjk(st, theme["font"], SIZES[lvl], bold=True, color=theme["primary"])
        # 去掉 python-docx 默认模板里的蓝色和间距（WPS 里会显得很怪）
        st.paragraph_format.space_before = Pt(14 if lvl <= 2 else 10)
        st.paragraph_format.space_after = Pt(6)

    # 页脚页码：第 X 页
    footer = doc.sections[0].footer
    fp = footer.paragraphs[0]
    fp.alignment = WD_ALIGN_PARAGRAPH.CENTER
    set_cjk(fp.add_run("第 "), theme["font"], 9, color=theme["muted"])
    add_field(fp, "PAGE", "1")
    set_cjk(fp.add_run(" 页"), theme["font"], 9, color=theme["muted"])

    # 文档属性，方便用户在处理"这文件哪来的"时找到痕迹
    cp = doc.core_properties
    cp.title = meta.get("title", "未命名文档")
    cp.author = meta.get("author", "")
    cp.subject = meta.get("subject", "")
    cp.keywords = meta.get("keywords", "")
    cp.comments = "由 Kelivo 在手机端离线生成"


def render(doc_ir, out_path):
    theme, meta = doc_ir["theme"], doc_ir["meta"]
    doc = Document()
    _setup(doc, theme, meta)

    # 标题页（只有标题 + 作者，不搞封面页——手机端生成的多是"随手文档"）
    if meta.get("title"):
        p = doc.add_paragraph()
        p.alignment = WD_ALIGN_PARAGRAPH.CENTER
        p.paragraph_format.space_before = Pt(60)
        p.paragraph_format.space_after = Pt(6)
        set_cjk(p.add_run(meta["title"]), theme["font"], 24, bold=True,
                color=theme["primary"])
        if meta.get("author"):
            a = doc.add_paragraph()
            a.alignment = WD_ALIGN_PARAGRAPH.CENTER
            a.paragraph_format.space_after = Pt(24)
            set_cjk(a.add_run(meta["author"]), theme["font"], 11,
                    color=theme["muted"])

    handlers = {
        "heading": _heading,
        "paragraph": _paragraph,
        "quote": _quote,
        "bullets": _bullets,
        "code": _code,
        "kpi": _kpi,
        "table": _table,
        "image": _image,
    }

    for b in doc_ir["blocks"]:
        t = b["type"]
        if t == "pageBreak":
            doc.add_paragraph().add_run().add_break(WD_BREAK.PAGE)
        elif t == "toc":
            p = doc.add_paragraph()
            set_cjk(p.add_run("目录"), theme["font"], 16, bold=True,
                    color=theme["primary"])
            add_field(doc.add_paragraph(), f'TOC \\o "1-{b["maxLevel"]}" \\h \\z \\u',
                      "（在 Word/WPS 中右键此区域 → 更新域，生成目录）")
            doc.add_paragraph().add_run().add_break(WD_BREAK.PAGE)
        elif t in handlers:
            handlers[t](doc, b, theme)

    doc.save(out_path)
    return out_path
