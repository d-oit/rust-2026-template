#!/usr/bin/env bash
# scripts/install-actionlint.sh
# Verified, reproducible actionlint installer shared by CI and release workflows.
#
# The previous pattern executed a script fetched from the upstream default
# branch at run time. The version argument did not pin the installer bytes, so
# an unchanged template revision could run different code after an upstream
# push. This script replaces that with a download-and-verify flow:
#
#   1. The release archive is downloaded to a temporary directory with bounded
#      retries; any HTTP error fails immediately.
#   2. The archive's SHA-256 is compared against the reviewed digest stored in
#      .github/actionlint-digests.txt before extraction. A mismatch, a missing
#      archive, or a failed download exits before anything is extracted or run.
#   3. Only the expected `actionlint` executable is installed.
#
# To bump the version, update ACTIONLINT_VERSION in the workflows, add the new
# digest line to .github/actionlint-digests.txt (see that file's header for the
# procedure), and re-review both changes together.

set -euo pipefail

DEFAULT_VERSION="1.7.12"
DIGESTS_FILE="${ACTIONLINT_DIGESTS_FILE:-.github/actionlint-digests.txt}"
INSTALL_DIR="${ACTIONLINT_INSTALL_DIR:-/usr/local/bin}"
BASE_URL="${ACTIONLINT_BASE_URL:-https://github.com/rhysd/actionlint/releases/download}"
MAX_RETRIES="${ACTIONLINT_MAX_RETRIES:-3}"

ACTIONLINT_VERSION="${ACTIONLINT_VERSION:-$DEFAULT_VERSION}"

die() {
  echo "  ✗ $*" >&2
  exit 1
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Downloads the actionlint $DEFAULT_VERSION release archive, verifies its
SHA-256 against the reviewed digest in $DIGESTS_FILE, and installs the
actionlint executable into $INSTALL_DIR.

Options:
  --version VERSION   Version to install (default: $DEFAULT_VERSION)
  --bin-dir DIR       Target directory for the binary (default: /usr/local/bin)
  -h, --help          Show this help message

Environment overrides (used by tests):
  ACTIONLINT_DIGESTS_FILE  Path to the digests file
  ACTIONLINT_BASE_URL      Base URL for release downloads
  ACTIONLINT_INSTALL_DIR   Target directory for the binary
  ACTIONLINT_MAX_RETRIES   Bounded retry count for downloads
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) ACTIONLINT_VERSION="$2"; shift 2 ;;
    --bin-dir) INSTALL_DIR="$2"; shift 2 ;;
    -h | --help) usage ;;
    *) echo "Unknown option: $1" >&2; usage ;;
  esac
done

ARCHIVE_NAME="actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz"
ARCHIVE_URL="${BASE_URL}/v${ACTIONLINT_VERSION}/${ARCHIVE_NAME}"

# Look up the reviewed digest for the requested version.
EXPECTED_SHA256="$(awk -v v="$ACTIONLINT_VERSION" '$1 == v { print $2; exit }' "$DIGESTS_FILE" 2>/dev/null || true)"
[[ -n "$EXPECTED_SHA256" ]] || die "no reviewed digest for actionlint $ACTIONLINT_VERSION in $DIGESTS_FILE"
[[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "malformed digest for actionlint $ACTIONLINT_VERSION in $DIGESTS_FILE"

command -v curl >/dev/null 2>&1 || die "curl is required to download actionlint"

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is available for archive verification"
  fi
}

WORK_DIR="$(mktemp -d)"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

ARCHIVE="${WORK_DIR}/${ARCHIVE_NAME}"

echo "==> Installing actionlint ${ACTIONLINT_VERSION}"

# Bounded retries with fail-on-HTTP-error. --retry all-errors would mask a
# 404 as a transient failure, so only transient errors are retried and any
# HTTP error status fails the download immediately.
RETRY_FLAGS=(--retry "$MAX_RETRIES" --retry-delay 2 --retry-connrefused)

if ! curl -fsSL "${RETRY_FLAGS[@]}" --max-time 120 -o "$ARCHIVE" "$ARCHIVE_URL"; then
  die "failed to download $ARCHIVE_URL after $MAX_RETRIES retries"
fi

[[ -f "$ARCHIVE" ]] || die "download produced no archive at $ARCHIVE"

ACTUAL_SHA256="$(sha256_of "$ARCHIVE")"
if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
  die "archive digest mismatch (expected ${EXPECTED_SHA256}, got ${ACTUAL_SHA256}); refusing to extract"
fi
echo "  ✓ archive digest verified (${ACTUAL_SHA256:0:12}...)"

# Extract only the actionlint executable; nothing else from the archive is
# installed.
tar -xzf "$ARCHIVE" -C "$WORK_DIR" actionlint
[[ -x "${WORK_DIR}/actionlint" ]] || die "archive did not contain an executable actionlint"

mkdir -p "$INSTALL_DIR"
install -m 0755 "${WORK_DIR}/actionlint" "${INSTALL_DIR}/actionlint"

INSTALLED_BIN="${INSTALL_DIR}/actionlint"
[[ -x "$INSTALLED_BIN" ]] || die "installation produced no executable at ${INSTALLED_BIN}"

VERSION_OUTPUT="$("$INSTALLED_BIN" --version 2>&1)" || VERSION_OUTPUT=""
if ! grep -Fq "$ACTIONLINT_VERSION" <<<"$VERSION_OUTPUT"; then
  die "${INSTALLED_BIN} did not report version ${ACTIONLINT_VERSION} (got: ${VERSION_OUTPUT:-no output})"
fi

echo "  ✓ actionlint ${ACTIONLINT_VERSION} installed at ${INSTALLED_BIN}"
