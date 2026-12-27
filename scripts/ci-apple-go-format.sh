#!/usr/bin/env bash
# Shared by hosted Go and the Studio Linux VM. Bound the argument list even
# when Git for Windows has to quote paths before launching the native gofmt.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
list="$(mktemp)"
trap 'rm -f "$list"' EXIT
git ls-files -z -- '*.go' > "$list"
[[ -s "$list" ]] || { echo "No tracked Go files" >&2; exit 1; }
unformatted="$(xargs -0 -n 64 -s 16000 gofmt -l -- < "$list")"
if [[ -n "$unformatted" ]]; then
  printf 'Unformatted Go files\n%s\n' "$unformatted" >&2
  exit 1
fi
