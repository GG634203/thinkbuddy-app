"""Document IR：规范化 + 校验。这里不做任何渲染。

设计原则（方案 §3.3 / 附录 A）：
  * 模型是"宽松输入"，渲染器是"严格输出"。
  * 兼容逻辑（text -> runs、字符串单元格 -> 对象、未知 type 猜段落）只在这里做一次。
  * 渲染器只读规范化后的形态，不再解析任何标记、不再猜字段。
"""
from __future__ import annotations

import posixpath

MAX_BLOCKS = 800
MAX_COLS = 12
MAX_ROWS = 200
MAX_TEXT = 20_000
MAX_TITLE = 300
# 正文列表条的条数上限。slides 用 MAX_BULLETS（12，版面所限），docx 里一屏能放
# 更多，但无上限的列表会直接变成几十页 —— 60 条已经覆盖任何真实报告。
MAX_ITEMS = 60

BLOCK_REQUIRED = {
    "heading": ["text"],
    "paragraph": [],              # text 或 runs，二选一
    "bullets": ["items"],
    "table": ["header", "rows"],
    "image": ["path"],
    "code": ["text"],
    "quote": [],                  # text 或 runs
    "kpi": ["items"],
    "pageBreak": [],
    "toc": [],
}

ALLOWED_PREFIXES = ("/workspace/", "/chat/", "/skills/", "/tmp/")


# --------------------------------------------------------------------------
# 行内
# --------------------------------------------------------------------------

def _seg(buf, b, i, c):
    d = {"t": "".join(buf)}
    if b:
        d["b"] = True
    if i:
        d["i"] = True
    if c:
        d["code"] = True
    return d


def to_runs(text):
    """纯文本 -> runs。支持 **粗** *斜* `code`，未闭合的标记降级为普通字符。

    用状态机而不是链式 replace：`***x***`、`**` 在中文里当乘号用、
    模型只写半个 `**` 这三种情况，正则都会给出反直觉结果。
    """
    if not text:
        return []
    out, buf = [], []
    bold = ital = code = False
    i, n = 0, len(text)
    while i < n:
        if text.startswith("**", i):
            if buf:
                out.append(_seg(buf, bold, ital, code))
                buf = []
            bold = not bold
            i += 2
            continue
        ch = text[i]
        if ch == "`":
            if buf:
                out.append(_seg(buf, bold, ital, code))
                buf = []
            code = not code
            i += 1
            continue
        if ch == "*":
            if buf:
                out.append(_seg(buf, bold, ital, code))
                buf = []
            ital = not ital
            i += 1
            continue
        buf.append(ch)
        i += 1
    if buf:
        out.append(_seg(buf, bold, ital, code))

    # 未闭合：把开启的标记撤掉（宁可丢样式，也不要吞掉正文）
    if bold or ital or code:
        for r in out:
            if bold:
                r.pop("b", None)
            if ital:
                r.pop("i", None)
            if code:
                r.pop("code", None)
    return [r for r in out if r["t"]]


def norm_inline(node):
    """runs 优先，text 兜底。返回非空 runs 列表。"""
    runs = node.get("runs")
    if isinstance(runs, list) and runs:
        out = []
        for r in runs:
            if isinstance(r, dict):
                d = {"t": str(r.get("t", r.get("text", "")))}
                for k in ("b", "i", "code"):
                    if r.get(k):
                        d[k] = True
                if r.get("link"):
                    d["link"] = str(r["link"])
                if d["t"]:
                    out.append(d)
            elif r is not None and str(r):
                out.append({"t": str(r)})
        if out:
            return out
    return to_runs(str(node.get("text") or ""))


# --------------------------------------------------------------------------
# 单元格
# --------------------------------------------------------------------------

def norm_cell(cell):
    if isinstance(cell, dict):
        try:
            cs = max(1, int(cell.get("colspan") or 1))
            rs = max(1, int(cell.get("rowspan") or 1))
        except (TypeError, ValueError):
            cs = rs = 1
        return {"text": str(cell.get("text", "")), "colspan": cs, "rowspan": rs}
    return {"text": "" if cell is None else str(cell), "colspan": 1, "rowspan": 1}


