import LaitAutograder.Schema

/-!
Assembly of Gradescope's `results.json`.

Gradescope's schema is snake_case (`max_score`, `output_format`) and expects a
non-empty `tests` array; the JSON is produced with Lean's `ToJson`, which escapes
strings correctly -- student output routinely contains quotes and newlines.
-/

open Lean

namespace LaitAutograder

/-- One Gradescope test case.  Field names are exactly the keys Gradescope reads. -/
structure GradescopeTest where
  name : String
  score : Float
  max_score : Float
  status : String
  output : String
  visibility : String
  deriving ToJson, Inhabited

/-- The `results.json` document. -/
structure GradescopeResults where
  tests : Array GradescopeTest
  output : String
  output_format : String := "text"
  deriving ToJson, Inhabited

private def containsSub (hay needle : String) : Bool :=
  (hay.splitOn needle).length > 1

/-- Rewrite an interpreter error into something a student can act on.  Anything
unrecognised is passed through: a raw Lait error is still more useful than a
generic "test failed". -/
def studentMessage (err : String) : String :=
  if containsSub err "unimplemented" then
    "This problem is not implemented yet — the `...` placeholder is still in your solution."
  else if containsSub err "Step limit exceeded" then
    "Your solution ran too long on this input, so the autograder stopped it. \
     This usually means a recursive call that never reaches a base case."
  else if containsSub err "Equality not supported for functions" then
    "This test tried to compare two functions, which Lait cannot do. \
     Check that your definition takes all of its arguments."
  else if containsSub err "Could not find case for match" then
    s!"Your solution reached a `match` with no matching case ({err})."
  else
    err

private def testOutput (t : RawTest) : String :=
  match t.error? with
  | some e => studentMessage e
  | none =>
    if t.passed then
      "Passed."
    else
      match t.actual?, t.expected? with
      | some a, some e => s!"Expected: {e}\nGot:      {a}"
      | _, _ => "This test did not pass."

private def toGradescopeTest (t : RawTest) : GradescopeTest :=
  { name       := t.info.name
    score      := if t.passed then t.info.points else 0.0
    max_score  := t.info.points
    status     := if t.passed then "passed" else "failed"
    output     := testOutput t
    visibility := t.info.visibility.toGradescope }

/-- Gradescope rejects a results file with no test cases, so anything that would
produce an empty array is replaced by a single visible failure. -/
private def nonEmpty (ts : Array GradescopeTest) (msg : String) : Array GradescopeTest :=
  if ts.isEmpty then
    #[{ name := "Autograder", score := 0.0, max_score := 0.0, status := "failed",
        output := msg, visibility := "visible" }]
  else ts

/-- Render a completed grading run. -/
def render (raw : RawResults) (extraOutput : String := "") : GradescopeResults :=
  let header :=
    match raw.compileError? with
    | some e =>
      s!"Your submission did not compile, so no tests could be run.\n\n\
         Lait reported:\n{e}\n\n\
         An error anywhere in the file stops the whole file from being checked, so \
         fixing this one may reveal others."
    | none =>
      let passed := raw.tests.countP (·.passed)
      s!"Passed {passed} of {raw.tests.size} tests."
  -- On a compile failure the same error would otherwise be repeated under every
  -- test; it belongs in the submission-level output instead.
  let tests :=
    if raw.compileError?.isSome then
      raw.tests.map fun t =>
        { toGradescopeTest t with
          output := "Not run: your submission did not compile. See the output above." }
    else
      raw.tests.map toGradescopeTest
  { tests  := nonEmpty tests header
    output := if extraOutput.isEmpty then header else s!"{header}\n\n{extraOutput}" }

/-- Render a run that never reached the point of producing results -- a parse
error, a timeout, a crash.  The rubric is the one cached at image-build time, so
the student still sees every problem they were being graded on. -/
def renderFailure (rubric : Array TestMeta) (summary : String) (details : String := "") :
    GradescopeResults :=
  let tests := rubric.map fun info =>
    { name       := info.name
      score      := 0.0
      max_score  := info.points
      status     := "failed"
      output     := summary
      visibility := info.visibility.toGradescope : GradescopeTest }
  { tests  := nonEmpty tests summary
    output := if details.isEmpty then summary else s!"{summary}\n\n{details}" }

def GradescopeResults.render (r : GradescopeResults) : String := (toJson r).pretty

end LaitAutograder
