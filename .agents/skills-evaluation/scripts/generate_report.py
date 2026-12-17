#!/usr/bin/env python3
# .agents/skills-evaluation/scripts/generate_report.py
#
# Renders the machine-readable structure check into the human report.
#
# Frontmatter status is reported in its own column and its own section. A skill
# whose frontmatter could not be parsed is a different finding from a skill that
# scores low on content, and folding the two together hides the first one.

import json
import os
import sys
from datetime import datetime

#: Frontmatter statuses that mean the file could not be read at all.
INVALID_STATUSES = {
    "missing_delimiters",
    "unterminated_frontmatter",
    "invalid_yaml",
    "not_a_mapping",
}


def _frontmatter_cell(item):
    """Renders the frontmatter status cell, marking parser fallbacks."""
    status = item.get("frontmatter_status", "n/a")
    parser = item.get("frontmatter_parser")
    if parser == "fallback":
        return f"{status} (fallback)"
    return status


def generate_report(iteration_dir):
    """Writes `report.md` next to `structure_check.json`."""
    structure_file = os.path.join(iteration_dir, "structure_check.json")
    report_file = os.path.join(iteration_dir, "report.md")

    if not os.path.exists(structure_file):
        print(f"Error: {structure_file} not found")
        return

    with open(structure_file, "r") as f:
        data = json.load(f)

    invalid = [x for x in data if x.get("frontmatter_status") in INVALID_STATUSES]
    fallback = [x for x in data if x.get("frontmatter_parser") == "fallback"]

    with open(report_file, "w") as f:
        f.write("# Skill Evaluation Report\n\n")
        f.write(f"Date: {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\n")
        f.write(f"Iteration: {os.path.basename(iteration_dir)}\n\n")

        f.write("## Summary\n\n")
        total = len(data)
        passes = len([x for x in data if x["verdict"] == "PASS"])
        needs_work = len([x for x in data if x["verdict"] == "NEEDS_WORK"])
        fails = len([x for x in data if x["verdict"] == "FAIL"])

        f.write(f"- Total Skills: {total}\n")
        f.write(f"- PASS: {passes}\n")
        f.write(f"- NEEDS_WORK: {needs_work}\n")
        f.write(f"- FAIL: {fails}\n")
        f.write(f"- Invalid frontmatter: {len(invalid)}\n")
        if fallback:
            f.write(
                f"- Scored without PyYAML (fallback parser): {len(fallback)} "
                "— install `pyyaml` for the spec parser\n"
            )
        f.write("\n")

        f.write("## Detailed Results\n\n")
        f.write(
            "| Skill | Score | Verdict | Evals | Assertions | Body lines "
            "| Name=dir | Desc <=1024 | Frontmatter |\n"
        )
        f.write(
            "|-------|-------|---------|-------|------------|-----------"
            "|---------|-------------|-------------|\n"
        )
        for item in sorted(data, key=lambda x: x["skill"]):
            f.write(
                f"| {item['skill']} | {item['score']}/{item['max_score']} | {item['verdict']} "
                f"| {item['eval_count']} | {item['assertion_count']} "
                f"| {item.get('body_lines', 'n/a')} "
                f"| {'yes' if item.get('name_matches_dir') else 'no'} "
                f"| {'yes' if item.get('description_chars', 9999) <= 1024 else 'no'} "
                f"| {_frontmatter_cell(item)} |\n"
            )

        f.write("\n## Invalid Frontmatter\n\n")
        if invalid:
            f.write("These skills could not be parsed, so their content was not scored.\n\n")
            for item in sorted(invalid, key=lambda x: x["skill"]):
                f.write(f"- `{item['skill']}`: {item['frontmatter_status']}\n")
        else:
            f.write("None.\n")

    print(f"Report generated: {report_file}")


if __name__ == "__main__":
    iter_dir = sys.argv[1] if len(sys.argv) > 1 else ".agents/skills-evaluation/iterations/iteration-1"
    generate_report(iter_dir)
