#!/usr/bin/env python3
"""Generate assets/personas/personas.json from DeepTutor persona presets.

Each preset is `<presets>/<slug>/PERSONA.md`: a YAML frontmatter block followed
by the Markdown body. Only the frontmatter fields this app consumes are read
(name, display_name, description, category); the body is copied verbatim so the
runtime never parses Markdown or YAML.

Run from anywhere:

    py tool/gen_personas.py
    py tool/gen_personas.py --source /path/to/presets --output /tmp/personas.json
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

DEFAULT_SOURCE = Path(r"D:\pywork\DeepTutor\deeptutor\services\persona\presets")
DEFAULT_OUTPUT = (
    Path(__file__).resolve().parent.parent / "assets" / "personas" / "personas.json"
)

# The presets this feature was specified against. A mismatch fails generation so
# a renamed or added preset directory cannot silently change the shipped set.
EXPECTED_DISPLAY_NAMES = {
    "teacher": "老师",
    "peer": "学伴",
    "research-assistant": "研究助理",
}

_DELIMITER = re.compile(r"^---[ \t]*$", re.MULTILINE)


def split_document(text: str) -> tuple[str, str]:
    """Return (frontmatter, body) with the body kept byte-for-byte."""
    opening = _DELIMITER.match(text)
    if opening is None:
        raise ValueError("missing opening --- frontmatter delimiter")
    closing = _DELIMITER.search(text, opening.end())
    if closing is None:
        raise ValueError("missing closing --- frontmatter delimiter")
    return text[opening.end() : closing.start()], text[closing.end() :]


def _unquote(value: str) -> str:
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        inner = value[1:-1]
        if value[0] == "'":
            return inner.replace("''", "'")
        return inner.replace('\\"', '"').replace("\\\\", "\\")
    return value


def parse_frontmatter(front: str) -> dict[str, str]:
    """Parse the YAML subset the presets use (scalars plus folded continuations).

    Continuation lines are joined with a single space, matching YAML's folded
    scalar rule, so a description wrapped across lines is not truncated.
    """
    data: dict[str, str] = {}
    key: str | None = None
    literal = False
    for raw in front.splitlines():
        if not raw.strip():
            if key is not None and literal:
                data[key] += "\n"
            continue
        if raw[0] not in " \t" and ":" in raw:
            name, value = raw.split(":", 1)
            key = name.strip()
            value = value.strip()
            literal = value in ("|", "|-", "|+")
            folded = value in (">", ">-", ">+")
            data[key] = "" if (literal or folded) else _unquote(value)
            continue
        if key is None:
            continue
        line = raw.strip()
        current = data.get(key, "")
        if literal:
            data[key] = f"{current}\n{line}" if current else line
        else:
            data[key] = f"{current} {line}".strip() if current else line
    return data


def build_item(slug: str, document: str) -> dict[str, str]:
    front, body = split_document(document)
    meta = parse_frontmatter(front)
    display_name = (
        meta.get("display_name") or meta.get("name") or slug
    ).strip()
    return {
        "slug": slug,
        "displayName": display_name,
        "category": (meta.get("category") or "general").strip() or "general",
        "description": (meta.get("description") or "").strip(),
        "body": body,
    }


def generate(source: Path) -> dict:
    if not source.is_dir():
        raise SystemExit(f"preset directory not found: {source}")
    items: list[dict[str, str]] = []
    skipped: list[str] = []
    for directory in sorted(source.iterdir(), key=lambda path: path.name):
        if not directory.is_dir():
            continue
        document_path = directory / "PERSONA.md"
        if not document_path.is_file():
            continue
        try:
            item = build_item(
                directory.name, document_path.read_text(encoding="utf-8-sig")
            )
        except ValueError as error:
            raise SystemExit(f"{document_path}: {error}") from error
        if not item["body"].strip():
            skipped.append(directory.name)
            print(f"warning: skipping {directory.name}: empty body", file=sys.stderr)
            continue
        if not item["description"]:
            print(
                f"warning: {directory.name}: empty description", file=sys.stderr
            )
        items.append(item)

    if not items:
        raise SystemExit("no personas generated")

    by_slug = {item["slug"]: item["displayName"] for item in items}
    for slug, expected in EXPECTED_DISPLAY_NAMES.items():
        actual = by_slug.get(slug)
        if actual != expected:
            raise SystemExit(
                f"display name check failed for {slug}: {actual!r} != {expected!r}"
            )

    categories: dict[str, int] = {}
    for item in items:
        categories[item["category"]] = categories.get(item["category"], 0) + 1

    print(f"generated {len(items)} personas ({len(skipped)} skipped)")
    print(
        "categories: "
        + ", ".join(f"{name}={count}" for name, count in sorted(categories.items()))
    )
    for slug, expected in EXPECTED_DISPLAY_NAMES.items():
        print(f"check {slug}: {by_slug[slug]}")

    return {
        "version": 1,
        "generatedFrom": "deeptutor/services/persona/presets",
        "items": items,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()

    payload = generate(args.source)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    print(f"wrote {args.output}")


if __name__ == "__main__":
    main()
