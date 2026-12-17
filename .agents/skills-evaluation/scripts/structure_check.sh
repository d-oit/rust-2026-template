#!/bin/bash
# .agents/skills-evaluation/scripts/structure_check.sh
#
# set -u matters here: a signal variable that is referenced but never assigned
# silently scores zero, which reads as a passing check. That exact bug shipped
# once (body_within_budget) and ShellCheck did not flag it.
#
# Frontmatter is parsed once, by parse_frontmatter.py, and every frontmatter
# signal reads that one record. Separate line greps over the whole file used to
# score valid input as absent (an unindented `name:`) and to accept body text or
# `metadata.name` as if it were the top-level key.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Overridable so the scoring rules can be exercised against fixtures without
# writing into the repository's own skills directory.
SKILLS_DIR="${SKILLS_DIR:-.agents/skills}"
ITERATION_DIR=${1:-".agents/skills-evaluation/iterations/baseline"}
RESULTS="$ITERATION_DIR/structure_check.json"

# Nine scored signals: name, description, metadata.category, Rationalizations,
# Red Flags, name==directory, description inside the spec budget, body inside
# this repo's tighter line budget, and at least three evals.
MAX_SCORE=9

mkdir -p "$ITERATION_DIR"

if ! FRONTMATTER=$(python3 "$SCRIPT_DIR/parse_frontmatter.py" --skills-dir "$SKILLS_DIR"); then
    echo "parse_frontmatter.py failed; refusing to score skills it could not read" >&2
    exit 1
fi

RECORDS="$(mktemp)"
trap 'rm -f "$RECORDS"' EXIT
printf '' > "$RECORDS"

INVALID_FRONTMATTER=()
FALLBACK_PARSED=()

while IFS= read -r skill; do
    skill_md="$SKILLS_DIR/$skill/SKILL.md"
    evals_json="$SKILLS_DIR/$skill/evals/evals.json"
    record=$(jq -c --arg skill "$skill" 'map(select(.skill == $skill))[0]' <<<"$FRONTMATTER")
    [ "$record" = "null" ] && continue

    frontmatter_status=$(jq -r '.status' <<<"$record")
    frontmatter_parser=$(jq -r '.parser' <<<"$record")
    has_name=$(jq -r '.has_name' <<<"$record")
    has_desc=$(jq -r '.has_description' <<<"$record")
    has_cat=$(jq -r '.has_category' <<<"$record")
    fm_name=$(jq -r '.name' <<<"$record")
    desc_len=$(jq -r '.description_chars' <<<"$record")
    desc_in_spec=$(jq -r '.description_within_spec' <<<"$record")
    body_lines=$(jq -r '.body_lines' <<<"$record")

    [ "$frontmatter_status" != "ok" ] && INVALID_FRONTMATTER+=("$skill:$frontmatter_status")
    [ "$frontmatter_parser" = "fallback" ] && FALLBACK_PARSED+=("$skill")

    # Section checks. Rationalizations/Red Flags score because the 2026
    # SKILL.md smell study (arXiv:2607.01456, 238 skills) found the absence of
    # rationalization-suppression guidance to be the single most prevalent
    # defect at 94%. A "When to Use" section is deliberately NOT scored: the
    # body loads only after the tier-1 description has already selected the
    # skill, so it cannot influence triggering.
    has_rational=$(grep -cE "^## Rationalizations" "$skill_md" || true)
    has_flags=$(grep -cE "^## Red Flags" "$skill_md" || true)

    # Spec conformance: name must match the directory, description <= 1024 chars.
    name_matches_dir=$([ "$fm_name" = "$skill" ] && echo 1 || echo 0)

    # Body size. The open spec recommends <500 lines; this repo budgets 250 so
    # the always-loaded instruction set stays small.
    body_within_budget=$([ "$body_lines" -le 250 ] && echo 1 || echo 0)

    # Evals
    eval_count=0
    assertion_count=0
    if [ -f "$evals_json" ]; then
        eval_count=$(jq '.evals | length' "$evals_json" 2>/dev/null)
        [ -z "$eval_count" ] && eval_count=0
        assertion_count=$(jq '[.evals[].assertions // [] | length] | add // 0' "$evals_json" 2>/dev/null)
        [ -z "$assertion_count" ] && assertion_count=0
    fi

    # Calculate score
    score=0
    [ "$has_name" = true ] && score=$((score + 1))
    [ "$has_desc" = true ] && score=$((score + 1))
    [ "$has_cat" = true ] && score=$((score + 1))
    [ "$has_rational" -ge 1 ] && score=$((score + 1))
    [ "$has_flags" -ge 1 ] && score=$((score + 1))
    [ "$name_matches_dir" -eq 1 ] && score=$((score + 1))
    [ "$desc_in_spec" = true ] && score=$((score + 1))
    [ "$body_within_budget" -eq 1 ] && score=$((score + 1))
    [ "$eval_count" -ge 3 ] && score=$((score + 1))

    verdict="PASS"
    [ "$score" -lt "$MAX_SCORE" ] && verdict="NEEDS_WORK"
    [ "$score" -lt 5 ] && verdict="FAIL"

    jq -n \
        --arg skill "$skill" \
        --arg verdict "$verdict" \
        --arg frontmatter_status "$frontmatter_status" \
        --arg frontmatter_parser "$frontmatter_parser" \
        --argjson score "$score" \
        --argjson max_score "$MAX_SCORE" \
        --argjson eval_count "$eval_count" \
        --argjson assertion_count "$assertion_count" \
        --argjson body_lines "$body_lines" \
        --argjson description_chars "$desc_len" \
        --argjson has_evals_json "$([ -f "$evals_json" ] && echo true || echo false)" \
        --argjson has_name "$has_name" \
        --argjson has_description "$has_desc" \
        --argjson has_category "$has_cat" \
        --argjson body_within_budget "$([ "$body_within_budget" -eq 1 ] && echo true || echo false)" \
        --argjson name_matches_dir "$([ "$name_matches_dir" -eq 1 ] && echo true || echo false)" \
        '{
            skill: $skill,
            score: $score,
            max_score: $max_score,
            verdict: $verdict,
            has_skill_md: true,
            has_evals_json: $has_evals_json,
            has_name: $has_name,
            has_description: $has_description,
            has_category: $has_category,
            eval_count: $eval_count,
            assertion_count: $assertion_count,
            body_lines: $body_lines,
            body_within_budget: $body_within_budget,
            name_matches_dir: $name_matches_dir,
            description_chars: $description_chars,
            frontmatter_status: $frontmatter_status,
            frontmatter_parser: $frontmatter_parser
        }' >> "$RECORDS"
done < <(jq -r '.[].skill' <<<"$FRONTMATTER")

jq -s '.' "$RECORDS" > "$RESULTS"

echo "Structure check complete. Results in $RESULTS"

# Invalid input is reported distinctly rather than folded into a low score: a
# skill whose frontmatter cannot be read is a defect in the skill, not a
# judgment about its content.
if [ "${#INVALID_FRONTMATTER[@]}" -gt 0 ]; then
    echo "Invalid frontmatter (${#INVALID_FRONTMATTER[@]}):"
    printf '  - %s\n' "${INVALID_FRONTMATTER[@]}"
fi
if [ "${#FALLBACK_PARSED[@]}" -gt 0 ]; then
    echo "Scored without PyYAML (fallback parser): ${#FALLBACK_PARSED[@]} skill(s)"
    printf '  - %s\n' "${FALLBACK_PARSED[@]}"
fi
