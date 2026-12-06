#!/usr/bin/env bash
set -euo pipefail
# otelcol-install.sh — install the pinned OpenTelemetry Collector (contrib) binary
# and print its path (#2707, epic #2703, ADR-0019).
#
# The collector's redaction is a security boundary (ADR-0019, Consequences), so the
# binary that enforces it is pinned by version AND by the sha256 of the release
# tarball, per platform. The sha256 values below were taken from the release's own
# `<tarball>.sha256` assets on
# https://github.com/open-telemetry/opentelemetry-collector-releases/releases/tag/v0.166.0
# (and the linux_amd64 value re-checked against a downloaded tarball) — never
# guessed (CLAUDE.md). To bump: change OTELCOL_VERSION, replace all four sums from
# the new release's .sha256 assets, and run tests/otel_collector.bats.
#
# The tarball is cached in OTELCOL_CACHE_DIR (default
# ${XDG_CACHE_HOME:-$HOME/.cache}/otelcol-contrib) and its checksum is re-verified
# on EVERY run, cached or not, before the binary is (re)extracted and used. A
# tarball that fails the check is deleted with the binary extracted from it.
#
# Usage: otelcol-install.sh [--offline] [--print-platform]
#   --offline         use only the cache; never download
#   --print-platform  print the release platform name (e.g. linux_amd64) and exit
#
# stdout: the absolute path of the verified otelcol-contrib binary.
# Exit codes: 0 ok; 2 usage; 3 download failed (or nothing cached with
# --offline); 4 checksum mismatch; 5 unsupported platform.

OTELCOL_VERSION="0.166.0"

otelcol_sha256() {
  case "$1" in
  linux_amd64) echo 928cb39c115d428c53211818b7e33cd8b26810b8896dc74e0bd13b8d1457c391 ;;
  linux_arm64) echo 595e0f99e24d6e161f6fb4a0deea28ac18c4b93c5a4ee482fd3c0f85cbf15582 ;;
  darwin_amd64) echo 7cfc362e71824d6103b8a2486b04223e50268083f6519568eb399bfc2c4358cd ;;
  darwin_arm64) echo b7d9e47c0a09572eebc314ddebcea8773608bd3910d06164c57eb46bbc09adad ;;
  *) return 1 ;;
  esac
}

otelcol_platform() {
  local os arch
  case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=darwin ;;
    *) return 1 ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  printf '%s_%s\n' "$os" "$arch"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

offline=false
print_platform=false
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --offline) offline=true ;;
    --print-platform) print_platform=true ;;
    *) echo "usage: $(basename "$0") [--offline] [--print-platform]" >&2; exit 2 ;;
  esac
  shift
done

if ! platform="$(otelcol_platform)" || ! want="$(otelcol_sha256 "$platform")"; then
  echo "otelcol-install: unsupported platform $(uname -s)/$(uname -m)" >&2
  exit 5
fi
if [[ "$print_platform" = true ]]; then
  printf '%s\n' "$platform"
  exit 0
fi

cache_root="${OTELCOL_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/otelcol-contrib}"
cache="${cache_root}/${OTELCOL_VERSION}"
tarball_name="otelcol-contrib_${OTELCOL_VERSION}_${platform}.tar.gz"
tarball="${cache}/${tarball_name}"
bin_dir="${cache}/${platform}"
bin="${bin_dir}/otelcol-contrib"
url="https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v${OTELCOL_VERSION}/${tarball_name}"

mkdir -p "$cache"
# Absolute path, so the stdout contract holds for a relative OTELCOL_CACHE_DIR.
cache="$(CDPATH='' cd "$cache" && pwd)"
tarball="${cache}/${tarball_name}"
bin_dir="${cache}/${platform}"
bin="${bin_dir}/otelcol-contrib"

if [[ ! -f "$tarball" ]]; then
  if [[ "$offline" = true ]]; then
    echo "otelcol-install: --offline and no cached ${tarball_name} in ${cache}" >&2
    exit 3
  fi
  partial="$(mktemp "${cache}/.download.XXXXXX")"
  # Remove the partial download if interrupted; a no-op once it was moved.
  trap 'rm -f "$partial"' EXIT
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --retry-delay 2 --connect-timeout 20 -o "$partial" "$url"; then
    rm -f "$partial"
    echo "otelcol-install: download failed: ${url}" >&2
    exit 3
  fi
  mv -f "$partial" "$tarball"
fi

got="$(sha256_of "$tarball")"
if [[ "$got" != "$want" ]]; then
  rm -f "$tarball"
  rm -rf "$bin_dir"
  echo "otelcol-install: checksum mismatch for ${tarball_name}: want ${want}, got ${got}; deleted" >&2
  exit 4
fi

# Re-extract from the verified tarball every run, so a cached binary that was
# replaced or altered since the last run is never used.
rm -rf "$bin_dir"
mkdir -p "$bin_dir"
tar -xzf "$tarball" -C "$bin_dir" otelcol-contrib
chmod 0755 "$bin"
printf '%s\n' "$bin"
