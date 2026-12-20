# lait-autograder

A [Gradescope](https://gradescope-autograders.readthedocs.io/) autograder for
[Lait](https://github.com/gancherj/Lait). Students upload one `.lean` Lait file;
the autograder runs the instructor's tests against it and reports per-problem
scores.

This autograder is based upon a previous autograder written for Lean: https://github.com/robertylewis/lean4-autograder-main

## How it works

A submission is a Lean file that switches into Lait mode:

```lean
import Lait
#lait

def min (i : Int) (j : Int) : Int := ...
```

Because `#lait` replaces Lean's command parser, the submission cannot be graded
by importing it as a module and calling into it — and because the stencil hole
`...` is a *runtime* error rather than a compile error, an unimplemented
submission compiles fine. Grading is therefore test-driven: the submission is
spliced into an assignment template and evaluated.

For each submission the driver:

1. finds the `.lean` file in `/autograder/submission`;
2. **validates its header** — only `import Lait`, blank lines and comments may
   precede `#lait`. Everything before `#lait` is ordinary Lean, which runs
   arbitrary `IO` at elaboration time, so this check is what stops a submission
   from simply overwriting `results.json`;
3. splices the body into `<assignments-dir>/<name>/Autograder.lean` in place of the
   `--#SUBMISSION#` marker, producing `Grading/Run.lean`;
4. runs `lake env lean Grading/Run.lean` under a wall-clock timeout;
5. reads the outcomes and writes `/autograder/results/results.json`.

Everything happens in one `lean` invocation on one file. That matters: a student
who leaves a *failing* `#test` in their submission would make a separate
`lake build` of their file exit nonzero and produce no `.olean`, and a
merely-imperfect submission would become ungradeable. Spliced into a single file,
their logged errors are just noise.

## Writing an assignment

Assignments are course content, so they do not live in this repository. Keep
them in a directory of your own (an *assignments directory*) with one
subdirectory per assignment, and pass it to the driver and the scripts below.
For CS4400 that is `solns/Autograders/Lait/` in the course repository, whose
`ag` script wraps everything here.

An assignment lives in `<assignments-dir>/<Name>/`. Its template is
`<assignments-dir>/<Name>/Autograder.lean`:

```lean
import LaitAutograder.Runtime
delete_token ">>"

{lait_decl Student
#include stdlib
--#SUBMISSION#
}

lait_suite Hw1 where
  def ref_min (i : Int) (j : Int) : Int := if i < j then i else j

  #graded "min: 3 and 4"            (points := 2) := min 3 4 === 3
  #graded "min: negative arguments" (points := 2) := min (-7) 4 === ref_min (-7) 4
  #graded "sorted?: empty list"     (points := 2) (visibility := hidden) := sorted? [] === true
```

- Plain `def`/`type` declarations are helpers: reference implementations,
  fixtures, comparison functions. They are in scope for every test.
  **Give them distinctive names.** Lait requires top-level names to be unique,
  and the submission is declared before the helpers, so a student who happens to
  define `ref_min` too would fail the whole assignment with a duplicate-name
  error. A `ref_` prefix is enough.
- `#graded "name" (points := n) := lhs === rhs` compares both sides with Lait's
  `==` and shows both, pretty-printed, when they differ.
  `#graded "name" := e` instead requires `e` to evaluate to `true`.
- `#graded_error "name" (points := n) := e ~ "runtime error"` requires `e` to
  raise an error whose message contains the given string (the same check as
  Lait's `#test_error`). Returning a value, raising a different error, an
  unimplemented `...` and hitting the step limit all fail. Leave off
  `~ "..."` to accept any error the program raises.
- `(visibility := ...)` takes `visible` (the default), `hidden`,
  `after_due_date` or `after_published`.
- `lait_suite` must be the **last command in the file** — it parses its items
  greedily, and it writes the results itself.

Add a reference solution at `<assignments-dir>/<Name>/Solution.lean`, written
exactly as a student would write it. Then, from this repository:

```sh
lake build
lake exe lait-autograder --check --assignments-dir <assignments-dir> --assignment Hw1
```

`--check` grades the reference solution and fails unless it scores full marks, so
a typo in a test is caught before any student sees it. It also writes
`Grading/rubric.json`, which is what lets a submission that fails to compile
still be reported against the full list of problems.

To try a submission locally:

```sh
lake exe lait-autograder --local path/to/submission.lean --assignments-dir <assignments-dir> --assignment Hw1
```

The driver runs `lake env lean` in the current directory, so run it from this
repository's root, and give it absolute paths or paths relative to that root.

## Deploying

```sh
./gradescope/make_autograder.sh <assignments-dir> path/to/config.json [out.zip]
```

`config.json` picks the assignment:

```json
{"assignment": "Hw2", "submission_file": null, "timeout_seconds": 300}
```

All three fields are required. Set `submission_file` to a filename (e.g.
`"Basic.lean"`) if students upload a whole folder rather than a single file.
Upload the zip to Gradescope.

The zip holds this repository's HEAD plus that one assignment, copied to
`Assignments/<Name>/` (the driver's default `assignments_dir`), so hidden tests
ship inside the image and are never exposed. `setup.sh` installs elan, runs `lake build`, and then runs
`--check`, so a broken assignment fails the image build rather than every
submission. Lait has no dependencies, so there is no Mathlib cache step and the
build is quick.

## Grading semantics and limits

- **Tests are isolated from each other.** A `#eval` that raises is recorded and
  elaboration continues (`Lait/Eval.lean:428-438`), and each one gets a fresh
  100k-step budget (`Lait/Eval.lean:274-275`). One problem that loops forever or
  is still `...` does not zero the others.
- **A definition that raises when it is declared only fails itself.** A
  value-level `def` (one with no parameters) is evaluated as soon as it is
  declared, so its body can raise before anything uses it. Lait records the
  failure against that binding and carries on, so the rest of the submission is
  still graded, and using the failed definition raises with its name.
  *This needs the `Val.VFailed` fix in Lait* — see below.
- **A type error is all-or-nothing.** `{lait_decl ...}` abandons the whole block
  on a type error (`Lait/Elab.lean:798-812`), so a submission that does not type
  check scores zero everywhere, and only the first error is reported.
- **The submission's own `#eval`s are ignored.** `#include Student` replays them
  into the suite's results, but included declarations are stripped of source
  info, so the suite keeps only position-carrying results — exactly its own
  tests. Give each assignment a `stray-evals` fixture to guard this.
- **Keep each test under 100k interpreter steps.**
- A parse error in the submission can swallow the rest of the generated file; the
  driver falls back to reporting the captured diagnostics, with line numbers
  mapped back to the student's own file.

## Lait version

`lakefile.toml` pins Lait to an exact revision rather than a branch, so that a
push to Lait cannot silently change what a submitted assignment scores. Bumping
it is a deliberate edit.

The pin must include the `Val.VFailed` fix to `Lait/Eval.lean`
(a `failing-toplevel` fixture in each assignment covers it). Without it, a
value-level definition whose body raises aborts the whole declaration group, and
one leftover debugging line zeroes an otherwise-perfect submission.

## Tests

For each assignment, grades the reference solution and every fixture in
`Assignments/<Name>/fixtures/`, checks the resulting scores, and validates the
`results.json` schema.

```sh
./scripts/run-tests.sh <assignments-dir> [Hw1 Hw2 ...]
```

Each assignment lists its fixtures and expected scores in
`<assignments-dir>/<Name>/expected.txt`, one `<fixture> <score> <total>` per
line (`Solution` means `Solution.lean`; `#` starts a comment). With no names,
every assignment that has an `expected.txt` is tested. CI only builds the
engine, because the assignments are not in this repository.

To exercise the Gradescope layer itself — `setup.sh` and `run_autograder`, in a
clean container laid out the way Gradescope lays out `/autograder`:

```sh
./scripts/test-container.sh <assignments-dir> config.json              # the `incomplete` fixture
./scripts/test-container.sh <assignments-dir> config.json other.lean
```

This needs a running Docker daemon and network access, and takes several minutes
on a cold run, so it is not part of `run-tests.sh` or CI.

## Layout

| Path | What it is |
|---|---|
| `Main.lean` | The driver. Never imports Lait, so a broken submission cannot stop it writing a results file |
| `LaitAutograder/Schema.lean` | Data shared by both halves |
| `LaitAutograder/Runtime.lean` | `lait_suite`, and extracting outcomes from Lait. The only module that imports Lait |
| `LaitAutograder/Report.lean` | Gradescope's `results.json` |
| `gradescope/` | `setup.sh`, `run_autograder`, `make_autograder.sh` |
| `<assignments-dir>/<Name>/` (elsewhere) | One directory per assignment: `Autograder.lean` (template), `Solution.lean`, `fixtures/`, `expected.txt` |