def plan_table(header, rows):
    """把 (header, rows) 排到网格上，返回 (ncols, placements)。

    placements = [(ri, ci, colspan, rowspan, cell_dict), ...]，按书写顺序。

    为什么不能简单地"每行 colspan 求和 == 列数"：
    rowspan 的标准写法会在后续行**省略**被跨占的格（HTML 也是这样），
    例如 [["华东" rowspan=2, "1200", "1480"], ["1050", "1320"]]。
    这种表第二行只有 2 个 cell，但它是合法的。必须按占位游标排，
    不能按每行求和判。

    返回 ok=False 表示放不下（冲突/超界），调用方应降级成平表。
    """
    ncols = sum(c["colspan"] for c in header)
    if ncols <= 0 or ncols > MAX_COLS:
        return ncols, [], False

    occupied = set()
    placements = []
    ok = True

    for ri, row in enumerate([header] + rows):
        ci = 0
        for cell in row:
            while (ri, ci) in occupied:
                ci += 1
            cs = min(cell["colspan"], ncols - ci)
            if cs <= 0:
                ok = False
                break
            # 行数未知时先按剩余行数截断，不越界
            rs = max(1, cell["rowspan"])
            if ri + rs > len(rows) + 1:
                rs = len(rows) + 1 - ri
            for dr in range(rs):
                for dc in range(cs):
                    key = (ri + dr, ci + dc)
                    if key in occupied:      # 重叠，说明用户写错了
                        ok = False
                    occupied.add(key)
            placements.append((ri, ci, cs, rs, cell))
            ci += cs
        # 本行是否有未覆盖的列
        for c in range(ncols):
            if (ri, c) not in occupied:
                ok = False
    return ncols, placements, ok


# --------------------------------------------------------------------------
# 路径
# --------------------------------------------------------------------------

def safe_guest_path(path):
    """只接受 guest 内的绝对路径，且必须在允许的挂载点下。

    拒绝：宿主路径、../ 穿越、NUL、超长。
    """
    if not isinstance(path, str):
        return None
    p = path.strip()
    if not p or "\x00" in p or len(p) > 1024:
        return None
    if not p.startswith("/"):
        return None
    # guest 路径永远是 POSIX，不能用 os.path.normpath ——
    # 在 Windows 上它会把 /chat/x 变成 \\chat\\x，导致所有图片被判非法。
    norm = posixpath.normpath(p)
    if ".." in norm.split("/"):
        return None
    if not any(norm == pre.rstrip("/") or norm.startswith(pre)
               for pre in ALLOWED_PREFIXES):
        return None
    return norm


# --------------------------------------------------------------------------
# 主题
# --------------------------------------------------------------------------

_DEFAULT_THEME = {
    "font": "微软雅黑",
    "fontFallback": "Microsoft YaHei",
    "mono": "Consolas",
    "primary": "#1F4E79",
    "text": "#222222",
    "muted": "#6B7280",
    "bg": "#FFFFFF",
    "tableHeaderFill": "#EAF1F8",
}


def _theme(raw):
    t = dict(_DEFAULT_THEME)
    if isinstance(raw, dict):
        for k in list(t):
            v = raw.get(k)
            if isinstance(v, str) and v.strip():
                t[k] = v.strip()
    return t


# --------------------------------------------------------------------------
# slides（pptx 专用，但规范化放在这里——渲染器不该猜字段）
# --------------------------------------------------------------------------

SLIDE_LAYOUTS = {"title", "section", "bullets", "twoCol",
                 "imageRight", "table", "quote", "kpi"}
MAX_SLIDES = 40
MAX_BULLETS = 12
MAX_KPI = 4


def _seq(items, warnings, where, limit=MAX_BULLETS):
    """bullets / left / right 统一成 [{runs:[...], level:int}]。

    模型可能给 ["字符串"]、[{"text":...}]、[{"runs":[...]}] 三种写法，
    全部在这里收敛；渲染器只认 runs。
    """
    out = []
    if not isinstance(items, list):
        if items is not None:
            warnings.append(f"{where} not a list, ignored")
        return out
    for j, it in enumerate(items[:limit]):
        if isinstance(it, str):
            out.append({"runs": to_runs(it[:MAX_TEXT]), "level": 0})
            continue
        if not isinstance(it, dict):
            warnings.append(f"{where}[{j}] not object/str, skipped")
            continue
        try:
            lvl = min(4, max(0, int(it.get("level") or 0)))
        except (TypeError, ValueError):
            lvl = 0
        runs = it.get("runs")
        if isinstance(runs, list) and runs:
            rr = []
            for r in runs:
                if not isinstance(r, dict):
                    continue
                t = str(r.get("t") or "")
                if not t:
                    continue
                d = {"t": t[:MAX_TEXT]}
                for k in ("b", "i", "code"):
                    if r.get(k):
                        d[k] = True
                rr.append(d)
            out.append({"runs": rr or to_runs(str(it.get("text") or "")), "level": lvl})
        else:
            out.append({"runs": to_runs(str(it.get("text") or "")[:MAX_TEXT]),
                        "level": lvl})
    if len(items) > limit:
        warnings.append(f"{where} truncated {limit}/{len(items)}")
    return out


