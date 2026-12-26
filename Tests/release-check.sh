#!/bin/bash
# Tests this exact commit and records the pass that a version tag needs.
# Usage: Tests/release-check.sh   (MACROBO_DISKS=<folder of mounted test disks> to reuse them)
set -euo pipefail
cd "$(dirname "$0")/.."
[ -z "$(git status --porcelain)" ] || { echo "Commit or remove local changes first."; exit 1; }
commit=$(git rev-parse HEAD)
./build.sh --universal
binary="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/macrobo"
swift test
cases=($(sed -nE "s/^@case\('([A-Z0-9]+)'\).*/\1/p" Tests/acceptance.py))
for ((i = 0; i < ${#cases[@]}; i += 20)); do python3 Tests/acceptance.py "$binary" "${cases[@]:i:20}"; done
[ -z "$(git status --porcelain)" ] && [ "$(git rev-parse HEAD)" = "$commit" ] || { echo "The code changed during the tests."; exit 1; }
records="$(git rev-parse --git-common-dir)/release-check-pass"
mkdir -p "$records"
printf '{"commit": "%s", "tree": "%s", "result": "pass", "runner": "Tests/release-check.sh"}\n' "$commit" "$(git rev-parse HEAD^{tree})" > "$records/$commit"
echo "Passed: $("$binary" --version), ${#cases[@]} acceptance cases, unit tests; recorded for $commit"
