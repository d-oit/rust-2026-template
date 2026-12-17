#!/usr/bin/env bash
# tests/skills_structure_check_test.sh
#
# Regression tests for .agents/skills-evaluation/scripts/structure_check.sh.
#
# Behaviors Verified:
# 1. A top-level `name` and a folded `description` earn both presence points, so
#    valid input cannot lose two points as it did when presence was a grep that
#    required leading indentation.
# 2. Body examples and nested `metadata.name` cannot substitute for a missing
#    top-level key.
# 3. Frontmatter the parser cannot read is reported distinctly (its own status
#    and its own report section) instead of being scored as absent content.
# 4. The 1024-character description budget is measured in characters, so a
#    description of multibyte text on the boundary lands on the correct side.
# 5. The PyYAML parser and the dependency-free fallback agree on every skill in
#    the corpus, so a machine without PyYAML cannot silently change scores.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}" || exit 1

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

pass() {
  TESTS_RUN=$((TESTS_RUN + 1))
  TESTS_PASSED=$((TESTS_PASSED + 1))
  echo -e "  ${GREEN}✓ PASS:${NC} $1"
}

fail() {
  TESTS_RUN=$((TESTS_RUN + 1))
  TESTS_FAILED=$((TESTS_FAILED + 1))
  echo -e "  ${RED}✗ FAIL:${NC} $1"
}

skip() {
  TESTS_RUN=$((TESTS_RUN + 1))
  TESTS_PASSED=$((TESTS_PASSED + 1))
  echo -e "  ${YELLOW}- SKIP:${NC} $1"
}

STRUCTURE_CHECK=".agents/skills-evaluation/scripts/structure_check.sh"
PARSE_FRONTMATTER=".agents/skills-evaluation/scripts/parse_frontmatter.py"
GENERATE_REPORT=".agents/skills-evaluation/scripts/generate_report.py"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# score_of RESULTS SKILL -> the integer score, or empty when the skill is absent
score_of() {
  jq -r --arg skill "$2" '.[] | select(.skill == $skill) | .score' "$1"
}

field_of() {
  jq -r --arg skill "$2" --arg field "$3" \
    '.[] | select(.skill == $skill)
         | if has($field) then (.[$field] | tostring) else "missing" end' "$1"
}

echo "=== Running skills structure check tests ==="
echo ""

# -----------------------------------------------------------------------------
# TEST 1: The corpus scores full marks
# -----------------------------------------------------------------------------
echo "[Test 1] Scoring the repository corpus..."

CORPUS_RESULTS="${TMP_DIR}/corpus/structure_check.json"
if bash "${STRUCTURE_CHECK}" "${TMP_DIR}/corpus" >/dev/null 2>&1 && [[ -f "${CORPUS_RESULTS}" ]]; then
  pass "structure_check.sh writes structure_check.json"
else
  fail "structure_check.sh did not produce ${CORPUS_RESULTS}"
fi

# The reported bug deducted two points from every valid skill: `name` and
# `description` are unindented at the top level, and the presence greps required
# a leading space.
UNDERSCORED="$(jq -r '[.[] | select(.score < .max_score) | .skill] | join(",")' "${CORPUS_RESULTS}" 2>/dev/null)"
if [[ -z "${UNDERSCORED}" ]]; then
  pass "every skill in the corpus scores its full marks"
else
  fail "skills lost points on valid frontmatter: ${UNDERSCORED}"
fi

if [[ "$(field_of "${CORPUS_RESULTS}" harness name_matches_dir)" == "true" ]] \
  && [[ "$(field_of "${CORPUS_RESULTS}" harness frontmatter_status)" == "ok" ]]; then
  pass "the harness skill's top-level name is parsed and matches its directory"
else
  fail "the harness skill must parse its top-level name and match its directory"
fi

HARNESS_DESC_CHARS="$(field_of "${CORPUS_RESULTS}" harness description_chars)"
if [[ "${HARNESS_DESC_CHARS}" =~ ^[0-9]+$ ]] && [[ "${HARNESS_DESC_CHARS}" -gt 100 ]]; then
  pass "the harness skill's folded description is read as one value (${HARNESS_DESC_CHARS} chars)"
