---
name: documents
description: 生成 Word(.docx) / PowerPoint(.pptx) / PDF。用户要求"整理成文档/周报/方案/汇报/PPT/导出 PDF"时使用。
requires: workspace-write
---

# 文档生成

你不是在写代码。你在**填一份结构化内容（Document IR）**，渲染器负责排版。

调用 `document_render` 时，把整份 IR **内联**作为 `spec` 参数传进去：

```
document_render(format="docx", spec={"meta": {...}, "blocks": [...]})
```

`spec` 必须是 JSON **对象**：不是文件路径，不是 JSON 字符串，也不能省略。
文档内容全部写在 `spec` 里，不要摊平到顶层参数。
渲染器返回成品文件路径。

## 何时用

- "帮我写一份周报 / 方案 / 合同 / 报告"→ 先出内容，再调 `document_render(format="docx")`
- "做个 PPT / 汇报材料"→ 用 `slides`，`format="pptx"`
- "导出成 PDF 发我"→ `format="pdf"`
- 用户要"改一下刚才那份" → `list_dir /chat/outputs/docgen/` 找到最近一次的目录，
  用 `read_file` 读回其中的 `spec.json`，改完再 `document_render`

## 铁律

1. **只输出内容，不输出排版指令。** 不要写"字号 16、加粗、居中"这类话，版式由渲染器决定。
2. **不写 Markdown 标记。** 段落里不要出现 `**粗体**`、`# 标题`、`- 列表`。
   标题用 `heading` 块，列表用 `bullets` 块，强调用 `runs`。
3. **图片必须是已存在文件。** 先用 `view_image` 或让用户上传，路径写 guest 路径
   （`/workspace/...`、`/chat/...`）。**绝不写 base64，绝不写宿主路径。**
4. **不要一次生成超长文档。** 超过 60 个 block 就先出骨架 + 目录，再问用户要不要补。
5. **表格不超过 12 列 / 200 行。** 超了就拆成两张表。
6. **中文标点用中文标点。** `，。：；""` 不用 `,.:;""`。

## 版式约定

| 内容 | 用什么 |
|---|---|
| 文档主标题 | `meta.title`（不要自己写一个 heading 当标题） |
| 章节 | `heading` level 1 |
| 小节 | `heading` level 2 / 3 |
| 正文 | `paragraph` |
| 并列要点 | `bullets`（3~5 条最佳，超过 7 条考虑拆节） |
| 数据 | `table`，第一行表头 |
| 关键指标（2~4 个） | `kpi` |
| 引用/结论 | `quote` |
| 代码/命令 | `code` |

## 格式选择

- 用户说"文档/报告/周报/合同" → `docx`
- 用户说"PPT/汇报/演示" → `pptx`（这时 `blocks` 可以省略，只写 `slides`）
- 用户说"PDF/发出去看/打印" → `pdf`
- 用户没说 → `docx`

## 示例（最小可用）

```json
{
  "meta": { "title": "2026 Q4 市场调研周报", "author": "张三" },
  "blocks": [
    { "type": "heading", "level": 1, "text": "本周结论" },
    { "type": "kpi", "items": [
        { "label": "新增线索", "value": "1,284", "hint": "环比 +22%" },
        { "label": "转化率", "value": "3.7%", "hint": "环比 +0.4pt" }
    ]},
    { "type": "paragraph", "runs": [
        { "t": "本周线索量环比增长 " }, { "t": "22%", "b": true },
        { "t": "，主要来自搜索渠道的预算倾斜。" }
    ]},
    { "type": "heading", "level": 2, "text": "分渠道数据" },
    { "type": "table",
      "header": ["渠道", "线索", "成本"],
      "rows": [["搜索", "620", "¥12.4"], ["信息流", "664", "¥9.8"]] }
  ]
}
```

## PPT 怎么写（`slides`）

`format="pptx"` 时用 `slides` 数组代替 `blocks`。**一页一个观点**，标题 ≤ 20 字，
每条 bullet ≤ 30 字且不超过 5 条——超了就是页数问题，不是字号问题。

| layout | 必填 | 可选 | 用在哪 |
|---|---|---|---|
| `title` | `title` | `subtitle` | 只用于封面（不写也会自动生成一页） |
| `section` | `title` | `subtitle` | 章节过渡页，**不要连着用两次** |
| `bullets` | `title`、`bullets[]` | — | 最常用。`bullets` 里每项 `{text}` 或 `{runs:[...]}`，可带 `level`(0–2) |
| `twoCol` | `title`、`left[]`、`right[]` | — | 对比（优势/风险、现状/目标） |
| `imageRight` | `title`、`image{path,caption}` | `bullets[]` | 左文右图。图必须是已存在文件 |
| `table` | `title`、`header[]`、`rows[][]` | — | 列数 ≤ 6（投影上看不清更多） |
| `quote` | `text` | `title` | 结论页、金句页 |
| `kpi` | `title`、`items[]` | — | 2–4 个大数字，每项 `{label,value}` |

```json
{
  "meta": { "title": "2026 Q4 复盘" },
  "slides": [
    { "layout": "section", "title": "第一部分", "subtitle": "数据概览" },
    { "layout": "bullets", "title": "三个关键发现", "bullets": [
        { "runs": [{ "t": "增速", "b": true }, { "t": "：同比 +38%" }] },
        { "text": "结构：B 端贡献 62%" },
        { "text": "华东区提前完成", "level": 1 }
    ], "notes": "讲的时候强调同比增长" },
    { "layout": "table", "title": "分渠道数据",
      "header": ["渠道", "GMV", "同比"],
      "rows": [["线上", "1.2 亿", "+41%"], ["线下", "0.7 亿", "+12%"]] }
  ]
}
```

## 字段速查

| 字段 | 形态 | 说明 |
|---|---|---|
| `runs` | `[{t, b?, i?, code?}]` | `t` 是文本片段，`b`=粗 `i`=斜 `code`=等宽。**不要写 `**粗**` 标记** |
| 段落 | `{type:"paragraph", runs:[...]}` 或 `{type:"paragraph", text:"..."}` | `text` 是快捷方式，渲染器只解析一次 |
| 表格单元格 | `"纯文本"` 或 `{text, colspan?, rowspan?}` | 合并时**跨占的格可以省略**，渲染器会自动对齐 |
| `bullets[].level` | 0–3 | 0 = 一级，超过 3 一律按 3 处理 |

## 出错怎么修

工具会返回可读错误。按类型处理，**不要盲目重试同一种写法**：

| 错误 | 怎么办 |
|---|---|
| `IR 不合法：block[3] table missing ['rows']` | 补上缺的字段，重试 |
| `IR 不合法：image[2] illegal path` | 图片路径必须在 `/workspace`、`/chat`、`/skills` 下，用 `list_dir` 确认文件真实存在 |
| `文档运行环境损坏` | 告诉用户在设置里"修复文档环境"，**本次不要重试** |
| `存储空间不足` | 提示用户清理，不要重试 |
