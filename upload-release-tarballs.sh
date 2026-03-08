#!/usr/bin/env bash
#
# Upload clang tarballs as a GitHub release.
#
# Usage:
#   ./upload-release-tarballs.sh [--title TITLE] [--message MSG] <tag> <tarball>...
#
# Example:
#   ./upload-release-tarballs.sh --title "My Release" --message "Custom notes" \
#     v23.0.0 ../clang-23-x86-64-v3-mtune-znver2.tar.gz ../clang-23-znver5.tar.gz
#
set -euo pipefail

TITLE=""
MESSAGE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --title)   TITLE="$2";   shift 2 ;;
    --message) MESSAGE="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^$/s/^#//p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *) break ;;
  esac
done

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 [--title TITLE] [--message MSG] <tag> <tarball>..." >&2
  exit 1
fi

TAG="$1"; shift
TARBALLS=("$@")

# Validate tarballs exist
for tb in "${TARBALLS[@]}"; do
  if [[ ! -f "$tb" ]]; then
    echo "Error: $tb not found" >&2
    exit 1
  fi
done

# Extract clang version from first tarball
CLANG_VERSION=$(tar tzf "${TARBALLS[0]}" | head -1 | grep -oP 'clang-\K\d+')

# Default title
if [[ -z "$TITLE" ]]; then
  TITLE="clang-${CLANG_VERSION} PGO+ThinLTO+BOLT"
fi

# Default release notes
if [[ -z "$MESSAGE" ]]; then
  MESSAGE="PGO + ThinLTO + BOLT optimized clang-${CLANG_VERSION}.

Benchmark: ~1.5x faster than system clang-20 on mlir-opt build (Zen 5).

Tarballs:"
  for tb in "${TARBALLS[@]}"; do
    MESSAGE+=$'\n'"- $(basename "$tb")"
  done
fi

echo "Creating release $TAG with ${#TARBALLS[@]} tarball(s)..."
gh release create "$TAG" \
  --title "$TITLE" \
  --notes "$MESSAGE" \
  "${TARBALLS[@]}"