else
  fail "the harness folded description should parse to a full value, got '${HARNESS_DESC_CHARS}'"
fi

# -----------------------------------------------------------------------------
# TEST 2: Fixtures - body text and nested keys cannot stand in for keys
# -----------------------------------------------------------------------------
echo ""
echo "[Test 2] Scoring fixtures with missing or misleading frontmatter..."

FIXTURES="${TMP_DIR}/fixtures-skills"
mkdir -p "${FIXTURES}"

python3 - "${FIXTURES}" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])

def write(name: str, frontmatter: str, body: str, evals: int = 3) -> None:
    skill_dir = root / name
    skill_dir.mkdir(parents=True, exist_ok=True)
    (skill_dir / "SKILL.md").write_text(frontmatter + "\n" + body, encoding="utf-8")
    eval_dir = skill_dir / "evals"
    eval_dir.mkdir(exist_ok=True)
    payload = {"evals": [{"id": f"e{index}", "assertions": ["a"]} for index in range(evals)]}
    (eval_dir / "evals.json").write_text(json.dumps(payload), encoding="utf-8")

SECTIONS = "## Rationalizations\n\n| M | R |\n|---|---|\n| a | b |\n\n## Red Flags\n\n- none\n"

# Good: unindented name, folded description, metadata.category.
write(
    "good-skill",
    "---\n"
    "name: good-skill\n"
    "description: >\n"
    "  A folded description that spans lines.\n"
    "  Triggers: \"good\".\n"
    "metadata:\n"
    "  category: meta\n"
    "---\n",
    SECTIONS,
)

# Missing top-level name: the only `name:` values live in the body and in
# `metadata`, which must not earn the presence point or the directory match.
write(
    "body-name-skill",
    "---\n"
    "description: A skill whose name only appears lower down.\n"
    "metadata:\n"
    "  name: body-name-skill\n"
    "  category: meta\n"
    "---\n",
    SECTIONS + "\n  name: body-name-skill\n",
)

# No frontmatter delimiters at all: a distinct status, not a silent zero.
write(
    "no-delimiter-skill",
    "name: no-delimiter-skill\ndescription: Frontmatter without delimiters.\n",
    SECTIONS,
)

# Description budget on both sides of 1024 characters, counted in characters
# rather than bytes (the em dash is three bytes in UTF-8).
PREFIX = "Boundary "


def description_of_length(length: int) -> str:
    # "é" is two bytes in UTF-8, so a byte-based measurement lands on the wrong
    # side of the boundary while a character-based one does not.
    text = PREFIX + "é" * (length - len(PREFIX))
    assert len(text) == length, (len(text), length)
    return text

for name, length in (("boundary-1024", 1024), ("boundary-1025", 1025)):
    description = description_of_length(length)
    write(
        name,
        "---\n"
        f"name: {name}\n"
        f'description: "{description}"\n'
        "metadata:\n"
        "  category: meta\n"
        "---\n",
        SECTIONS,
    )
PY

FIXTURE_RESULTS="${TMP_DIR}/fixture-run/structure_check.json"
REPORT_OUT="${TMP_DIR}/fixture-run/report.md"
FIXTURE_LOG="${TMP_DIR}/fixture-run/log.txt"
mkdir -p "${TMP_DIR}/fixture-run"
if SKILLS_DIR="${FIXTURES}" bash "${STRUCTURE_CHECK}" "${TMP_DIR}/fixture-run" >"${FIXTURE_LOG}" 2>&1; then
  pass "structure_check.sh runs against a fixture skills directory"
else
  fail "structure_check.sh failed on fixtures: $(cat "${FIXTURE_LOG}")"
fi

if [[ "$(score_of "${FIXTURE_RESULTS}" good-skill)" == "9" ]]; then
  pass "a top-level name and a folded description earn both presence points"
else
  fail "a well-formed skill must score 9, got $(score_of "${FIXTURE_RESULTS}" good-skill)"
fi

if [[ "$(field_of "${FIXTURE_RESULTS}" body-name-skill name_matches_dir)" == "false" ]] \
  && [[ "$(score_of "${FIXTURE_RESULTS}" body-name-skill)" -lt 9 ]]; then
  pass "body and metadata name values do not satisfy the top-level name"
