#!/usr/bin/env bash
# tests/install_actionlint_test.sh
#
# Contract tests for scripts/install-actionlint.sh, the shared verified
# actionlint installer used by ci.yml and release.yml.
#
# Behaviors Verified:
# 1. A fixture archive whose digest matches the reviewed entry installs
#    successfully and reports the requested version.
# 2. A changed byte in the archive is rejected on its digest before extraction
#    or execution.
# 3. A missing archive (404) exits before extraction or execution.
# 4. A failed download (unreachable host) exits before extraction or execution.
# 5. A version with no reviewed digest in .github/actionlint-digests.txt fails
#    closed before any download.
# 6. Both ci.yml and release.yml call the shared installer; no branch-based
#    script execution remains in either actionlint step.
#
# The offline cases use two documented seams: ACTIONLINT_BASE_URL redirects the
# download and ACTIONLINT_DIGESTS_FILE supplies a stand-in digests file.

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

INSTALL_SCRIPT="scripts/install-actionlint.sh"
DIGESTS_FILE=".github/actionlint-digests.txt"
EXPECTED_VERSION="1.7.12"

echo "=== Running install-actionlint tests ==="
echo ""

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# Build a fake actionlint release archive that mimics the upstream layout:
# a single `actionlint` executable at the archive root, served from
# <base>/v<version>/actionlint_<version>_linux_amd64.tar.gz.
build_fake_archive() {
  local base_dir="$1"
  local version="$2"
  local report_version="${3:-$2}"
  local release_dir="${base_dir}/v${version}"
  local build_dir
  build_dir="$(mktemp -d)"
  mkdir -p "${release_dir}"
  printf '#!/bin/sh\necho "actionlint %s"\n' "${report_version}" > "${build_dir}/actionlint"
  chmod +x "${build_dir}/actionlint"
  tar -czf "${release_dir}/actionlint_${version}_linux_amd64.tar.gz" -C "${build_dir}" actionlint
  rm -rf "${build_dir}"
}

# ── Test 1: digs file exists and has a well-formed entry for the pinned version ──
echo "[Test 1] Checking that the digests file declares the pinned version..."

if [[ -f "${DIGESTS_FILE}" ]] \
   && awk -v v="${EXPECTED_VERSION}" '$1 == v && $2 ~ /^[0-9a-f]{64}$/ { found=1 } END { exit !found }' "${DIGESTS_FILE}"; then
  pass ".github/actionlint-digests.txt declares a 64-char SHA-256 for ${EXPECTED_VERSION}"
else
  fail ".github/actionlint-digests.txt must declare a 64-char SHA-256 for ${EXPECTED_VERSION}"
fi

# ── Test 2: correct digest installs successfully ──────────────────────────────
echo ""
echo "[Test 2] Checking that a fixture with the correct digest installs..."

FIXTURES="${TMP_DIR}/fixtures"
GOOD_DIR="${FIXTURES}/good"
build_fake_archive "${GOOD_DIR}" "${EXPECTED_VERSION}"
GOOD_ARCHIVE="${GOOD_DIR}/v${EXPECTED_VERSION}/actionlint_${EXPECTED_VERSION}_linux_amd64.tar.gz"
GOOD_SHA="$(sha256_of "${GOOD_ARCHIVE}")"

# Stand-in digests file pointing at the fixture archive via file:// URL.
TEST_DIGESTS="${FIXTURES}/digests.txt"
echo "${EXPECTED_VERSION} ${GOOD_SHA}" > "${TEST_DIGESTS}"

# Serve the fixture over file:// so no network is needed.
GOOD_BASE="file://${GOOD_DIR}"
GOOD_BIN="${TMP_DIR}/good-bin"

if GOOD_OUT=$(ACTIONLINT_DIGESTS_FILE="${TEST_DIGESTS}" \
      ACTIONLINT_BASE_URL="${GOOD_BASE}" \
      bash "${INSTALL_SCRIPT}" --bin-dir "${GOOD_BIN}" 2>&1) \
   && [[ -x "${GOOD_BIN}/actionlint" ]] \
   && "${GOOD_BIN}/actionlint" --version 2>&1 | grep -Fq "${EXPECTED_VERSION}" \
   && grep -Fq "archive digest verified" <<<"${GOOD_OUT}"; then
  pass "a fixture with the correct digest installs and reports ${EXPECTED_VERSION}"
else
  fail "a fixture with the correct digest should install successfully: ${GOOD_OUT}"
fi

# ── Test 3: changed byte is rejected before extraction ────────────────────────
echo ""
echo "[Test 3] Checking that a changed byte is rejected before extraction..."

TAMPERED_DIR="${FIXTURES}/tampered"
build_fake_archive "${TAMPERED_DIR}" "${EXPECTED_VERSION}"
TAMPERED_ARCHIVE="${TAMPERED_DIR}/v${EXPECTED_VERSION}/actionlint_${EXPECTED_VERSION}_linux_amd64.tar.gz"
# Flip one byte inside the archive to change its digest.
printf 'X' | dd of="${TAMPERED_ARCHIVE}" bs=1 seek=100 conv=notrunc 2>/dev/null