def _norm_slides(raw, warnings):
    """把模型给的 slides 变成渲染器能直接吃的形态。

    三类修正：未知 layout → 降级 bullets；超量 → 截断 + warning；
    完全空白的页 → 丢掉（否则 PPT 里出现一张纯白页，看着像 bug）。
    """
    if raw is None:
        return []
    if not isinstance(raw, list):
        warnings.append("slides not a list, ignored")
        return []
    if len(raw) > MAX_SLIDES:
        warnings.append(f"slides truncated {MAX_SLIDES}/{len(raw)}")
        raw = raw[:MAX_SLIDES]

    out = []
    for i, s in enumerate(raw):
        if not isinstance(s, dict):
            warnings.append(f"slide[{i}] not an object, skipped")
            continue
        lay = s.get("layout") or "bullets"
        if lay not in SLIDE_LAYOUTS:
            warnings.append(f"slide[{i}] unknown layout '{lay}', fallback bullets")
            lay = "bullets"

        d = {"layout": lay}
        if isinstance(s.get("title"), str):
            d["title"] = s["title"].strip()[:MAX_TITLE]
        if isinstance(s.get("subtitle"), str):
            d["subtitle"] = s["subtitle"].strip()[:MAX_TITLE]

        if lay in ("bullets", "twoCol", "imageRight"):
            d["bullets"] = _seq(s.get("bullets"), warnings, f"slide[{i}].bullets")
        if lay == "twoCol":
            d["left"] = _seq(s.get("left"), warnings, f"slide[{i}].left")
            d["right"] = _seq(s.get("right"), warnings, f"slide[{i}].right")
            if not d["left"] and not d["right"]:
                warnings.append(f"slide[{i}] twoCol empty, skipped")
                continue
        if lay == "imageRight":
            img = s.get("image") or {}
            if isinstance(img, dict) and img.get("path"):
                p = safe_guest_path(img["path"])
                if p:
                    d["image"] = {"path": p,
                                  "caption": str(img.get("caption") or "")[:120]}
                else:
                    warnings.append(
                        f"slide[{i}].image illegal path '{img.get('path')}', skipped")
        if lay == "table":
            header = s.get("header") or []
            rows = s.get("rows") or []
            if not isinstance(header, list) or not header:
                warnings.append(f"slide[{i}] table without header, skipped")
                continue
            if len(header) > MAX_COLS:
                warnings.append(f"slide[{i}].header truncated {MAX_COLS}/{len(header)}")
                header = header[:MAX_COLS]
            d["header"] = [str(h if isinstance(h, str) else (h or {}).get("text", ""))[:80]
                           for h in header]
            ncols = len(d["header"])
            if not isinstance(rows, list):
                rows = []
            if len(rows) > MAX_ROWS:
                warnings.append(f"slide[{i}].rows truncated {MAX_ROWS}/{len(rows)}")
                rows = rows[:MAX_ROWS]
            rr = []
            for r in rows:
                if not isinstance(r, (list, tuple)):
                    continue
                if len(r) > ncols:
                    warnings.append(f"slide[{i}] row wider than header, truncated")
                rr.append([str(c if isinstance(c, str) else (c or {}).get("text", ""))[:200]
                           for c in list(r)[:ncols]])
            d["rows"] = rr
        if lay == "kpi":
            items = s.get("items") or []
            kp = []
            if isinstance(items, list):
                for it in items:
                    if isinstance(it, dict) and it.get("value") is not None:
                        kp.append({"label": str(it.get("label") or "")[:40],
                                   "value": str(it["value"])[:24]})
            if not kp:
                warnings.append(f"slide[{i}] kpi empty, skipped")
                continue
            if len(kp) > MAX_KPI:
                warnings.append(f"slide[{i}].items truncated {MAX_KPI}/{len(kp)}")
                kp = kp[:MAX_KPI]
            d["items"] = kp
        if lay in ("quote", "title", "section"):
            if isinstance(s.get("runs"), list) and s["runs"]:
                d["runs"] = _seq([{"runs": s["runs"]}], warnings,
                                 f"slide[{i}].runs")[0]["runs"]
            elif isinstance(s.get("text"), str):
                d["text"] = s["text"].strip()[:MAX_TEXT]

        if isinstance(s.get("notes"), str) and s["notes"].strip():
            d["notes"] = s["notes"].strip()[:2000]

        # 空白页：没标题、没正文、没图表 —— 产出就是一张白板
        if not (d.get("title") or d.get("bullets") or d.get("left")
                or d.get("right") or d.get("text") or d.get("runs")
                or d.get("items") or d.get("rows") or d.get("image")):
            warnings.append(f"slide[{i}] empty, skipped")
            continue
        out.append(d)
    return out


