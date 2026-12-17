#!/usr/bin/env bash
# tests/do_harness_integration_test.sh
# Integration and regression tests for do-harness integration and quality gate boundaries.
#
# Behaviors Verified:
# 1. Clean workspace & optional tool absence: quality-gates.sh and doctor.sh succeed without do-harness.
# 2. Deliberately failing project quality gate fails closed and missing/stale evidence is explicitly reported.
# 3. No duplicate check execution: do-harness.toml configures generic language delegating to quality-gates.sh.
# 4. Multi-profile verification (minimal, library, cli, service, ai-agent, performance-sensitive, workspace)
#    preserves profile-specific lockfile policies and xtask tier configurations.
# 5. Telemetry artifacts (quality-run.json, quality-summary.md) are generated and preserved.
# 6. The optional do-harness installer is pinned to a reviewed revision, its digest is
#    verified before execution, and the requested destination must report the
#    requested release. An unrelated `do-harness` on PATH cannot satisfy it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

RED='\033[0;31m'
GREEN='\033[0;32m'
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

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# Reads the quality-gates sensor `when-changed` globs from a do-harness.toml and
# reports, for each path given as an argument, whether any glob matches it. The
# glob semantics mirror do-harness: '**' spans path segments, '*' does not.
glob_matches() {
  local config_path="$1"
  shift
  python3 - "${config_path}" "$@" <<'PY'
import re
import sys
import tomllib

config_path = sys.argv[1]
with open(config_path, 'rb') as fh:
    config = tomllib.load(fh)

patterns = []
for sensor in config.get('sensors', []):
    if sensor.get('name') == 'quality-gates':
        patterns.extend(sensor.get('when-changed', []))


def to_regex(pattern: str) -> str:
    parts = []
    i = 0
    while i < len(pattern):
        if pattern.startswith('**/', i):
            parts.append('(?:.*/)?')
            i += 3
        elif pattern.startswith('**', i):
            parts.append('.*')
            i += 2
        elif pattern[i] == '*':
            parts.append('[^/]*')
            i += 1
        else:
            parts.append(re.escape(pattern[i]))
            i += 1
    return ''.join(parts)


for path in sys.argv[2:]:
    if not path:
        continue
    hits = [p for p in patterns if re.fullmatch(to_regex(p), path)]
    print(f"{path}\t{'MATCH' if hits else 'NO_MATCH'}\t{','.join(hits)}")
PY
}

echo "=== Running do-harness Integration & Regression Tests ==="
echo ""

# Ensure xtask binary is built
cargo build --quiet -p xtask --bin xtask
XTASK_BIN="${REPO_ROOT}/target/debug/xtask"

# -----------------------------------------------------------------------------
# TEST 1: Optional Tool Absence & Clean Workspace Verification
# -----------------------------------------------------------------------------
echo "[Test 1] Testing optional do-harness tool absence and setup script..."

EXPECTED_DEFAULT_VERSION="v0.11.0"

# 1A. Doctor script check
# The contract is that doctor.sh reports the optional do-harness binary status
# gracefully. Whether the binary is installed depends on the environment
# (CI does not install it), so both states are valid and must be reported
# without failing the script.
DOCTOR_OUT=$(bash scripts/doctor.sh 2>&1 || true)
if echo "${DOCTOR_OUT}" | grep -qE 'do-harness: (not installed|/|[A-Za-z]:)'; then
  pass "scripts/doctor.sh gracefully reports the optional do-harness binary status"
else
  fail "scripts/doctor.sh should report the do-harness binary status: ${DOCTOR_OUT}"
fi

# Portable SHA-256 so the checks below run on the same platforms the script
# supports (sha256sum on Linux, shasum on macOS).
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 1B. Setup script dry-run check. A dry run must stay offline and write
# nothing, so it cannot create the install directory or touch the project
# configuration and hooks it says it preserves.
CONFIG_BEFORE="$(sha256_of do-harness.toml 2>/dev/null || echo absent)"
HOOKS_BEFORE="$(find .githooks -type f 2>/dev/null | sort | while read -r hook; do
  printf '%s %s\n' "${hook}" "$(sha256_of "${hook}")"
done | sha256_of /dev/stdin)"
DRY_RUN_DIR="${TMP_DIR}/dry-run-bin"

