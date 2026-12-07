"""pptx 渲染器（python-pptx）。

排版策略：16:9 定尺，每个 layout 的坐标写死。模型只填内容，不控制位置——
这是"好看"和"可控"之间唯一的可行点（让模型排版必然丑）。

中文字体要同时设 latin 和 ea：
    run.font.name = "微软雅黑"          → 只设 latin
    run.font._element.rPr.ea.set(...)   → 才管中文
少了这一步，PowerPoint 里中文会变成宋体，WPS 里可能变方框。
"""
from __future__ import annotations

import os

from pptx import Presentation
from pptx.dml.color import RGBColor
from pptx.enum.text import MSO_ANCHOR, PP_ALIGN
from pptx.util import Emu, Inches, Pt
from pptx.oxml.ns import qn

SLIDE_W = Inches(13.333)          # 16:9
SLIDE_H = Inches(7.5)
MARGIN = Inches(0.75)
CONTENT_W = SLIDE_W - MARGIN * 2


def _rgb(hexstr, default=(34, 34, 34)):
    h = (hexstr or "").lstrip("#")
    if len(h) != 6:
        return RGBColor(*default)
    return RGBColor(int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


def _set_font(run, font, size, bold=False, italic=False, color=None, mono=False):
    name = font
    run.font.size = Pt(size)
    run.font.bold = bold
    run.font.italic = italic
    run.font.name = name
    if color is not None:
        run.font.color.rgb = _rgb(color)
    # ---------- 中文必须显式设 ea ----------
    # 注意：run.font._element 本身就是 <a:rPr>（CT_TextCharacterProperties），
    # 不要再 .get_or_add_rPr()——那个方法不存在，会 AttributeError。
    rPr = run.font._element
    if rPr is None:                       # 理论上不会，防御一下
        return
    ea = rPr.find(qn("a:ea"))
    if ea is None:
        ea = rPr.makeelement(qn("a:ea"), {})
        rPr.append(ea)
    ea.set("typeface", name)
    cs = rPr.find(qn("a:cs"))
    if cs is None:
        cs = rPr.makeelement(qn("a:cs"), {})
        rPr.append(cs)
    cs.set("typeface", name)


def _textbox(slide, left, top, width, height, anchor=MSO_ANCHOR.TOP):
    box = slide.shapes.add_textbox(left, top, width, height)
    tf = box.text_frame
    tf.word_wrap = True
    tf.vertical_anchor = anchor
    tf.margin_left = tf.margin_right = 0
    tf.margin_top = tf.margin_bottom = 0
    return box


def _para(tf, first, runs, theme, size, bold=False, align=PP_ALIGN.LEFT,
          space_after=6, line=1.15):
    p = tf.paragraphs[0] if first else tf.add_paragraph()
    p.alignment = align
    p.space_after = Pt(space_after)
    p.line_spacing = line
    for r in runs:
        run = p.add_run()
        run.text = r["t"]
        _set_font(run, theme["mono"] if r.get("code") else theme["font"],
                  size,
                  bold=bold or bool(r.get("b")),
                  italic=bool(r.get("i")),
                  color=theme["primary"] if r.get("code") else theme["text"])
    return p


def _text_runs(text):
    return [{"t": text}] if text else []


# --------------------------------------------------------------------------
# 版式
# --------------------------------------------------------------------------

def _title(slide, s, theme):
    box = _textbox(slide, MARGIN, Inches(2.5), CONTENT_W, Inches(1.4),
                   MSO_ANCHOR.BOTTOM)
    _para(box.text_frame, True, _text_runs(s.get("title", "")), theme, 40,
          bold=True, align=PP_ALIGN.CENTER, space_after=10)
    if s.get("subtitle"):
        b2 = _textbox(slide, MARGIN, Inches(4.0), CONTENT_W, Inches(0.8))
        _para(b2.text_frame, True, _text_runs(s["subtitle"]), theme, 18,
              align=PP_ALIGN.CENTER)
        for p in b2.text_frame.paragraphs:
            for r in p.runs:
                r.font.color.rgb = _rgb(theme["muted"])


def _section(slide, s, theme):
    bar = slide.shapes.add_shape(1, MARGIN, Inches(3.1), Inches(0.12), Inches(1.2))
    bar.fill.solid()
    bar.fill.fore_color.rgb = _rgb(theme["primary"])
    bar.line.fill.background()
    box = _textbox(slide, MARGIN + Inches(0.4), Inches(3.0), CONTENT_W, Inches(1.4),
                   MSO_ANCHOR.MIDDLE)
    _para(box.text_frame, True, _text_runs(s.get("title", "")), theme, 34,
          bold=True, space_after=8)
    if s.get("subtitle"):
        p = _para(box.text_frame, False, _text_runs(s["subtitle"]), theme, 16)
        for r in p.runs:
            r.font.color.rgb = _rgb(theme["muted"])


def _header(slide, s, theme):
    box = _textbox(slide, MARGIN, Inches(0.55), CONTENT_W, Inches(1.0))
    _para(box.text_frame, True, _text_runs(s.get("title", "")), theme, 30,
          bold=True, space_after=0)
    line = slide.shapes.add_shape(1, MARGIN, Inches(1.55), Inches(1.2), Emu(38100))
    line.fill.solid()
    line.fill.fore_color.rgb = _rgb(theme["primary"])
    line.line.fill.background()


def _bullets(slide, s, theme):
    _header(slide, s, theme)
    box = _textbox(slide, MARGIN, Inches(1.95), CONTENT_W, Inches(4.6))
    tf = box.text_frame
    first = True
    for it in s.get("bullets") or []:
        runs = it.get("runs") or _text_runs(it.get("text", ""))
        lvl = int(it.get("level") or 0)
        p = _para(tf, first, runs, theme, 20 - 3 * lvl,
                  space_after=10 if lvl == 0 else 6, line=1.2)
        p.level = min(lvl, 4)
        if lvl == 0:
            # 手画圆点，比默认项目符号好控制颜色
            pPr = p._pPr if p._pPr is not None else p._p.get_or_add_pPr()
            bu = pPr.makeelement(qn("a:buChar"), {"char": "•"})
            for tag in ("a:buNone", "a:buAutoNum"):
                old = pPr.find(qn(tag))
                if old is not None:
                    pPr.remove(old)
            pPr.append(bu)
        first = False


def _two_col(slide, s, theme):
    _header(slide, s, theme)
    col_w = (CONTENT_W - Inches(0.5)) / 2
    left_items = s.get("left") or s.get("bullets") or []
    right_items = s.get("right") or []
    for idx, items in enumerate((left_items, right_items)):
        box = _textbox(slide, MARGIN + idx * (col_w + Inches(0.5)),
                       Inches(1.95), col_w, Inches(4.6))
        tf = box.text_frame
        first = True
        for it in items:
            runs = it.get("runs") or _text_runs(it.get("text", ""))
            _para(tf, first, runs, theme, 17, space_after=8)
            first = False


def _image_right(slide, s, theme):
    _header(slide, s, theme)
    img = s.get("image") or {}
    path = img.get("path")
    col_w = (CONTENT_W - Inches(0.5)) * 0.48
    placed = False
    if path and os.path.isfile(path):
        try:
            slide.shapes.add_picture(path, MARGIN + CONTENT_W - col_w,
                                     Inches(2.1), width=col_w)
            placed = True
        except Exception:                            # noqa: BLE001
            placed = False
    # 图没落地就别留图注：一张"缺失图的说明"配空白区域比没有更糟
    if placed and img.get("caption"):
        cap = _textbox(slide, MARGIN + CONTENT_W - col_w,
                       Inches(2.1) + Inches(3.4), col_w, Inches(0.5))
        p = _para(cap.text_frame, True, _text_runs(img["caption"]), theme, 11,
                  align=PP_ALIGN.CENTER)
        for r in p.runs:
            r.font.color.rgb = _rgb(theme["muted"])
    # 图没落地时正文占满整行
    width = (CONTENT_W - col_w - Inches(0.5)) if placed else CONTENT_W
    if s.get("bullets"):
        box = _textbox(slide, MARGIN, Inches(1.95), width, Inches(4.6))
        tf = box.text_frame
        first = True
        for it in s["bullets"]:
            runs = it.get("runs") or _text_runs(it.get("text", ""))
            _para(tf, first, runs, theme, 17, space_after=8)
            first = False


def _table(slide, s, theme):
    _header(slide, s, theme)
    header = s.get("header") or []
    rows = s.get("rows") or []
    if not header:
        return
    nrows, ncols = len(rows) + 1, len(header)
    shape = slide.shapes.add_table(
        nrows, ncols, MARGIN, Inches(2.0), CONTENT_W,
        Inches(0.5) * nrows,
    )
    tbl = shape.table
    col_w = int(CONTENT_W / ncols)
    for c in range(ncols):
        tbl.columns[c].width = Emu(col_w)

    def fill(cell, text, bold, big):
        cell.margin_left = cell.margin_right = Inches(0.08)
        tf = cell.text_frame
        tf.word_wrap = True
        p = tf.paragraphs[0]
        p.alignment = PP_ALIGN.LEFT if not bold else PP_ALIGN.CENTER
        run = p.add_run()
        run.text = str(text)
        _set_font(run, theme["font"], 14 if big else 13, bold=bold,
                  color=theme["primary"] if bold else theme["text"])

    for c, h in enumerate(header):
        fill(tbl.cell(0, c), h if isinstance(h, str) else h.get("text", ""),
             True, False)
    for r, row in enumerate(rows, start=1):
        for c, cell in enumerate(row[:ncols]):
            txt = cell if isinstance(cell, str) else cell.get("text", "")
            fill(tbl.cell(r, c), txt, False, False)


def _quote(slide, s, theme):
    bar = slide.shapes.add_shape(1, MARGIN, Inches(2.4), Inches(0.1), Inches(2.0))
    bar.fill.solid()
    bar.fill.fore_color.rgb = _rgb(theme["primary"])
    bar.line.fill.background()
    box = _textbox(slide, MARGIN + Inches(0.5), Inches(2.3),
                   CONTENT_W - Inches(0.5), Inches(2.2))
    runs = s.get("runs") or _text_runs(s.get("text", ""))
    p = _para(box.text_frame, True, runs, theme, 26, space_after=12, line=1.3)
    for r in p.runs:
        r.font.italic = True


def _kpi(slide, s, theme):
    _header(slide, s, theme)
    items = (s.get("items") or [])[:4]
    if not items:
        return
    gap = Inches(0.3)
    w = (CONTENT_W - gap * (len(items) - 1)) / len(items)
    for i, it in enumerate(items):
        left = MARGIN + i * (w + gap)
        card = slide.shapes.add_shape(1, left, Inches(2.4), Emu(int(w)), Inches(2.0))
        card.fill.solid()
        card.fill.fore_color.rgb = _rgb(theme["tableHeaderFill"])
        card.line.fill.background()
        box = _textbox(slide, left, Inches(2.65), Emu(int(w)), Inches(1.5),
                       MSO_ANCHOR.MIDDLE)
        tf = box.text_frame
        _para(tf, True, _text_runs(it.get("value", "")), theme, 36, bold=True,
              align=PP_ALIGN.CENTER, space_after=4)
        _para(tf, False, _text_runs(it.get("label", "")), theme, 14,
              align=PP_ALIGN.CENTER, space_after=2)
        for p in tf.paragraphs[1:]:
            for r in p.runs:
                r.font.color.rgb = _rgb(theme["muted"])


LAYOUTS = {
    "title": _title,
    "section": _section,
    "bullets": _bullets,
    "twoCol": _two_col,
    "imageRight": _image_right,
    "table": _table,
    "quote": _quote,
    "kpi": _kpi,
}


def render(doc_ir, out_path):
    theme = doc_ir["theme"]
    meta = doc_ir["meta"]
    slides = doc_ir.get("slides") or []

    prs = Presentation()
    prs.slide_width, prs.slide_height = SLIDE_W, SLIDE_H
    blank = prs.slide_layouts[6]

    if not slides:
        # 没有 slides 就退化成"每个 heading 一页"，别产出空 PPT
        for b in doc_ir["blocks"]:
            if b["type"] == "heading" and b["level"] <= 2:
                slides.append({"layout": "section", "title": b["text"]})

    # 封面
    cover = prs.slides.add_slide(blank)
    _title(cover, {"title": meta.get("title", "未命名"), 
                   "subtitle": meta.get("author", "")}, theme)

    for s in slides:
        if not isinstance(s, dict):
            continue
        slide = prs.slides.add_slide(blank)
        fn = LAYOUTS.get(s.get("layout") or "bullets", _bullets)
        fn(slide, s, theme)
        if s.get("notes"):
            slide.notes_slide.notes_text_frame.text = s["notes"]

    prs.save(out_path)
    return len(prs.slides)          # 真实页数（含封面），给 stats 用
