import Lait
import LaitAutograder.Schema

/-!
The half of the autograder that speaks Lait.

`lait_suite` builds a Lait module of tests against the submission, runs it, and
writes the outcomes to `$LAIT_AG_RAW`.  It runs *inside* the generated grading
file (`Grading/Run.lean`), not in the driver executable.

Note that this module imports `Lait`, which registers `Int`/`Bool`/`String`/`Unit`
as parser tokens, so Lean's types of those names must be written `_root_.String`
and so on throughout.
-/

open Lean Elab Command

namespace LaitAutograder

/-- The Lait module the tests are written against.  A grading file always splices
the submission into a `{lait_decl Student ...}` block. -/
def submissionModule : Name := `Student

/-- Rubrics of the suites declared so far, keyed by suite name.  Registered
*before* the suite's Lait block is elaborated, so that the full rubric is still
available when the block fails to compile. -/
initialize suiteExt : EnvExtension (Array (Name × Array TestMeta)) ←
  registerEnvExtension (pure #[])

def getRubric (suite : Name) : CoreM (Option (Array TestMeta)) := do
  return (suiteExt.getState (← getEnv)).findSome? fun (n, ms) =>
    if n == suite then some ms else none

/-! ## Reading the outcomes back -/

private def containsSub (hay needle : _root_.String) : _root_.Bool :=
  (hay.splitOn needle).length > 1

/-- Turn one `#eval` outcome into a graded result. -/
private def decodeOutcome (info : TestMeta) (r : EvalResult) : RawTest :=
  match info.raises? with
  | some msg =>
    -- A `#graded_error` test: the same check as Lait's `#test_error`.  The step
    -- limit is not a program error, and its message never contains `msg`, so a
    -- submission that loops does not pass by accident.
    -- An empty `msg` (a `#graded_error` without `~`) accepts any program error.
    let expected := if msg.isEmpty then "an error" else s!"an error containing \"{msg}\""
    match r.result with
    | .error e =>
      -- Checked first, so that a test which accepts any error is not passed by
      -- an unimplemented `...` hole.  Leave these to `studentMessage`, which
      -- explains them better.
      if containsSub e "unimplemented" || containsSub e "Step limit exceeded" then
        { info, passed := Bool.false, error? := some e }
      else if msg.isEmpty || containsSub e msg then { info, passed := Bool.true }
      else { info, passed := Bool.false, expected? := some expected,
             actual? := some s!"an error \"{e}\"" }
    | .ok v =>
      { info, passed := Bool.false, expected? := some expected,
        actual? := some s!"no error; the result was {v.pretty}" }
  | none =>
  match r.result with
  | .error e => { info, passed := Bool.false, error? := some e }
  | .ok v =>
    match v with
    | .VPair (.VConst (Const.Bool ok))
        (.VPair (.VConst (Const.String actual)) (.VConst (Const.String expected))) =>
        { info, passed := ok, actual? := some actual, expected? := some expected }
    | .VConst (Const.Bool ok) => { info, passed := ok }
    | other =>
        { info, passed := Bool.false,
          error? := some s!"autograder: this test produced {other.pretty}, which is not a Bool" }

/--
Collect the suite's results.

The filter on `getPos?` is what separates the instructor's tests from the
submission's own `#eval`s.  `#include Student` re-elaborates the submission's
declarations into this module (`Lait/Elab.lean:667-693`) and *replays* any `#eval`
it contains, so the results array can hold extra entries; but included
declarations are stripped of source info (`clearSourceInfo` there, and
`Syntax.strip` in `mkSurfaceDeclEntry`), whereas the `#eval`s this suite
generated carry a range from the assignment file.  Position-carrying results are
therefore exactly this suite's tests, in declaration order.
-/
def collectResults (suite : Name) : CoreM RawResults := do
  let some metas ← getRubric suite
    | throwError "no `lait_suite {suite}` was declared in this file"
  let results := (← getEvalResults suite).filter (·.stx.getPos?.isSome)
  if results.size == metas.size then
    return { assignment := suite.toString, tests := metas.zipWith decodeOutcome results }
  -- Otherwise the block never ran to completion: the submission (or a helper)
  -- failed to type check, so `{lait_decl}` threw and the tests never evaluated.
  -- Report the whole rubric as failed, carrying whatever error was recorded.
  --
  -- Prefer the error recorded against the submission itself.  When the submission
  -- does not type check, `{lait_decl Student ...}` stores the real message via
  -- `recordModuleError` (`Lait/Elab.lean:785-790`) and this suite only sees the
  -- downstream `unknown lait module `Student``, which tells a student nothing.
  let lastError (rs : Array EvalResult) : Option _root_.String :=
    rs.foldl (fun acc r => match r.result with
                           | .error e => some e
                           | .ok _ => acc) none
  let msg ←
    match lastError (← getEvalResults submissionModule) with
    | some e => pure e
    | none =>
      -- Nothing was recorded against the submission, so it did not even parse:
      -- `{lait_decl Student ...}` never ran, and all this suite saw was the
      -- include failing.  Say what actually happened.
      match lastError results with
      | some e =>
        pure <| if e == s!"unknown lait module `{submissionModule}`" then
            "your submission could not be parsed, so none of it could be checked"
          else e
      | none => pure "the submission could not be compiled, so no tests could be run"
  return { assignment := suite.toString
           compileError? := some msg
           tests := metas.map fun info => { info, passed := Bool.false, error? := some msg } }

