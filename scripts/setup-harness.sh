#!/usr/bin/env bash
# scripts/setup-harness.sh
# Pinned, reproducible, opt-in setup for do-harness.
#
# Two independent integrity checks run in order:
#
# 1. The upstream installer script itself comes from a reviewed commit and its
#    SHA-256 is compared before a single line of it runs. Piping a moving
#    branch (`main`) into `sh` hands anyone who can write to the upstream
#    repository remote code execution here, without a change in this
#    repository and without a review.
# 2. The installer still verifies the release artifact against that release's
#    `checksums.txt`, so a truncated or corrupted download dies before
#    installation. That upstream check is kept, not replaced.
#
# The installed executable is then probed at the requested destination with
# `--version`, so an installation that produced nothing — or a different
# release than the one requested — fails instead of printing a checkmark. A
# `do-harness` that happens to be on `PATH` never satisfies that probe: the
# configured destination is what gets checked.

set -euo pipefail

DEFAULT_VERSION="v0.11.0"

# Reviewed installer revision: the commit that carries the v0.11.0 release, not
# a branch. Bumping DEFAULT_VERSION means re-reviewing and re-pinning both this
# revision and the digest below.
INSTALLER_REVISION="c672d1ad33dc750ec6c1211a8ee6dcb4f6b4c955"
# SHA-256 of the installer above (`sha256sum install.sh`).
INSTALLER_SHA256="d9612f0f8a39c802a28c5b7b902a97ae321c31859175cf7e946765f92c05ebc2"

DO_HARNESS_VERSION="${DO_HARNESS_VERSION:-$DEFAULT_VERSION}"
INSTALL_DIR="${DO_HARNESS_INSTALL_DIR:-$HOME/.local/bin}"
INSTALLER_URL="${DO_HARNESS_INSTALLER_URL:-https://raw.githubusercontent.com/d-o-hub/do-harness/${INSTALLER_REVISION}/scripts/install.sh}"
EXPECTED_INSTALLER_SHA256="${DO_HARNESS_INSTALLER_SHA256:-$INSTALLER_SHA256}"
DRY_RUN=0

# The Windows zip asset installs a `.exe`, so the destination name differs.
BIN_NAME="do-harness"
case "${OSTYPE:-}" in
  msys* | cygwin*) BIN_NAME="do-harness.exe" ;;
esac

die() {
  echo "  ✗ $*" >&2
  exit 1
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Installs a pinned release of do-harness into $INSTALL_DIR (or \$DO_HARNESS_INSTALL_DIR).
The installer revision and its digest are pinned in this script and verified
before execution; the release artifact is verified against the release's
checksums.txt. Setup is optional.

Options:
  --version VERSION   Version tag to install (default: $DEFAULT_VERSION)
  --bin-dir DIR       Target directory for binary (default: $HOME/.local/bin)
  --dry-run           Preview installation without executing
  -h, --help          Show this help message
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) DO_HARNESS_VERSION="$2"; shift 2 ;;
    --bin-dir) INSTALL_DIR="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h | --help) usage ;;
    *) echo "Unknown option: $1" >&2; usage ;;
  esac
done

echo "==> Setting up do-harness ($DO_HARNESS_VERSION)"

# The version the probe below must read back. `v0.11.0` and `0.11.0` are the
# same release, so normalise the leading `v` once and compare against that.
WANTED_VERSION="${DO_HARNESS_VERSION#v}"

# Dry run stays offline and side-effect free: no directory is created, nothing
# is downloaded, and the existing project configuration and hooks are untouched.
if [[ $DRY_RUN -eq 1 ]]; then
  echo "  [dry-run] Would download and verify do-harness $DO_HARNESS_VERSION into $INSTALL_DIR"
  echo "  [dry-run] Installer source: $INSTALLER_URL"
  echo "  [dry-run] No files written; do-harness.toml and .githooks are left as they are."
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is required to download the installer"

# Only the pinned https origin runs by default. A file:// URL is accepted only
# when a caller redirected it through the documented test seam, so a stray
# local file cannot pass as the reviewed installer.
case "$INSTALLER_URL" in
  https://*) ;;
  file://*)
    [[ -n "${DO_HARNESS_INSTALLER_URL:-}" ]] ||
      die "refusing a non-https installer URL: $INSTALLER_URL"
    echo "  ! installer URL overridden by DO_HARNESS_INSTALLER_URL (test seam): $INSTALLER_URL"
    ;;
  *) die "refusing a non-https installer URL: $INSTALLER_URL" ;;
esac

if [[ -n "${DO_HARNESS_INSTALLER_SHA256:-}" ]]; then
  echo "  ! installer digest overridden by DO_HARNESS_INSTALLER_SHA256 (test seam)"
fi

# Prints the SHA-256 of a file with whichever tool the platform ships.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is available for installer verification"
  fi
}

WORK_DIR="$(mktemp -d)"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

INSTALLER="${WORK_DIR}/install.sh"

echo "  Downloading reviewed installer revision ${INSTALLER_REVISION:0:12}..."
curl -fsSL --max-time 120 -o "$INSTALLER" "$INSTALLER_URL" ||
  die "could not download the installer from $INSTALLER_URL"

ACTUAL_SHA256="$(sha256_of "$INSTALLER")"
if [[ "$ACTUAL_SHA256" != "$EXPECTED_INSTALLER_SHA256" ]]; then
  die "installer digest mismatch (expected ${EXPECTED_INSTALLER_SHA256}, got ${ACTUAL_SHA256}); refusing to execute it"
fi
echo "  ✓ installer digest verified (${ACTUAL_SHA256:0:12})"

mkdir -p "$INSTALL_DIR"

echo "  Running the verified installer for $DO_HARNESS_VERSION (artifact checksum verified upstream)..."
sh "$INSTALLER" --version "$DO_HARNESS_VERSION" --bin-dir "$INSTALL_DIR"

# Verify the requested destination, not whatever `PATH` happens to resolve.
INSTALLED_BIN="${INSTALL_DIR}/${BIN_NAME}"
[[ -e "$INSTALLED_BIN" ]] || die "installer reported success but ${INSTALLED_BIN} is missing"
[[ -x "$INSTALLED_BIN" ]] || die "${INSTALLED_BIN} is not executable"

VERSION_OUTPUT="$("$INSTALLED_BIN" --version 2>&1)" || VERSION_OUTPUT=""
REPORTED_VERSION="$(
  printf '%s\n' "$VERSION_OUTPUT" |
    awk 'NR==1 { for (i = 1; i <= NF; i++) if ($i ~ /^v?[0-9]+\.[0-9]+\.[0-9]+/) { sub(/^v/, "", $i); print $i; exit } }'
)"
if [[ "$REPORTED_VERSION" != "$WANTED_VERSION" ]]; then
  die "${INSTALLED_BIN} did not report the requested version ${WANTED_VERSION} (got: ${VERSION_OUTPUT:-no output})"
fi

echo "  ✓ do-harness ${WANTED_VERSION} installed at ${INSTALLED_BIN} and reports that version."
echo "  Note: Existing project configuration (do-harness.toml) and git hooks (.githooks) are preserved."

case ":${PATH}:" in
  *":${INSTALL_DIR}:"*) ;;
  *)
    echo "  ! ${INSTALL_DIR} is not on PATH."
    echo "    Add it, or re-run with --bin-dir pointing at a directory that is."
    ;;
esac
