#!/usr/bin/env bash
#
# Build the zip to upload to Gradescope.
#
#   ./gradescope/make_autograder.sh <assignments-dir> <config.json> [output.zip]
#
# The engine comes from this repository's HEAD; the assignment named in
# config.json is copied from <assignments-dir> (as it is on disk) into the image
# at Assignments/<name>, so the hidden tests ship inside the image and are never
# exposed to students. The output defaults to ./autograder.zip in the directory
# you run this from.
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "usage: $0 <assignments-dir> <config.json> [output.zip]" >&2; exit 2
fi
dir=$(cd "$1" && pwd)
config=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
out=${3:-$PWD/autograder.zip}
case "$out" in /*) ;; *) out=$PWD/$out ;; esac

assignment=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["assignment"])' "$config")
if [ ! -f "$dir/$assignment/Autograder.lean" ]; then
  echo "error: $dir/$assignment/Autograder.lean does not exist" >&2; exit 1
fi

cd "$(dirname "$0")/.."

if ! git diff --quiet HEAD -- .; then
  echo "warning: the engine's working tree is dirty; the zip is built from HEAD, not" >&2
  echo "         from your uncommitted changes. Commit first if that is not what you want." >&2
fi

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT

git archive HEAD | tar -x -C "$staging"

mkdir -p "$staging/Assignments"
rsync -a --exclude '.DS_Store' "$dir/$assignment/" "$staging/Assignments/$assignment/"

# Gradescope looks for these at the root of the archive; /autograder/source is
# where the archive is extracted, which is also the Lake package root. The
# image always reads assignments from the default Assignments/ directory.
cp gradescope/setup.sh gradescope/run_autograder "$staging/"
python3 - "$config" "$staging/config.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c.pop("assignments_dir", None)
json.dump(c, open(sys.argv[2], "w"), indent=2)
PY
chmod +x "$staging/setup.sh" "$staging/run_autograder"

rm -f "$out"
(cd "$staging" && zip -qr "$out" .)
echo "wrote $out ($(du -h "$out" | cut -f1)) for $assignment"
