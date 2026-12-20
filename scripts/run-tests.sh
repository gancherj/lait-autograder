#!/usr/bin/env bash
#
# End-to-end tests: for each assignment, grade the reference solution and every
# fixture listed in its expected.txt, and check the scores and the shape of the
# emitted results.json.
#
#   ./scripts/run-tests.sh <assignments-dir> [Hw1 Hw2 ...]
#
# Assignments live with the course, not in this repository. With no names, every
# subdirectory of <assignments-dir> that has an expected.txt is tested.
#
# expected.txt holds one line per fixture: `<fixture> <score> <total>`, where
# `Solution` means Solution.lean and anything else means fixtures/<name>.lean.
# `#` starts a comment.
set -uo pipefail

if [ $# -lt 1 ]; then
  echo "usage: $0 <assignments-dir> [assignment ...]" >&2; exit 2
fi
dir=$(cd "$1" && pwd) || exit 2
shift
cd "$(dirname "$0")/.."

AG=./.lake/build/bin/lait-autograder
fail=0

check_schema () {
  python3 - <<'PY'
import json
d = json.load(open("Grading/results.json"))
assert d["output_format"] == "text", "missing output_format"
assert isinstance(d["output"], str) and d["output"], "missing output"
assert d["tests"], "Gradescope rejects an empty tests array"
for t in d["tests"]:
    for k in ("name", "score", "max_score", "status", "output", "visibility"):
        assert k in t, f"test case missing {k}"
    assert t["status"] in ("passed", "failed"), t["status"]
    assert t["visibility"] in ("visible", "hidden", "after_due_date", "after_published")
PY
}

check_check () {  # assignment
  # Also caches Grading/rubric.json, which the fixtures that fail to compile
  # are reported against -- so run it before each assignment's fixtures.
  if $AG --check --assignments-dir "$dir" --assignment "$1" > /dev/null 2>&1; then
    echo "  ok       $1 --check"
  else
    echo "  FAILED   $1 --check"; fail=1
  fi
}

check_score () {  # assignment fixture expected_score expected_total
  local hw=$1 fixture=$2 want=$3 total=$4
  local file
  if [ "$fixture" = "Solution" ]; then
    file=$dir/$hw/Solution.lean
  else
    file=$dir/$hw/fixtures/$fixture.lean
  fi
  $AG --local "$file" --assignments-dir "$dir" --assignment "$hw" > /dev/null 2>&1
  local got
  got=$(python3 - <<PY
import json
d = json.load(open("Grading/results.json"))
print("%g %g" % (sum(t["score"] for t in d["tests"]),
                 sum(t["max_score"] for t in d["tests"])))
PY
)
  if [ "$got" != "$want $total" ]; then
    echo "  FAILED   $hw/$fixture: expected '$want $total', got '$got'"
    fail=1
  elif ! check_schema; then
    echo "  FAILED   $hw/$fixture: results.json does not match Gradescope's schema"
    fail=1
  else
    echo "  ok       $hw/$fixture ($got)"
  fi
}

if [ $# -gt 0 ]; then
  hws=("$@")
else
  hws=()
  for d in "$dir"/*/; do
    [ -f "$d/expected.txt" ] && hws+=("$(basename "$d")")
  done
fi
if [ ${#hws[@]} -eq 0 ]; then
  echo "no assignments with an expected.txt under $dir" >&2; exit 2
fi

for hw in "${hws[@]}"; do
  echo "$hw:"
  if [ ! -f "$dir/$hw/expected.txt" ]; then
    echo "  FAILED   $hw has no expected.txt"; fail=1; continue
  fi
  check_check "$hw"
  while read -r fixture want total _; do
    case "$fixture" in ''|'#'*) continue ;; esac
    check_score "$hw" "$fixture" "$want" "$total"
  done < "$dir/$hw/expected.txt"
done

if [ $fail -eq 0 ]; then echo "all tests passed"; else echo "TESTS FAILED"; fi
exit $fail