/-- Write the suite's results to `$LAIT_AG_RAW`, if that variable is set.

Gating on the variable keeps the assignment file inert when an instructor simply
opens it in an editor: only a real grading run, which sets `LAIT_AG_RAW`, writes
anything to disk. -/
def emitRawIfRequested (suite : Name) : CoreM _root_.Unit := do
  match ← IO.getEnv "LAIT_AG_RAW" with
  | none => pure ⟨⟩
  | some path => IO.FS.writeFile path (toJson (← collectResults suite)).pretty

/-! ## `lait_suite` syntax -/

declare_syntax_cat lait_test_opt
syntax "(" &"points" ":=" num ")" : lait_test_opt
syntax "(" &"points" ":=" scientific ")" : lait_test_opt
syntax "(" &"visibility" ":=" ident ")" : lait_test_opt

declare_syntax_cat lait_suite_item
/-- A helper definition available to the tests: reference implementations,
comparison helpers, fixtures. -/
syntax lait_decl : lait_suite_item
/-- One graded test.  `#graded "name" (points := 2) := lhs === rhs` compares the
two sides with Lait's `==` and reports both pretty-printed on failure; the
shorter `#graded "name" (points := 2) := e` just requires `e` to evaluate to
`true`.

The keyword is `#`-prefixed on purpose.  A plain word would have to be a reserved
token to win against the `lait_decl` alternative above (a category parser, which
the leading-token index treats as matching anything), and reserving a word makes
it unusable as an identifier in the *submission*, which is spliced into the same
file. -/
syntax "#graded" str lait_test_opt* ":=" lait_exp ("===" lait_exp)? : lait_suite_item
/-- One graded test that expects a runtime error.
`#graded_error "name" (points := 2) := e ~ "runtime error"` passes only if
evaluating `e` raises an error whose message contains the given string -- the
same check as Lait's `#test_error`.  Without `~ "..."`, any error raised by the
program passes.  Running out of steps, or reaching an unimplemented `...`, never
counts. -/
syntax "#graded_error" str lait_test_opt* ":=" lait_exp ("~" str)? : lait_suite_item

/--
Declare the graded test suite for an assignment.

Expands to a single `{lait_decl <name> ... }` block containing `#include Student`,
the helper declarations and one `#eval` per test, then writes the outcomes to
`$LAIT_AG_RAW`.  Because the items are parsed greedily this must be the last
command in the file.
-/
syntax (name := laitSuite) "lait_suite" ident "where" lait_suite_item* : command

/-! ## Expansion -/