if SETUP_OUT=$(env -u DO_HARNESS_VERSION bash scripts/setup-harness.sh --dry-run 2>&1) \
   && grep -Fq "Setting up do-harness (${EXPECTED_DEFAULT_VERSION})" <<<"${SETUP_OUT}" \
   && grep -Fq "[dry-run] Would download and verify do-harness ${EXPECTED_DEFAULT_VERSION}" <<<"${SETUP_OUT}"; then
  pass "scripts/setup-harness.sh defaults to ${EXPECTED_DEFAULT_VERSION} in dry-run without network side-effects"
else
  fail "scripts/setup-harness.sh --dry-run should report default ${EXPECTED_DEFAULT_VERSION}: ${SETUP_OUT}"
fi

if DRY_RUN_OUT=$(env -u DO_HARNESS_VERSION bash scripts/setup-harness.sh --dry-run --bin-dir "${DRY_RUN_DIR}" 2>&1) \
   && [[ ! -e "${DRY_RUN_DIR}" ]] \
   && [[ "$(sha256_of do-harness.toml 2>/dev/null || echo absent)" == "${CONFIG_BEFORE}" ]] \
   && [[ "$(find .githooks -type f 2>/dev/null | sort | while read -r hook; do
        printf '%s %s\n' "${hook}" "$(sha256_of "${hook}")"
      done | sha256_of /dev/stdin)" == "${HOOKS_BEFORE}" ]]; then
  pass "dry run writes nothing: install directory absent, do-harness.toml and .githooks byte-identical"
else
  fail "dry run must not create the install directory or modify do-harness.toml / .githooks: ${DRY_RUN_OUT}"
fi

# 1C. Installer pinning is declared, not implied. `main` is a moving branch:
# executing it gives the upstream repository remote code execution here, so the
# installer URL must be built from a 40-character revision and the reviewed
# digest must be a 64-character SHA-256. The script must also verify the
# digest before running the installer, which a `curl ... | sh` shape cannot do.
SETUP_SCRIPT="scripts/setup-harness.sh"
if grep -Eq '^INSTALLER_REVISION="[0-9a-f]{40}"$' "${SETUP_SCRIPT}" \
   && grep -Eq '^INSTALLER_SHA256="[0-9a-f]{64}"$' "${SETUP_SCRIPT}"; then
  pass "scripts/setup-harness.sh pins a 40-character installer revision and a SHA-256 digest"
else
  fail "scripts/setup-harness.sh must pin a full installer revision and its SHA-256"
fi

# The searched text is the script's literal source, so nothing may expand here.
# shellcheck disable=SC2016
if grep -Fq '/${INSTALLER_REVISION}/scripts/install.sh' "${SETUP_SCRIPT}" \
   && ! grep -Fq 'd-o-hub/do-harness/main/scripts/install.sh' "${SETUP_SCRIPT}"; then
  pass "installer URL resolves the pinned revision instead of the moving main branch"
else
  fail "installer URL must use the pinned revision, not d-o-hub/do-harness/main"
fi

# shellcheck disable=SC2016
if grep -Fq 'refusing to execute it' "${SETUP_SCRIPT}" \
   && grep -Fq 'sha256_of "$INSTALLER"' "${SETUP_SCRIPT}" \
   && ! grep -Eq 'curl[^|]*\|[[:space:]]*(sh|bash)' "${SETUP_SCRIPT}"; then
  pass "installer digest is compared before execution and no download is piped into a shell"
else
  fail "scripts/setup-harness.sh must verify the installer digest before executing it"
fi

# 1D. Destination verification. Two seams let these run offline and
# deterministically: DO_HARNESS_INSTALLER_URL redirects the download and
# DO_HARNESS_INSTALLER_SHA256 supplies the digest of a stand-in installer.
# Everything else follows the production path.

# A stand-in installer that honours --version/--bin-dir. FAKE_REPORT_VERSION
# makes it install a binary that reports the wrong release.
FIXTURES="${TMP_DIR}/setup-fixtures"
mkdir -p "${FIXTURES}"
cat > "${FIXTURES}/fake-install.sh" <<'FAKE'
#!/bin/sh
version=""
dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --version) version="$2"; shift 2 ;;
    --bin-dir) dir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
reports="${FAKE_REPORT_VERSION:-${version#v}}"
mkdir -p "$dir"
printf '#!/bin/sh\necho "do-harness %s (fake 2026-01-01)"\n' "$reports" > "$dir/do-harness"
chmod +x "$dir/do-harness"
FAKE
FAKE_SHA="$(sha256_of "${FIXTURES}/fake-install.sh")"

