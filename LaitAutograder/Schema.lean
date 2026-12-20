import Lean

/-!
Data types shared between the two halves of the autograder.

This module deliberately does **not** import `Lait`.  Importing Lait registers
`Int`, `Bool`, `String` and `Unit` as reserved parser tokens (they are `lait_ty`
syntax, see `Lait/Elab.lean:63-76`), which forces every mention of those Lean
types to be written `_root_.String` and so on.  Keeping the schema and the driver
free of that import keeps them readable; only `LaitAutograder.Runtime`, which has
to speak Lait, pays the cost.
-/

open Lean

namespace LaitAutograder

/-- Gradescope's per-test visibility levels. -/
inductive Visibility where
  /-- Always shown to the student. -/
  | visible
  /-- Shown once the due date has passed. -/
  | afterDueDate
  /-- Shown once grades are published. -/
  | afterPublished
  /-- Never shown to the student; staff only. -/
  | hidden
  deriving Inhabited, BEq, Repr

def Visibility.toGradescope : Visibility → String
  | .visible        => "visible"
  | .afterDueDate   => "after_due_date"
  | .afterPublished => "after_published"
  | .hidden         => "hidden"

def Visibility.ofString? : String → Option Visibility
  | "visible"         => some .visible
  | "after_due_date"  => some .afterDueDate
  | "after_published" => some .afterPublished
  | "hidden"          => some .hidden
  | _                 => none

instance : ToJson Visibility := ⟨fun v => toJson v.toGradescope⟩

instance : FromJson Visibility := ⟨fun j => do
  let s ← j.getStr?
  match Visibility.ofString? s with
  | some v => pure v
  | none   => throw s!"unknown visibility {s}"⟩

/-- Everything the instructor declares about one test, independent of any
submission.  The array of these for an assignment is its *rubric*, which is
cached at image-build time so that a submission which fails to compile can still
be reported against the full list of problems. -/
structure TestMeta where
  name : String
  points : Float
  visibility : Visibility := .visible
  /-- Set for a `#graded_error` test: the test passes only if evaluation raises an
  error whose message contains this string (any error, if it is empty). -/
  raises? : Option String := none
  deriving ToJson, FromJson, Inhabited

/-- The outcome of running one test against a submission. -/
structure RawTest where
  info : TestMeta
  passed : Bool
  /-- Pretty-printed value the submission produced (`=== ` tests only). -/
  actual? : Option String := none
  /-- Pretty-printed value the test expected (`=== ` tests only). -/
  expected? : Option String := none
  /-- Set when evaluation raised instead of producing a verdict: an unimplemented
  `...` hole, a step-limit overrun, a failed match, and so on. -/
  error? : Option String := none
  deriving ToJson, FromJson, Inhabited

/-- What `LaitAutograder.Runtime.emitRaw` writes, and what the driver reads back. -/
structure RawResults where
  assignment : String
  tests : Array RawTest
  /-- Set when the suite could not be run at all -- the submission failed to type
  check, so the whole `{lait_decl ...}` block was abandoned.  Every test is then
  reported as failed and this message becomes the submission-level output. -/
  compileError? : Option String := none
  deriving ToJson, FromJson, Inhabited

end LaitAutograder
