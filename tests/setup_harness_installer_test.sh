#!/usr/bin/env bash
# tests/setup_harness_installer_test.sh
#
# Contract tests for scripts/setup-harness.sh, the optional do-harness installer.
#
# Behaviors Verified:
# 1. The installer is fetched from a pinned 40-character revision instead of the
#    moving `main` branch, and its SHA-256 is declared, so the reviewed code can
#    be compared before it runs.
# 2. A modified installer is rejected on its digest and never executed.
# 3. A destination that reports the wrong release fails, and a missing binary
#    fails even when an unrelated `do-harness` is on `PATH`.
# 4. A verified installer in a custom `--bin-dir` succeeds.
# 5. `--dry-run` performs no network access and no writes: the install directory
#    is not created and `do-harness.toml` / `.githooks` stay byte-identical.
# 6. The optional live release install (opt-in, needs network) installs the
#    pinned release and reads the generic sensor configuration.
#
# The offline cases use two documented seams: DO_HARNESS_INSTALLER_URL redirects
# the download and DO_HARNESS_INSTALLER_SHA256 supplies the stand-in digest.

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

SETUP_SCRIPT="scripts/setup-harness.sh"
EXPECTED_DEFAULT_VERSION="v0.11.0"

echo "=== Running setup-harness installer tests ==="
echo ""


# Portable SHA-256 so the checks below run on the same platforms the script
# supports (sha256sum on Linux, shasum on macOS).
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

echo "[Test 1] Checking that --dry-run stays offline and writes nothing..."

# A dry run must stay offline and write nothing, so it cannot create the install
# directory or touch the project configuration and hooks it says it preserves.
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

echo ""
echo "[Test 2] Checking that the installer pinning is declared..."

# Pinning is declared, not implied. `main` is a moving branch:
# executing it gives the upstream repository remote code execution here, so the
# installer URL must be built from a 40-character revision and the reviewed
# digest must be a 64-character SHA-256. The script must also verify the
# digest before running the installer, which a `curl ... | sh` shape cannot do.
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

echo ""
echo "[Test 3] Checking that the requested destination is verified..."

# Two seams let these run offline and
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

echo ""
echo "[Test 4] Optional live release install..."

# The pinned installer downloads the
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


# -----------------------------------------------------------------------------
# SUMMARY
# -----------------------------------------------------------------------------
echo ""
echo "========================================"
echo "setup-harness Installer Test Summary"
echo "========================================"
echo "Total assertions verified: ${TESTS_RUN}"
echo -e "${GREEN}Passed: ${TESTS_PASSED}${NC}"

if [[ ${TESTS_FAILED} -gt 0 ]]; then
  echo -e "${RED}Failed: ${TESTS_FAILED}${NC}"
  exit 1
fi

echo -e "${GREEN}All setup-harness installer tests PASSED!${NC}"
exit 0
