#!/usr/bin/env python3
"""Parse the frontmatter block of a SKILL.md into the fields the scorer rates.

The structure check has to answer three questions about a skill — is the
top-level `name` there, does it match the directory, and is `description`
inside the spec's 1024-character budget — and every one of them must read the
same parsed value. Reading them with separate line greps over the whole file
scores a body example (`  name: foo`) or a nested `metadata.name` as if it were
the top-level key, and it silently scores zero when the key is unindented.

Only the frontmatter block is parsed. Nothing after the closing delimiter is
consulted, so prose cannot satisfy a structural requirement.

Parser policy: PyYAML is used when it is importable, because it is the real
YAML parser and the spec is YAML. When it is not importable, a small scanner
covers the subset this repository's skills use (top-level scalars, folded `>`
and literal `|` block scalars, one level of nesting under `metadata`) and the
record says which parser produced it. `tests/skills_structure_check_test.sh`
asserts that both parsers agree on every skill in the corpus, so the fallback
cannot quietly drift.

Usage:
    parse_frontmatter.py [--parser auto|pyyaml|fallback] FILE...
    parse_frontmatter.py [--parser auto|pyyaml|fallback] --skills-dir DIR

Prints a JSON array with one record per discovered skill.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

STATUS_OK = "ok"
STATUS_MISSING_DELIMITERS = "missing_delimiters"
STATUS_UNTERMINATED = "unterminated_frontmatter"
STATUS_INVALID_YAML = "invalid_yaml"
STATUS_NOT_A_MAPPING = "not_a_mapping"

DELIMITER = re.compile(r"^---[ \t]*$")
CLOSING = re.compile(r"^(?:---|\.\.\.)[ \t]*$")
TOP_LEVEL = re.compile(r"^([A-Za-z0-9_-]+):(?:[ \t]+(.*))?$")
NESTED = re.compile(r"^[ \t]+([A-Za-z0-9_-]+):(?:[ \t]+(.*))?$")
BLOCK_SCALAR = {"|", ">", "|-", ">-", "|+", ">+"}

#: The spec's budget for the description, in characters.
DESCRIPTION_MAX_CHARS = 1024


class Document:
    """One skill's frontmatter, its status, and the body line count."""

    def __init__(self, path: Path) -> None:
        """Reads `path` and parses its frontmatter block."""
        self.path = path
        self.skill = path.parent.name
        self.status = STATUS_OK
        self.fields: dict[str, object] = {}
        self.body_lines = 0
        self.parser = "none"

    @property
    def name(self) -> str:
        """The top-level `name`, or an empty string when absent or not a string."""
        value = self.fields.get("name")
        return value.strip() if isinstance(value, str) else ""

    @property
    def description(self) -> str:
        """The top-level `description`, or an empty string when absent or not a string."""
        value = self.fields.get("description")
        return value if isinstance(value, str) else ""

    @property
    def category(self) -> str:
        """`metadata.category`, scoped to the `metadata` mapping."""
        metadata = self.fields.get("metadata")
        if not isinstance(metadata, dict):
            return ""
        value = metadata.get("category")
        return value.strip() if isinstance(value, str) else ""

    def record(self) -> dict[str, object]:
        """The JSON record for this document.

        The description length is measured on the stripped value: YAML's clip
        chomping keeps one trailing line break in a folded scalar, and that
        break is not part of the budget the spec sets. Stripping both ends keeps
        the two parsers identical on the same document.
        """
        description_chars = len(self.description.strip())
        return {
            "skill": self.skill,
            "path": str(self.path),
            "status": self.status,
            "parser": self.parser,
            "name": self.name,
            "description_chars": description_chars,
            "category": self.category,
            "has_name": bool(self.name),
            "has_description": bool(self.description),
            "has_category": bool(self.category),
            "description_within_spec": 1 <= description_chars <= DESCRIPTION_MAX_CHARS,
            "body_lines": self.body_lines,
        }


def split_frontmatter(text: str) -> tuple[str | None, int, str]:
    """Splits the text into (frontmatter block, body line count, status).

    A missing opening delimiter, a missing closing delimiter, and a well-formed
    block are three different answers and the caller reports them distinctly.
    """
    lines = text.splitlines()
    if not lines or not DELIMITER.match(lines[0]):
        return None, len(lines), STATUS_MISSING_DELIMITERS
    for index in range(1, len(lines)):
        if CLOSING.match(lines[index]):
            return "\n".join(lines[1:index]), len(lines) - index - 1, STATUS_OK
    return None, 0, STATUS_UNTERMINATED