# --------------------------------------------------------------------------
# 入口
# --------------------------------------------------------------------------

def normalize(spec):
    """返回 (doc, warnings)。永不抛异常——坏输入降级，好输入原样通过。"""
    warnings = []
    if not isinstance(spec, dict):
        return {"meta": {}, "theme": _theme(None), "blocks": [], "slides": []}, \
               ["spec is not an object"]

    meta_raw = spec.get("meta") or {}
    meta = {}
    if isinstance(meta_raw, dict):
        for k in ("title", "author", "subject", "keywords", "date"):
            v = meta_raw.get(k)
            if isinstance(v, str) and v.strip():
                meta[k] = v.strip()[:MAX_TITLE]
        if not meta.get("title"):
            meta["title"] = "未命名文档"

    doc = {
        "meta": meta,
        "theme": _theme(spec.get("theme")),
        "blocks": [],
        "slides": [],
    }

    raw = spec.get("blocks")
    if not isinstance(raw, list):
        raw = []
        # 纯 PPT spec 只有 slides 没有 blocks，这不是错，别报警
        if not (isinstance(spec.get("slides"), list) and spec["slides"]):
            warnings.append("blocks missing or not a list")
    if len(raw) > MAX_BLOCKS:
        warnings.append(f"blocks truncated {MAX_BLOCKS}/{len(raw)}")
        raw = raw[:MAX_BLOCKS]

    for i, b in enumerate(raw):
        if not isinstance(b, dict):
            warnings.append(f"block[{i}] not an object, skipped")
            continue

        t = b.get("type")
        if t not in BLOCK_REQUIRED:
            # 模型最常见的错：把 {"text": "..."} 直接当段落
            if "text" in b or "runs" in b:
                b = {"type": "paragraph", **b}
                t = "paragraph"
                warnings.append(f"block[{i}] no type, assumed paragraph")
            else:
                warnings.append(f"block[{i}] unknown type {t!r}, skipped")
                continue

        missing = [k for k in BLOCK_REQUIRED[t] if not b.get(k)]
        if missing:
            warnings.append(f"block[{i}] {t} missing {missing}, skipped")
            continue
        # paragraph / quote 的必填是"text 或 runs"，在下面 norm_inline 里兜底判空

        if t == "heading":
            try:
                lvl = int(b.get("level") or 1)
            except (TypeError, ValueError):
                lvl = 1
            b["level"] = min(4, max(1, lvl))
            b["text"] = str(b["text"])[:MAX_TEXT]

        elif t in ("paragraph", "quote"):
            b["runs"] = norm_inline(b)
            if not b["runs"]:
                warnings.append(f"block[{i}] {t} has no text, skipped")
                continue
            if sum(len(r["t"]) for r in b["runs"]) > MAX_TEXT:
                warnings.append(f"block[{i}] text truncated to {MAX_TEXT}")
                acc, keep = 0, []
                for r in b["runs"]:
                    if acc >= MAX_TEXT:
                        break
                    room = MAX_TEXT - acc
                    keep.append({**r, "t": r["t"][:room]})
                    acc += len(r["t"][:room])
                b["runs"] = keep

        elif t == "bullets":
            if not isinstance(b["items"], list):
                warnings.append(f"block[{i}] bullets items not a list, skipped")
                continue
            if len(b["items"]) > MAX_ITEMS:
                warnings.append(
                    f"block[{i}] bullets 条数 truncated {MAX_ITEMS}/{len(b['items'])}")
                b["items"] = b["items"][:MAX_ITEMS]
            items = []
            for it in b["items"]:
                if isinstance(it, dict):
                    runs = norm_inline(it)
                    try:
                        lvl = min(3, max(0, int(it.get("level") or 0)))
                    except (TypeError, ValueError):
                        lvl = 0
                else:
                    runs, lvl = to_runs(str(it)), 0
                if runs:
                    items.append({"runs": runs, "level": lvl})
            if not items:
                warnings.append(f"block[{i}] bullets empty, skipped")
                continue
            b["items"] = items
            b["ordered"] = bool(b.get("ordered"))

        elif t == "table":
            header = b.get("header")
            rows = b.get("rows")
            if not isinstance(header, list) or not header:
                warnings.append(f"block[{i}] table header invalid, skipped")
                continue
            if not isinstance(rows, list):
                rows = []
            if len(header) > MAX_COLS:
                warnings.append(f"table[{i}] {len(header)} cols > {MAX_COLS}, clipped")
                header = header[:MAX_COLS]
                rows = [r[:MAX_COLS] if isinstance(r, list) else r for r in rows]
            if len(rows) > MAX_ROWS:
                warnings.append(f"table[{i}] rows truncated {MAX_ROWS}/{len(rows)}")
                rows = rows[:MAX_ROWS]

            header = [norm_cell(c) for c in header]
            rows = [[norm_cell(c) for c in row] if isinstance(row, list) else [] for row in rows]
            rows = [r for r in rows if r]
            b["header"], b["rows"] = header, rows

            # 行比表头宽必须在这里截断。渲染器在"无合并"路径上按 (行, 列下标)
            # 直接取单元格，多出来的格会取到越界列 —— python-docx 抛 IndexError，
            # 整次渲染以退出码 4 失败，而模型收到的提示是"IR 不合法"，无从下手。
            # 截断比失败好：多写一列通常是"表头少写了"，不是不可救的结构错误。
            ncols_h = sum(c["colspan"] for c in header)
            clipped = 0
            for row in rows:
                if len(row) > ncols_h:
                    clipped += 1
                    del row[ncols_h:]
            if clipped:
                warnings.append(
                    f"table[{i}] {clipped} 行比表头宽，已截断到 {ncols_h} 列")

            ncols, _placements, grid_ok = plan_table(header, rows)
            has_merge = any(c["colspan"] > 1 or c["rowspan"] > 1
                            for row in [header] + rows for c in row)
            if has_merge and not grid_ok:
                warnings.append(f"table[{i}] 合并网格不规则，已降级为平表")
                for row in [header] + rows:
                    for c in row:
                        c["colspan"] = c["rowspan"] = 1
                ncols, _placements, _ = plan_table(header, rows)
                has_merge = False
            b["mergeOk"] = has_merge
            b["ncols"] = ncols

        elif t == "image":
            p = safe_guest_path(b.get("path"))
            if not p:
                warnings.append(f"image[{i}] illegal path {b.get('path')!r}, skipped")
                continue
            b["path"] = p
            try:
                b["widthMm"] = max(10, min(180, int(b.get("widthMm") or 150)))
            except (TypeError, ValueError):
                b["widthMm"] = 150

        elif t == "code":
            b["text"] = str(b["text"])[:MAX_TEXT]
            b["lang"] = str(b.get("lang") or "")

        elif t == "kpi":
            if not isinstance(b["items"], list):
                warnings.append(f"block[{i}] kpi items not a list, skipped")
                continue
            items = []
            for it in b["items"]:
                if isinstance(it, dict) and it.get("label") and it.get("value") is not None:
                    items.append({
                        "label": str(it["label"])[:40],
                        "value": str(it["value"])[:24],
                        "hint": str(it.get("hint") or "")[:60],
                    })
            if not items:
                warnings.append(f"block[{i}] kpi empty, skipped")
                continue
            # 卡片是单行并排画的，超过 4 张 docx 里会挤成一团（PPT 侧同理）
            if len(items) > MAX_KPI:
                warnings.append(f"block[{i}] kpi truncated {MAX_KPI}/{len(items)}")
                items = items[:MAX_KPI]
            b["items"] = items

        elif t == "toc":
            try:
                b["maxLevel"] = min(3, max(1, int(b.get("maxLevel") or 3)))
            except (TypeError, ValueError):
                b["maxLevel"] = 3

        doc["blocks"].append(b)

    doc["slides"] = _norm_slides(spec.get("slides"), warnings)
    return doc, warnings


def stats(doc):
    """给 Dart 侧回传的统计，用于日志和"这次生成了什么"的卡片文案。"""
    texts = []
    for b in doc["blocks"]:
        if b["type"] == "heading":
            texts.append(b["text"])
        elif b["type"] in ("paragraph", "quote"):
            texts.append("".join(r["t"] for r in b["runs"]))
    chars = sum(len(t) for t in texts)
    return {
        "blocks": len(doc["blocks"]),
        "chars": chars,
        "tables": sum(1 for b in doc["blocks"] if b["type"] == "table"),
        "images": sum(1 for b in doc["blocks"] if b["type"] == "image"),
        "slides": len(doc["slides"]),
        "headings": sum(1 for b in doc["blocks"] if b["type"] == "heading"),
    }