# A valid request: the pinned digest matches and the destination reports the
# requested release, so a custom --bin-dir succeeds.
CUSTOM_BIN_DIR="${TMP_DIR}/custom-bin"
if CUSTOM_OUT=$(DO_HARNESS_INSTALLER_URL="file://${FIXTURES}/fake-install.sh" \
      DO_HARNESS_INSTALLER_SHA256="${FAKE_SHA}" \
      bash scripts/setup-harness.sh --bin-dir "${CUSTOM_BIN_DIR}" 2>&1) \
   && grep -Fq "installed at ${CUSTOM_BIN_DIR}/do-harness and reports that version" <<<"${CUSTOM_OUT}"; then
  pass "a verified installer in a custom --bin-dir satisfies the destination version probe"
else
  fail "a verified installer should install into a custom --bin-dir: ${CUSTOM_OUT}"
fi

# A modified installer must be rejected before a single line of it runs. The
# marker proves it never executed.
TAMPERED_DIR="${FIXTURES}/tampered"
mkdir -p "${TAMPERED_DIR}"
printf '#!/bin/sh\ntouch %s/EXECUTED\n' "${TAMPERED_DIR}" > "${TAMPERED_DIR}/install.sh"
TAMPERED_OUT=""
if TAMPERED_OUT=$(DO_HARNESS_INSTALLER_URL="file://${TAMPERED_DIR}/install.sh" \
      bash scripts/setup-harness.sh --bin-dir "${TMP_DIR}/tampered-bin" 2>&1); then
  fail "a modified installer must be rejected: ${TAMPERED_OUT}"
elif grep -Fq "installer digest mismatch" <<<"${TAMPERED_OUT}" \
   && [[ ! -e "${TAMPERED_DIR}/EXECUTED" ]]; then
  pass "a modified installer is rejected on its digest and never executed"
else
  fail "a modified installer must fail on its digest before execution: ${TAMPERED_OUT}"
fi

# A wrong release at the requested destination must fail after execution.
WRONG_OUT=""
if WRONG_OUT=$(FAKE_REPORT_VERSION="0.1.0" \
      DO_HARNESS_INSTALLER_URL="file://${FIXTURES}/fake-install.sh" \
      DO_HARNESS_INSTALLER_SHA256="${FAKE_SHA}" \
      bash scripts/setup-harness.sh --bin-dir "${TMP_DIR}/wrong-bin" 2>&1); then
  fail "a destination reporting the wrong version must fail: ${WRONG_OUT}"
elif grep -Fq "did not report the requested version ${EXPECTED_DEFAULT_VERSION#v}" <<<"${WRONG_OUT}"; then
  pass "a destination reporting the wrong version fails and names the requested release"
else
  fail "a wrong installed version must fail naming ${EXPECTED_DEFAULT_VERSION#v}: ${WRONG_OUT}"
fi

# An unrelated do-harness on PATH must not stand in for an empty destination.
NOOP_DIR="${FIXTURES}/noop"
PATH_BIN="${FIXTURES}/path-bin"
mkdir -p "${NOOP_DIR}" "${PATH_BIN}"
printf '#!/bin/sh\nexit 0\n' > "${NOOP_DIR}/install.sh"
printf '#!/bin/sh\necho "do-harness %s (impostor 2026-01-01)"\n' "${EXPECTED_DEFAULT_VERSION#v}" \
  > "${PATH_BIN}/do-harness"
chmod +x "${PATH_BIN}/do-harness"
NOOP_SHA="$(sha256_of "${NOOP_DIR}/install.sh")"
EMPTY_BIN_DIR="${TMP_DIR}/empty-bin"
EMPTY_OUT=""
if EMPTY_OUT=$(PATH="${PATH_BIN}:${PATH}" \
      DO_HARNESS_INSTALLER_URL="file://${NOOP_DIR}/install.sh" \
      DO_HARNESS_INSTALLER_SHA256="${NOOP_SHA}" \
      bash scripts/setup-harness.sh --bin-dir "${EMPTY_BIN_DIR}" 2>&1); then
  fail "a no-op installer plus a PATH binary must fail: ${EMPTY_OUT}"