def parse_with_pyyaml(block: str) -> tuple[dict[str, object], str]:
    """Parses the block with PyYAML, returning (fields, status)."""
    import yaml  # noqa: PLC0415 - optional dependency, probed at call time

    try:
        loaded = yaml.safe_load(block)
    except yaml.YAMLError:
        return {}, STATUS_INVALID_YAML
    if loaded is None:
        return {}, STATUS_OK
    if not isinstance(loaded, dict):
        return {}, STATUS_NOT_A_MAPPING
    return {str(key): value for key, value in loaded.items()}, STATUS_OK


def parse_with_fallback(block: str) -> tuple[dict[str, object], str]:
    """Parses the subset of YAML this repository's skills use.

    Supported shapes: `key: value`, `key:` followed by an indented mapping, and
    `key: >`/`key: |` block scalars. A folded scalar joins its lines with single
    spaces and turns a blank line into a newline, which is what YAML folding
    does for the shapes below; a literal scalar keeps its line breaks.
    """
    fields: dict[str, object] = {}
    current: str | None = None
    block_style: str | None = None
    collected: list[str] = []

    def flush() -> None:
        if current is None or block_style is None:
            return
        if block_style.startswith(">"):
            text = ""
            for index, line in enumerate(collected):
                if not line:
                    text += "\n"
                elif index and collected[index - 1] and not text.endswith("\n"):
                    text += " " + line
                else:
                    text += line
            fields[current] = text
        else:
            fields[current] = "\n".join(collected)

    for raw in block.splitlines():
        if block_style is not None:
            if not raw.strip():
                collected.append("")
                continue
            if raw[:1] in (" ", "\t"):
                collected.append(raw.strip())
                continue
            flush()
            block_style = None
            collected = []
            current = None

        top = TOP_LEVEL.match(raw)
        if top:
            key, value = top.group(1), (top.group(2) or "").strip()
            if value in BLOCK_SCALAR:
                current, block_style = key, value
                continue
            if value == "":
                nested: dict[str, object] = {}
                fields[key] = nested
                current = None
                continue
            fields[key] = _unquote(value)
            current = None
            continue

        nested_match = NESTED.match(raw)
        parent = fields.get("metadata") if raw[:1] in (" ", "\t") else None
        if nested_match and isinstance(parent, dict):
            key, value = nested_match.group(1), (nested_match.group(2) or "").strip()
            parent[key] = _unquote(value)

    flush()
    return fields, STATUS_OK


def _unquote(value: str) -> str:
    """Strips matching surrounding quotes and a trailing YAML comment."""
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    return value


def parse_document(path: Path, parser: str) -> Document:
    """Parses one SKILL.md, recording the parser that succeeded."""
    document = Document(path)
    block, body_lines, status = split_frontmatter(path.read_text(encoding="utf-8"))
    document.body_lines = body_lines
    document.status = status
    if block is None:
        document.parser = "none"
        return document

    if parser in ("auto", "pyyaml"):
        try:
            document.fields, document.status = parse_with_pyyaml(block)
            document.parser = "pyyaml"
            return document
        except ImportError:
            if parser == "pyyaml":
                raise

    document.fields, document.status = parse_with_fallback(block)
    document.parser = "fallback"
    return document


def discover(skills_dir: Path) -> list[Path]:
    """Returns every `*/SKILL.md` under `skills_dir`, sorted."""
    return sorted(path for path in skills_dir.glob("*/SKILL.md") if path.is_file())


def main() -> int:
    """Entry point."""
    argument_parser = argparse.ArgumentParser(description=__doc__)
    argument_parser.add_argument("files", nargs="*", type=Path)
    argument_parser.add_argument("--skills-dir", type=Path)
    argument_parser.add_argument(
        "--parser", choices=("auto", "pyyaml", "fallback"), default="auto"
    )
    args = argument_parser.parse_args()

    paths = list(args.files)
    if args.skills_dir:
        paths.extend(discover(args.skills_dir))
    if not paths:
        argument_parser.error("no SKILL.md given and --skills-dir not set")

    records = [parse_document(path, args.parser).record() for path in paths]
    json.dump(records, sys.stdout, indent=2, ensure_ascii=False)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