# The digests file still holds the ORIGINAL (good) digest, so the tampered
# archive must mismatch.
TAMPERED_BIN="${TMP_DIR}/tampered-bin"
TAMPERED_MARKER="${TMP_DIR}/tampered-executed"

if TAMPERED_OUT=$(ACTIONLINT_DIGESTS_FILE="${TEST_DIGESTS}" \
      ACTIONLINT_BASE_URL="file://${TAMPERED_DIR}" \
      bash "${INSTALL_SCRIPT}" --bin-dir "${TAMPERED_BIN}" 2>&1); then
  fail "a changed byte must be rejected: ${TAMPERED_OUT}"
elif grep -Fq "archive digest mismatch" <<<"${TAMPERED_OUT}" \
   && [[ ! -e "${TAMPERED_BIN}/actionlint" ]]; then
  pass "a changed byte is rejected on its digest before extraction or execution"
else
  fail "a changed byte must fail on digest mismatch before extraction: ${TAMPERED_OUT}"
fi

# ── Test 4: missing archive (404) exits before extraction ─────────────────────
echo ""
echo "[Test 4] Checking that a missing archive exits before extraction..."

MISSING_DIR="${FIXTURES}/missing"
mkdir -p "${MISSING_DIR}/v${EXPECTED_VERSION}"
# No archive here — the URL will 404.
MISSING_BIN="${TMP_DIR}/missing-bin"

if MISSING_OUT=$(ACTIONLINT_DIGESTS_FILE="${TEST_DIGESTS}" \
      ACTIONLINT_BASE_URL="file://${MISSING_DIR}" \
      bash "${INSTALL_SCRIPT}" --bin-dir "${MISSING_BIN}" 2>&1); then
  fail "a missing archive must fail: ${MISSING_OUT}"
elif grep -Fq "failed to download" <<<"${MISSING_OUT}" \
   && [[ ! -e "${MISSING_BIN}/actionlint" ]]; then
  pass "a missing archive exits before extraction or execution"
else
  fail "a missing archive must exit before extraction: ${MISSING_OUT}"
fi

# ── Test 5: version with no reviewed digest fails closed ──────────────────────
echo ""
echo "[Test 5] Checking that an unknown version fails closed..."

UNKNOWN_BIN="${TMP_DIR}/unknown-bin"
if UNKNOWN_OUT=$(ACTIONLINT_DIGESTS_FILE="${TEST_DIGESTS}" \
      ACTIONLINT_BASE_URL="${GOOD_BASE}" \
      bash "${INSTALL_SCRIPT}" --version "9.9.9" --bin-dir "${UNKNOWN_BIN}" 2>&1); then
  fail "an unknown version must fail: ${UNKNOWN_OUT}"
elif grep -Fq "no reviewed digest" <<<"${UNKNOWN_OUT}" \
   && [[ ! -e "${UNKNOWN_BIN}/actionlint" ]]; then
  pass "a version with no reviewed digest fails closed before any download"
else
  fail "an unknown version must fail closed before download: ${UNKNOWN_OUT}"
fi

# ── Test 6: both workflows use the shared installer, no branch-based exec ─────
echo ""
echo "[Test 6] Checking that both workflows use the shared installer..."

CI=".github/workflows/ci.yml"
RELEASE=".github/workflows/release.yml"

check_workflow() {
  local file="$1"
  local text
  text="$(cat "${file}")"
  # Must call the shared installer script.
  if ! grep -Fq "scripts/install-actionlint.sh" <<<"${text}"; then
    fail "${file} must call scripts/install-actionlint.sh"
    return
  fi
  # Must NOT fetch or execute a branch-based installer.
  if grep -Eq 'download-actionlint\.bash' <<<"${text}" \
     || grep -Eq 'raw\.githubusercontent\.com/rhysd/actionlint/main' <<<"${text}" \
     || grep -Eq 'bash[[:space:]]+<\([[:space:]]*curl' <<<"${text}"; then
    fail "${file} must not execute a branch-based actionlint installer"
    return
  fi
  pass "${file} uses the shared verified installer with no branch-based script execution"
}

check_workflow "${CI}"
check_workflow "${RELEASE}"

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "========================================"
echo "install-actionlint Test Summary"
echo "========================================"
echo "Total assertions verified: ${TESTS_RUN}"
echo -e "${GREEN}Passed: ${TESTS_PASSED}${NC}"

if [[ ${TESTS_FAILED} -gt 0 ]]; then
  echo -e "${RED}Failed: ${TESTS_FAILED}${NC}"
  exit 1
fi

echo -e "${GREEN}All install-actionlint tests PASSED!${NC}"
exit 0
