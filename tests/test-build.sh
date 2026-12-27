#!/usr/bin/env bash
# Hermetic tests for build.sh argument/path-traversal guards and script hygiene.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

rc=0
bash ./build.sh >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 1 ] || { echo "FAIL: missing profile should exit 1, got $rc" >&2; exit 1; }

for bad in "../evil" "a/b" ".." "foo bar"; do
    rc=0
    out=$(bash ./build.sh "$bad" 2>&1) || rc=$?
    [ "$rc" -eq 1 ] || { echo "FAIL: invalid profile '$bad' should exit 1, got $rc" >&2; exit 1; }
    grep -q "Invalid profile name" <<<"$out" || { echo "FAIL: expected invalid profile message for '$bad': $out" >&2; exit 1; }
done

rc=0
out=$(bash ./build.sh nonexistent-profile-xyz 2>&1) || rc=$?
[ "$rc" -eq 1 ] || { echo "FAIL: unknown profile should exit 1, got $rc" >&2; exit 1; }
grep -q "not found" <<<"$out" || { echo "FAIL: expected not found message: $out" >&2; exit 1; }

for bad_dev in "../secret" "a/b" ".."; do
    rc=0
    out=$(bash ./build.sh nonexistent-profile-xyz "$bad_dev" 2>&1) || rc=$?
    [ "$rc" -eq 1 ] || { echo "FAIL: invalid device '$bad_dev' should exit 1, got $rc" >&2; exit 1; }
    grep -q "Invalid device name" <<<"$out" || { echo "FAIL: expected invalid device message for '$bad_dev': $out" >&2; exit 1; }
done

echo "test-build: ok"