else
  fail "nested/body name values must not earn the name or directory-match point"
fi

if [[ "$(field_of "${FIXTURE_RESULTS}" no-delimiter-skill frontmatter_status)" == "missing_delimiters" ]]; then
  pass "a file without frontmatter delimiters is reported as missing_delimiters"
else
  fail "a file without delimiters must report status missing_delimiters, got $(field_of "${FIXTURE_RESULTS}" no-delimiter-skill frontmatter_status)"
fi

if [[ "$(field_of "${FIXTURE_RESULTS}" no-delimiter-skill has_name)" == "false" ]] \
  && [[ "$(field_of "${FIXTURE_RESULTS}" no-delimiter-skill has_description)" == "false" ]]; then
  pass "an unparseable skill earns no frontmatter presence points"
else
  fail "unparseable frontmatter must not earn presence points"
fi

if [[ "$(field_of "${FIXTURE_RESULTS}" boundary-1024 description_chars)" == "1024" ]] \
  && [[ "$(field_of "${FIXTURE_RESULTS}" boundary-1025 description_chars)" == "1025" ]]; then
  pass "the description budget counts characters, not bytes (é on both sides of 1024)"
else
  fail "description length must be measured in characters: 1024 gave $(field_of "${FIXTURE_RESULTS}" boundary-1024 description_chars), 1025 gave $(field_of "${FIXTURE_RESULTS}" boundary-1025 description_chars)"
fi

python3 "${GENERATE_REPORT}" "${TMP_DIR}/fixture-run" >/dev/null 2>&1
if grep -q "Invalid Frontmatter" "${REPORT_OUT}" 2>/dev/null \
  && grep -q "no-delimiter-skill" "${REPORT_OUT}" 2>/dev/null; then
  pass "the generated report names invalid frontmatter in its own section"
else
  fail "the report must list invalid frontmatter distinctly: $(tail -5 "${REPORT_OUT}" 2>/dev/null)"
fi

# -----------------------------------------------------------------------------
# TEST 3: Parser equivalence
# -----------------------------------------------------------------------------
echo ""
echo "[Test 3] Comparing the PyYAML parser with the dependency-free fallback..."

if python3 -c 'import yaml' >/dev/null 2>&1; then
  PYYAML_JSON="${TMP_DIR}/pyyaml.json"
  FALLBACK_JSON="${TMP_DIR}/fallback.json"
  python3 "${PARSE_FRONTMATTER}" --parser pyyaml --skills-dir .agents/skills >"${PYYAML_JSON}" 2>/dev/null
  python3 "${PARSE_FRONTMATTER}" --parser fallback --skills-dir .agents/skills >"${FALLBACK_JSON}" 2>/dev/null

  FIELDS='["skill","name","description_chars","category","has_name","has_description","has_category","body_lines","status"]'
  if [[ "$(jq -c --argjson fields "${FIELDS}" 'map(. as $item | $fields | map($item[.]))' "${PYYAML_JSON}")" \
        == "$(jq -c --argjson fields "${FIELDS}" 'map(. as $item | $fields | map($item[.]))' "${FALLBACK_JSON}")" ]]; then
    pass "both parsers agree on every field for every skill in the corpus"
  else
    fail "the fallback parser disagrees with PyYAML on at least one skill"
  fi
else
  skip "PyYAML is not installed, so parser equivalence cannot be compared (the corpus was still scored)"
fi

# -----------------------------------------------------------------------------
# SUMMARY
# -----------------------------------------------------------------------------
echo ""
echo "========================================"
echo "Skills Structure Check Test Summary"
echo "========================================"
echo "Total assertions verified: ${TESTS_RUN}"
echo -e "${GREEN}Passed: ${TESTS_PASSED}${NC}"

if [[ ${TESTS_FAILED} -gt 0 ]]; then
  echo -e "${RED}Failed: ${TESTS_FAILED}${NC}"
  exit 1
fi

echo -e "${GREEN}All skills structure check tests PASSED!${NC}"
exit 0