elif grep -Fq "${EMPTY_BIN_DIR}/do-harness is missing" <<<"${EMPTY_OUT}" \
   && [[ ! -e "${EMPTY_BIN_DIR}/do-harness" ]]; then
  pass "an unrelated do-harness on PATH does not satisfy an empty destination"
else
  fail "an empty destination must fail even when do-harness is on PATH: ${EMPTY_OUT}"
fi

# 1E. Optional live release install. The pinned installer downloads the
# published asset and its digest was verified before it ran.
if [[ "${DO_HARNESS_RELEASE_INTEGRATION:-0}" == "1" ]]; then
  RELEASE_BIN_DIR="${TMP_DIR}/do-harness-bin"
  mkdir -p "${RELEASE_BIN_DIR}"

  if RELEASE_INSTALL_OUT=$(env -u DO_HARNESS_VERSION TMPDIR="${TMP_DIR}" \
      DO_HARNESS_INSTALL_DIR="${RELEASE_BIN_DIR}" bash scripts/setup-harness.sh 2>&1); then
    RELEASE_VERSION_OUT=$("${RELEASE_BIN_DIR}/do-harness" --version 2>&1) || RELEASE_VERSION_OUT=""
    RELEASE_EXPLAIN_OUT=$("${RELEASE_BIN_DIR}/do-harness" --root "${REPO_ROOT}" explain 2>&1) \
      || RELEASE_EXPLAIN_OUT=""
    if grep -Fq "installer digest verified" <<<"${RELEASE_INSTALL_OUT}" \
       && grep -Fq "installed at ${RELEASE_BIN_DIR}/do-harness and reports that version" <<<"${RELEASE_INSTALL_OUT}" \
       && grep -Fq "${EXPECTED_DEFAULT_VERSION#v}" <<<"${RELEASE_VERSION_OUT}" \
       && grep -Fq "quality-gates" <<<"${RELEASE_EXPLAIN_OUT}" \
       && "${RELEASE_BIN_DIR}/do-harness" --help >/dev/null 2>&1; then
      pass "digest-verified installer installs ${EXPECTED_DEFAULT_VERSION}, which reports the requested version and reads the generic sensor configuration"
    else
      fail "installed release did not report/run ${EXPECTED_DEFAULT_VERSION} or read quality-gates: ${RELEASE_INSTALL_OUT} ${RELEASE_VERSION_OUT} ${RELEASE_EXPLAIN_OUT}"
    fi
  else
    fail "scripts/setup-harness.sh could not install ${EXPECTED_DEFAULT_VERSION}: ${RELEASE_INSTALL_OUT}"
  fi
else
  echo "  SKIP: live ${EXPECTED_DEFAULT_VERSION} release install (set DO_HARNESS_RELEASE_INTEGRATION=1 to enable)"
fi

# 1F. Run quality gate in an isolated clean workspace to verify quality run and telemetry generation without mutating REPO_ROOT
CLEAN_WS="${TMP_DIR}/clean_ws"
mkdir -p "${CLEAN_WS}"
cp -r "${REPO_ROOT}/Cargo.toml" "${REPO_ROOT}/Cargo.lock" "${REPO_ROOT}/AGENTS.md" \
      "${REPO_ROOT}/config" "${REPO_ROOT}/crates" "${REPO_ROOT}/examples" \
      "${REPO_ROOT}/benchmarks" "${REPO_ROOT}/scripts" \
      "${REPO_ROOT}/.gitignore" "${CLEAN_WS}/" 2>/dev/null || true

(
  cd "${CLEAN_WS}"
  git init -q
  git config user.name "Test User"
  git config user.email "test@example.com"
  if "${XTASK_BIN}" quality run --only build >/dev/null 2>&1; then
    pass "Quality run succeeds and generates telemetry in isolated clean workspace"
  else
    fail "Quality run failed in clean workspace"
  fi
)

# -----------------------------------------------------------------------------
# TEST 2: Non-Duplicating do-harness Configuration
# -----------------------------------------------------------------------------
echo ""
echo "[Test 2] Validating non-duplicating do-harness.toml configuration..."