/-- A `lait_exp` that is just the variable `n`, built unhygienically: Lait
resolves names by string, so a hygienic macro-scoped identifier would not be
found (`Variable toString._@... not found`). -/
private def laitVar (n : Name) : CommandElabM (TSyntax `lait_exp) := do
  let i := mkIdent n
  `(lait_exp| $i:ident)

private def optsToMeta (name : _root_.String) (opts : Array (TSyntax `lait_test_opt)) :
    CommandElabM TestMeta := do
  let mut points : Float := 1.0
  let mut visibility : Visibility := .visible
  for o in opts do
    match o with
    | `(lait_test_opt| (points := $n:num)) => points := n.getNat.toFloat
    | `(lait_test_opt| (points := $n:scientific)) =>
        let (m, sign, e) := n.getScientific
        points := OfScientific.ofScientific m sign e
    | `(lait_test_opt| (visibility := $v:ident)) =>
        let s := v.getId.toString
        -- accept the Gradescope spelling and the camelCase constructor name
        let vis? := Visibility.ofString? s <|>
          (match s with
           | "afterDueDate"   => some .afterDueDate
           | "afterPublished" => some .afterPublished
           | _                => none)
        match vis? with
        | some vis => visibility := vis
        | none => throwErrorAt v
            s!"unknown visibility `{s}`; expected visible, hidden, after_due_date \
               or after_published"
    | _ => throwErrorAt o "unrecognised test option"
  return { name, points, visibility }

/-- The `#eval` declaration computing one test's verdict.

With an expected side, the result is the nested pair
`(passed, (toString actual, toString expected))`, which `decodeOutcome` takes
apart.  `let`-binding both sides means each is evaluated exactly once, so a test
over a `Ref` behaves the way the instructor wrote it. -/
private def mkTestDecl (lhs : TSyntax `lait_exp) (rhs? : Option (TSyntax `lait_exp)) :
    CommandElabM (TSyntax `lait_decl) := do
  match rhs? with
  | none => `(lait_decl| #eval $lhs)
  | some rhs =>
    let aId := mkIdent `__ag_actual
    let bId := mkIdent `__ag_expected
    let a ← laitVar `__ag_actual
    let b ← laitVar `__ag_expected
    let ts ← laitVar `toString
    `(lait_decl|
        #eval let $aId:ident := $lhs in
              let $bId:ident := $rhs in
              ($a == $b, ($ts $a, $ts $b)))

/-- Reject `#eval`/`#test`/`#check`/`#test_error` among the helper declarations.

`collectResults` pairs tests with the rubric by position among the
position-carrying `#eval` results, so a stray `#eval` written directly in the
suite would shift every subsequent test onto the wrong rubric entry.  (A stray
`#eval` in the *submission* is harmless -- that is what the filter is for.) -/
private def checkHelperDecl (d : TSyntax `lait_decl) : CommandElabM _root_.Unit := do
  match d with
  | `(lait_decl| #eval $_) | `(lait_decl| #test $_ === $_)
  | `(lait_decl| #test_error $_ ~ $_) | `(lait_decl| #check $_) =>
      throwErrorAt d "`#eval`, `#test`, `#test_error` and `#check` are not allowed in a \
        `lait_suite`; write a `#graded` or `#graded_error` clause instead"
  | _ => pure ⟨⟩

@[command_elab laitSuite]
def elabLaitSuite : CommandElab := fun stx => do
  let `(command| lait_suite $id:ident where $items:lait_suite_item*) := stx
    | throwUnsupportedSyntax
  let stdlibId := mkIdent `stdlib
  let studentId := mkIdent submissionModule
  let mut decls : Array (TSyntax `lait_decl) := #[
    ← `(lait_decl| #include $stdlibId:ident),
    ← `(lait_decl| #include $studentId:ident)]
  let mut metas : Array TestMeta := #[]
  for item in items do
    match item with
    | `(lait_suite_item| #graded $name:str $opts:lait_test_opt* := $lhs:lait_exp $[=== $rhs]?) =>
        metas := metas.push (← optsToMeta name.getString opts)
        decls := decls.push (← mkTestDecl lhs rhs)
    | `(lait_suite_item| #graded_error $name:str $opts:lait_test_opt* := $e:lait_exp $[~ $msg?]?) =>
        let msg := (msg?.map (·.getString)).getD ""
        metas := metas.push { (← optsToMeta name.getString opts) with raises? := some msg }
        decls := decls.push (← `(lait_decl| #eval $e))
    | `(lait_suite_item| $d:lait_decl) =>
        checkHelperDecl d
        decls := decls.push d
    | _ => throwErrorAt item "unrecognised `lait_suite` item"
  -- Registered before elaborating the block: if the submission does not type
  -- check the block throws, and the rubric is what lets us still report every
  -- test rather than a bare error.
  modifyEnv (suiteExt.modifyState · (·.push (id.getId, metas)))
  try
    elabCommand (← `(command| {lait_decl $id:ident $decls:lait_decl*}))
  catch e =>
    -- A type error anywhere in the submission or the helpers aborts the whole
    -- block (`Lait/Elab.lean:798-812`).  Log it and keep going: the results file
    -- still has to be written, or the driver has nothing to report.
    logException e
  liftCoreM (emitRawIfRequested id.getId)

end LaitAutograder
