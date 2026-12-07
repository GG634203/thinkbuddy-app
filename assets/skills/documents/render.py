#!/usr/bin/env python3
"""docgen 唯一入口。Dart 侧只跟这个文件打交道。

用法：
  render.py --spec /chat/outputs/docgen/<bucket>/spec.json --format docx \
            --out /chat/outputs/docgen/<bucket>/report        # 扩展名由渲染器补
  render.py --spec spec.json --format docx,pdf --out out/report        # 多格式，一次启动
  render.py --selftest                                                 # 构建期自检
  render.py --probe                                                    # 环境体检

约定（与 Dart 侧 document_environment.dart 的 DocumentEnvironment.render 一一对应）：
  stdout 每行一个 JSON：{"t":"progress","pct":30,"msg":"..."}
  最后一行为：        {"t":"done","files":[...],"stats":{...},"warnings":[...]}
  失败：              {"t":"error","code":"...","msg":"..."} + 非零退出码

退出码：
  0 成功
  2 参数错误 / spec 读不出来
  3 依赖缺失（Dart 视为"环境损坏"，提示修复而不是重试）
  4 渲染失败（IR 本身有问题，把 msg 回喂给模型改）
  5 写文件失败（多为磁盘满）
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

EXIT_BAD_ARGS = 2
EXIT_NO_DEPS = 3
EXIT_RENDER = 4
EXIT_IO = 5


def emit(**kw):
    sys.stdout.write(json.dumps(kw, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def progress(pct, msg):
    emit(t="progress", pct=max(0, min(100, int(pct))), msg=msg)


# --------------------------------------------------------------------------
# 依赖守卫：解压即用的核心——镜像好在就什么都不用做，坏了就明确报 3
# --------------------------------------------------------------------------

REQUIRED = {
    "docx": "python-docx",
    "pptx": "python-pptx",
    "fpdf": "fpdf2",
    "lxml": "lxml",
    "PIL": "Pillow",
}

# 按格式取最小依赖集：只出 pdf 就不该因为 pptx 缺失而失败
NEED = {
    "docx": ("docx", "lxml"),
    "pptx": ("pptx", "lxml", "PIL"),
    "pdf": ("fpdf", "PIL"),
}


def check_deps(formats):
    import importlib
    import importlib.metadata as md

    want = set()
    for f in formats:
        want.update(NEED.get(f, ()))
    missing, versions = [], {}
    for mod in sorted(want):
        try:
            importlib.import_module(mod)
        except Exception as e:                      # noqa: BLE001
            missing.append(f"{mod}({REQUIRED.get(mod, mod)}): {e}")
            continue
        try:
            versions[REQUIRED.get(mod, mod)] = md.version(REQUIRED.get(mod, mod))
        except Exception:                            # noqa: BLE001
            versions[REQUIRED.get(mod, mod)] = "?"
    return missing, versions


# --------------------------------------------------------------------------
# self test / probe
# --------------------------------------------------------------------------

SELFTEST_SPEC = {
    "meta": {"title": "自检文档"},
    "blocks": [
        {"type": "heading", "level": 1, "text": "一级标题"},
        {"type": "paragraph", "runs": [{"t": "中文正文", "b": True}, {"t": "，含表格与分页。"}]},
        {"type": "bullets", "items": [{"text": "第一项"}, {"text": "第二项", "level": 1}]},
        {"type": "table", "header": ["渠道", "GMV"], "rows": [["线上", "1.2 亿"]]},
        {"type": "kpi", "items": [{"label": "增速", "value": "+38%"}]},
        {"type": "pageBreak"},
        {"type": "paragraph", "text": "第二页。"},
    ],
}


def do_selftest():
    import tempfile

    missing, versions = check_deps(["docx", "pdf"])
    if missing:
        emit(t="error", code="deps", msg="; ".join(missing))
        return EXIT_NO_DEPS
    print("deps:", json.dumps(versions, ensure_ascii=False))

    with tempfile.TemporaryDirectory() as td:
        out = os.path.join(td, "selftest.docx")
        rc = _render(SELFTEST_SPEC, "docx", out, quiet=True)
        if rc != 0:
            return rc
        size = os.path.getsize(out)
        if size < 2000:
            print(f"selftest: docx too small ({size} bytes)")
            return EXIT_RENDER
        # 读回来验一遍结构，确认不是"能写不能读"
        import docx
        d = docx.Document(out)
        assert len(d.paragraphs) >= 3, "paragraphs missing"
        assert len(d.tables) >= 1, "table missing"
        # 中文必须真在 XML 里（不是被转义成方框/空）
        xml = d.element.xml
        assert "中文正文" in xml, "CJK text lost"
        print(f"selftest: docx ok, {size} bytes, {len(d.paragraphs)} paragraphs, "
              f"{len(d.tables)} tables")
    return 0


def do_probe():
    missing, versions = check_deps(["docx", "pptx", "pdf"])
    emit(t="probe", ok=not missing, missing=missing, versions=versions)
    return 0 if not missing else EXIT_NO_DEPS


# --------------------------------------------------------------------------
# 渲染
# --------------------------------------------------------------------------

def _render(spec_obj, fmt, out_path, quiet=False):
    import ir

    doc, warnings = ir.normalize(spec_obj)
    st = ir.stats(doc)

    if not quiet:
        progress(20, f"已规范化 {st['blocks']} 个块")

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)

    try:
        if fmt == "docx":
            import render_docx
            render_docx.render(doc, out_path)
        elif fmt == "pptx":
            import render_pptx
            n = render_pptx.render(doc, out_path)
            if isinstance(n, int):
                st["slides"] = n          # 含封面，比 len(doc["slides"]) 准
            # 多格式时 stats 会被后一个格式覆盖，这里取 max 而不是直接赋值
            slides = doc.get("slides") or []
            st["tables"] = max(st.get("tables", 0),
                               sum(1 for s in slides if s.get("layout") == "table"))
            st["images"] = max(st.get("images", 0),
                               sum(1 for s in slides if s.get("image")))
        elif fmt == "pdf":
            import render_pdf
            render_pdf.render(doc, out_path)
        else:
            raise ValueError(f"unknown format {fmt}")
    except ImportError as e:
        emit(t="error", code="deps", msg=f"{fmt}: {e}")
        return EXIT_NO_DEPS
    except OSError as e:
        emit(t="error", code="io", msg=f"{out_path}: {e}")
        return EXIT_IO
    except Exception as e:                          # noqa: BLE001
        emit(t="error", code="render",
             msg=f"{type(e).__name__}: {e}",
             trace=traceback.format_exc(limit=4))
        return EXIT_RENDER

    if not quiet:
        progress(90, f"{fmt} 已写出")
    _LAST["warnings"] = warnings
    _LAST["stats"] = st
    return 0


_LAST = {"warnings": [], "stats": {}}


def main(argv=None):
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--spec")
    ap.add_argument("--format", default="docx")
    ap.add_argument("--out")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--probe", action="store_true")
    a = ap.parse_args(argv)

    if a.selftest:
        return do_selftest()
    if a.probe:
        return do_probe()

    if not a.spec or not a.out:
        emit(t="error", code="args", msg="--spec and --out are required")
        return EXIT_BAD_ARGS

    formats = [x.strip().lower() for x in a.format.split(",") if x.strip()]
    bad = [f for f in formats if f not in NEED]
    if bad:
        emit(t="error", code="args", msg=f"unsupported format {bad}")
        return EXIT_BAD_ARGS

    missing, versions = check_deps(formats)
    if missing:
        # 这一条是"解压即用"的兜底：镜像坏 → 明确告诉 Dart 修环境，不要重试
        emit(t="error", code="deps", msg="; ".join(missing), versions=versions)
        return EXIT_NO_DEPS

    try:
        with open(a.spec, "r", encoding="utf-8") as f:
            spec_obj = json.load(f)
    except Exception as e:                          # noqa: BLE001
        emit(t="error", code="spec", msg=f"{a.spec}: {e}")
        return EXIT_BAD_ARGS

    progress(5, "已读取 spec")

    files = []
    multi = len(formats) > 1
    for i, fmt in enumerate(formats):
        base, ext = os.path.splitext(a.out)
        target = f"{base}.{fmt}" if multi or not ext else a.out
        if multi and not base:
            target = f"{a.out}.{fmt}"
        progress(10 + int(70 * i / max(1, len(formats))), f"渲染 {fmt}")
        rc = _render(spec_obj, fmt, target)
        if rc != 0:
            return rc
        files.append(target)

    emit(t="done", files=files, stats=_LAST["stats"], warnings=_LAST["warnings"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