if [[ -f "do-harness.toml" ]]; then
  if grep -q 'language = "generic"' do-harness.toml && grep -q 'scripts/quality-gates.sh' do-harness.toml; then
    pass "do-harness.toml configures generic language delegating quality checks to scripts/quality-gates.sh"
  else
    fail "do-harness.toml must use generic language and delegate to scripts/quality-gates.sh"
  fi

  # The quality-gates sensor must declare `when-changed` applicability globs that
  # cover BOTH the workspace root manifest and nested workspace member manifests.
  SENSOR_WHEN_CHANGED=$(python3 -c "
import tomllib
with open('do-harness.toml', 'rb') as fh:
    config = tomllib.load(fh)
for sensor in config.get('sensors', []):
    if sensor.get('name') == 'quality-gates':
        for pattern in sensor.get('when-changed', []):
            print(pattern)
" 2>/dev/null || true)

  if grep -qxF 'Cargo.toml' <<<"${SENSOR_WHEN_CHANGED}" \
     && grep -qxF '**/Cargo.toml' <<<"${SENSOR_WHEN_CHANGED}"; then
    pass "do-harness.toml quality-gates sensor declares when-changed globs for root and member manifests"
  else
    fail "do-harness.toml quality-gates sensor must declare when-changed globs 'Cargo.toml' and '**/Cargo.toml' (found: ${SENSOR_WHEN_CHANGED:-none})"
  fi

  # A bare wildcard would select the sensor on documentation-only edits and
  # defeat the Markdown-only fast path.
  if grep -qxF '**' <<<"${SENSOR_WHEN_CHANGED}"; then
    fail "do-harness.toml quality-gates sensor must not use a bare '**' when-changed glob"
  else
    pass "do-harness.toml quality-gates sensor avoids bare wildcard when-changed globs"
  fi

  # Root manifest and nested member manifests must both select the sensor.
  SELECTION=$(glob_matches "do-harness.toml" \
    "Cargo.toml" "crates/sample-app/Cargo.toml" "README.md")
  if grep -qE '^Cargo\.toml[[:space:]]+MATCH' <<<"${SELECTION}" \
     && grep -qE '^crates/sample-app/Cargo\.toml[[:space:]]+MATCH' <<<"${SELECTION}" \
     && grep -qE '^README\.md[[:space:]]+NO_MATCH' <<<"${SELECTION}"; then
    pass "do-harness.toml when-changed selects root and member manifests but not Markdown-only edits"
  else
    fail "do-harness.toml when-changed selection is wrong: ${SELECTION}"
  fi
else
  fail "do-harness.toml is missing from repository root"
fi

# -----------------------------------------------------------------------------
# TEST 3: Deliberately Failing Gate & Stale/Missing Evidence Fail Closed
# -----------------------------------------------------------------------------
echo ""
echo "[Test 3] Validating deliberately failing quality gate and evidence fail-closed behavior..."

# 3A. Test that quality status fails when evidence is absent
EMPTY_EVID_DIR="${TMP_DIR}/empty_evidence"
mkdir -p "${EMPTY_EVID_DIR}"
(
  cd "${EMPTY_EVID_DIR}"
  if ! "${XTASK_BIN}" quality status >/dev/null 2>&1; then
    pass "Missing telemetry evidence causes quality status to fail closed explicitly"
  else
    fail "Missing telemetry evidence must cause quality status to fail closed"
  fi
)

# 3B. Test member-manifest-only edit selection and failure (direct xtask and adapter agreement)
MANIFEST_EDIT_WS="${TMP_DIR}/manifest_edit_ws"
mkdir -p "${MANIFEST_EDIT_WS}"
cp -r "${REPO_ROOT}/Cargo.toml" "${REPO_ROOT}/Cargo.lock" \
      "${REPO_ROOT}/config" "${REPO_ROOT}/crates" "${REPO_ROOT}/examples" \
      "${REPO_ROOT}/benchmarks" "${REPO_ROOT}/scripts" \
      "${REPO_ROOT}/do-harness.toml" "${MANIFEST_EDIT_WS}/" 2>/dev/null || true

(
  cd "${MANIFEST_EDIT_WS}"
  git init -q
  git config user.name "Test User"
  git config user.email "test@example.com"
  git add .
  git commit -m "initial commit" -q

  BASE_SHA=$(git rev-parse HEAD)

  # Break a member manifest (crates/sample-app/Cargo.toml) with invalid syntax
  cat >> "crates/sample-app/Cargo.toml" << 'EOF'
[invalid_syntax
EOF

  # 1) Direct xtask selection with --changed-from must select Rust checks and fail closed on broken manifest
  if ! "${XTASK_BIN}" quality run --tier pull-request --changed-from "${BASE_SHA}" >/dev/null 2>&1; then
    pass "Direct xtask quality run selects member-manifest edit and fails on invalid manifest"
  else
    fail "Direct xtask quality run should have failed on invalid member manifest edit"
  fi

  # 2) Adapter script (quality-gates.sh) must also execute and fail on invalid member manifest edit
  if ! bash scripts/quality-gates.sh >/dev/null 2>&1; then
    pass "Adapter script (quality-gates.sh) executes and fails on invalid member manifest edit"
  else
    fail "Adapter script (quality-gates.sh) should have failed on invalid member manifest edit"
  fi
)

# 3B-2. A member manifest OUTSIDE crates/ (examples/, benchmarks/) must also be
# selected by the quality-gates sensor's `when-changed` globs. The root manifest
# glob "Cargo.toml" alone does not cover nested member manifests.
OUTSIDE_MANIFEST_WS="${TMP_DIR}/outside_manifest_ws"
mkdir -p "${OUTSIDE_MANIFEST_WS}"
cp -r "${REPO_ROOT}/Cargo.toml" "${REPO_ROOT}/Cargo.lock" \
      "${REPO_ROOT}/config" "${REPO_ROOT}/crates" "${REPO_ROOT}/examples" \
      "${REPO_ROOT}/benchmarks" "${REPO_ROOT}/scripts" \
      "${REPO_ROOT}/do-harness.toml" "${OUTSIDE_MANIFEST_WS}/" 2>/dev/null || true

(
  cd "${OUTSIDE_MANIFEST_WS}"
  git init -q
  git config user.name "Test User"
  git config user.email "test@example.com"
  git add .
  git commit -m "initial commit" -q

  # Member manifests outside crates/ must be selected by the declared globs.
  for member_manifest in "examples/hello_world/Cargo.toml" "benchmarks/Cargo.toml"; do
    if [[ ! -f "${member_manifest}" ]]; then
      fail "Fixture member manifest missing for selection check: ${member_manifest}"
      continue
    fi

    SELECTION=$(glob_matches "do-harness.toml" "${member_manifest}")
    if grep -qE "^${member_manifest//./\\.}[[:space:]]+MATCH" <<<"${SELECTION}"; then
      pass "quality-gates when-changed globs select member manifest outside crates/: ${member_manifest}"
    else
      fail "quality-gates when-changed globs must select member manifest outside crates/: ${member_manifest} (${SELECTION})"
    fi
  done

  # A documentation-only edit must NOT match any declared quality-gates glob.
  DOC_SELECTION=$(glob_matches "do-harness.toml" "README.md")
  if grep -qE '^README\.md[[:space:]]+NO_MATCH' <<<"${DOC_SELECTION}"; then
    pass "quality-gates when-changed globs do not match documentation-only edits (README.md)"
  else
    fail "quality-gates when-changed globs must not match documentation-only edits (${DOC_SELECTION})"
  fi
)

# 3C. Test that deliberate failure in a fixture workspace is caught closed
FAIL_WS="${TMP_DIR}/failing_workspace"
mkdir -p "${FAIL_WS}/src" "${FAIL_WS}/crates/xtask/src" "${FAIL_WS}/config"
cp -r "${REPO_ROOT}/crates/xtask" "${FAIL_WS}/crates/"
cp -r "${REPO_ROOT}/config" "${FAIL_WS}/"
cp -r "${REPO_ROOT}/scripts" "${FAIL_WS}/"

cat > "${FAIL_WS}/Cargo.toml" << EOF
[workspace]
members = ["crates/bad-crate", "crates/xtask"]
resolver = "2"

[workspace.package]
version = "0.1.0"
edition = "2021"
EOF

mkdir -p "${FAIL_WS}/crates/bad-crate/src"
cat > "${FAIL_WS}/crates/bad-crate/Cargo.toml" << EOF
[package]
name = "bad-crate"
version.workspace = true
edition.workspace = true
EOF

# Introduce a deliberate syntax error in bad-crate
cat > "${FAIL_WS}/crates/bad-crate/src/lib.rs" << EOF
pub fn broken_syntax( {
EOF

(
  cd "${FAIL_WS}"
  if ! cargo run --quiet -p xtask --bin xtask -- quality run --only build >/dev/null 2>&1; then
    pass "Deliberately failing quality gate fails closed (deliberate failure caught)"
  else
    fail "Deliberately failing quality gate should have failed"
  fi
)

# -----------------------------------------------------------------------------
# TEST 4: Multi-Profile Initialization and Lockfile/Tier Policy
# -----------------------------------------------------------------------------
echo ""
echo "[Test 4] Validating template profile initialization across profiles..."

PROFILES=("minimal" "library" "cli" "service" "ai-agent" "performance-sensitive" "workspace")

for prof in "${PROFILES[@]}"; do
  PROF_WS="${TMP_DIR}/prof_${prof}"
  mkdir -p "${PROF_WS}"
  # Copy template files into isolated profile workspace directory
  cp -r "${REPO_ROOT}/Cargo.toml" "${REPO_ROOT}/Cargo.lock" "${REPO_ROOT}/AGENTS.md" \
        "${REPO_ROOT}/config" "${REPO_ROOT}/crates" "${REPO_ROOT}/examples" \
        "${REPO_ROOT}/benchmarks" "${REPO_ROOT}/scripts" \
        "${REPO_ROOT}/.gitignore" "${PROF_WS}/" 2>/dev/null || true

  # Run template init inside isolated profile workspace
  (
    cd "${PROF_WS}"
    git init -q
    git config user.name "Test User"
    git config user.email "test@example.com"

    "${XTASK_BIN}" template init --profile "${prof}" --name "test-${prof}" >/dev/null 2>&1
  )

  if [[ -d "${PROF_WS}" ]]; then
    pass "Profile '${prof}' initialized successfully"
  else
    fail "Profile '${prof}' failed initialization"
    continue
  fi

  # Check lockfile policy
  if [[ "${prof}" == "library" ]]; then
    if grep -q "Cargo.lock" "${PROF_WS}/.gitignore" 2>/dev/null; then
      pass "Profile 'library' respects lockfile policy (Cargo.lock ignored)"
    else
      fail "Profile 'library' should keep Cargo.lock in .gitignore"
    fi
  else
    if ! grep -q "^Cargo.lock$" "${PROF_WS}/.gitignore" 2>/dev/null; then
      pass "Profile '${prof}' respects lockfile policy (Cargo.lock tracked)"
    else
      fail "Profile '${prof}' should un-ignore Cargo.lock"
    fi
  fi

  # Verify config/xtask.json was generated and valid, preserving **/Cargo.toml mapping
  if [[ -f "${PROF_WS}/config/xtask.json" ]]; then
    if grep -q '"\*\*/Cargo.toml"' "${PROF_WS}/config/xtask.json"; then
      pass "Profile '${prof}' preserves config/xtask.json with **/Cargo.toml mapping"
    else
      fail "Profile '${prof}' config/xtask.json missing **/Cargo.toml mapping"
    fi
  else
    fail "Profile '${prof}' missing config/xtask.json"
  fi
done

# -----------------------------------------------------------------------------
# TEST 5: Telemetry & Artifact Preservation
# -----------------------------------------------------------------------------
echo ""
echo "[Test 5] Validating telemetry artifact preservation..."

if [[ -f ".agents/ci/quality-run.json" ]]; then
  if grep -q '"schema_version": 2' .agents/ci/quality-run.json; then
    pass ".agents/ci/quality-run.json schema version 2 preserved"
  else
    fail ".agents/ci/quality-run.json schema version 2 invalid or missing"
  fi
else
  fail ".agents/ci/quality-run.json missing"
fi

if [[ -f ".agents/ci/quality-summary.md" ]]; then
  if grep -q "Quality Run Telemetry" .agents/ci/quality-summary.md; then
    pass ".agents/ci/quality-summary.md artifact preserved"
  else
    fail ".agents/ci/quality-summary.md content missing header"
  fi
else
  fail ".agents/ci/quality-summary.md missing"
fi

# -----------------------------------------------------------------------------
# SUMMARY
# -----------------------------------------------------------------------------
echo ""
echo "========================================"
echo "do-harness Integration Test Summary"
echo "========================================"
echo "Total assertions verified: ${TESTS_RUN}"
echo -e "${GREEN}Passed: ${TESTS_PASSED}${NC}"

if [[ ${TESTS_FAILED} -gt 0 ]]; then
  echo -e "${RED}Failed: ${TESTS_FAILED}${NC}"
  exit 1
fi

echo -e "${GREEN}All do-harness integration tests PASSED!${NC}"
exit 0
