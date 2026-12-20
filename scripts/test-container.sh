#!/usr/bin/env bash
#
# End-to-end test of the Gradescope layer: builds a zip from the *working tree*,
# then exercises setup.sh and run_autograder in a clean ubuntu:22.04 container
# laid out the way Gradescope lays out /autograder.
#
#   ./scripts/test-container.sh <assignments-dir> <config.json> [submission.lean]
#
# The submission defaults to the assignment's fixtures/incomplete.lean.
#
# Needs a running Docker daemon and network access (it installs elan, the Lean
# toolchain and Lait). Takes several minutes on a cold run.
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 <assignments-dir> <config.json> [submission.lean]" >&2; exit 2
fi
dir=$(cd "$1" && pwd)
config=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
assignment=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["assignment"])' "$config")
fixture=${3:-$dir/$assignment/fixtures/incomplete.lean}
case "$fixture" in /*) ;; *) fixture=$PWD/$fixture ;; esac

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/stage/Assignments" "$work/sub"
rsync -a --exclude '.lake' --exclude '.git' --exclude 'autograder.zip' \
      --exclude 'Grading/Run.lean' --exclude 'Grading/raw.json' \
      --exclude 'Grading/results.json' --exclude 'Grading/rubric.json' \
      ./ "$work/stage/"
rsync -a --exclude '.DS_Store' "$dir/$assignment/" "$work/stage/Assignments/$assignment/"
cp gradescope/setup.sh gradescope/run_autograder "$work/stage/"
python3 - "$config" "$work/stage/config.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c.pop("assignments_dir", None)
json.dump(c, open(sys.argv[2], "w"), indent=2)
PY
chmod +x "$work/stage/setup.sh" "$work/stage/run_autograder"
(cd "$work/stage" && zip -qr "$work/autograder.zip" .)
cp "$fixture" "$work/sub/"

cat > "$work/run.sh" <<'INNER'
set -eux
apt-get update -qq && apt-get install -y -qq unzip >/dev/null
mkdir -p /autograder/source /autograder/results /autograder/submission
unzip -q /work/autograder.zip -d /autograder/source
cp /work/sub/*.lean /autograder/submission/
cd /autograder/source
bash setup.sh
bash run_autograder
echo "=========== results.json ==========="
cat /autograder/results/results.json
INNER

docker run --rm --platform linux/amd64 -v "$work":/work -w /work -e HOME=/root \
  ubuntu:22.04 bash /work/run.sh
