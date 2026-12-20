#!/usr/bin/env bash
#
# Gradescope image build.  Runs once, as root, when the autograder zip is
# uploaded -- not per submission.
set -euxo pipefail

apt-get update
apt-get install -y --no-install-recommends curl git ca-certificates

# No default toolchain: elan reads the project's `lean-toolchain` once it is
# invoked inside /autograder/source, and installs exactly that version.
curl -sSfL https://raw.githubusercontent.com/leanprover/elan/master/elan-init.sh \
  | sh -s -- -y --default-toolchain none
export PATH="$HOME/.elan/bin:$PATH"

cd /autograder/source

# Lait has no dependencies, so unlike a Mathlib autograder there is no build
# cache to fetch -- this is a plain, quick build.
lake build

# Grade the reference solution.  This proves the image works before any student
# sees it, and caches Grading/rubric.json, which is what lets a submission that
# fails to compile still be reported against the full list of problems.
lake exe lait-autograder --check
