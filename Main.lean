import LaitAutograder

/-!
The autograder driver.

Runs outside Lean's elaborator: it prepares the grading file, runs `lean` on it
as a subprocess, and turns the result into Gradescope's `results.json`.  It never
imports `Lait`, so it is unaffected by a broken submission -- whatever the
subprocess does, this process still writes a results file.
-/

open Lean LaitAutograder

/-! ## Configuration -/

structure Config where
  /-- Directory holding one subdirectory per assignment.  Assignments live with the
  course, not in this repository; `make_autograder.sh` copies the chosen one into
  the image at the default location, `Assignments`. -/
  assignments_dir : Option String := none
  /-- Which `<assignments_dir>/<name>/Autograder.lean` to grade against. -/
  assignment : String := "Hw1"
  /-- Which file to grade when the upload contains several `.lean` files. -/
  submission_file : Option String := none
  /-- Wall-clock limit for the grading subprocess. -/
  timeout_seconds : Nat := 300
  deriving FromJson, Inhabited

def Config.assignmentsDir (cfg : Config) : System.FilePath :=
  cfg.assignments_dir.getD "Assignments"

def submissionDir : System.FilePath := "/autograder/submission"
def resultsPath   : System.FilePath := "/autograder/results/results.json"
def runPath       : System.FilePath := "Grading/Run.lean"
def rawPath       : System.FilePath := "Grading/raw.json"
def rubricPath    : System.FilePath := "Grading/rubric.json"

def markerLine := "--#SUBMISSION#"

/-- `String.trim` now yields a `String.Slice`; the driver wants plain `String`s. -/
def trimStr (s : String) : String := s.trimAscii.toString

def readConfig : IO Config := do
  let p : System.FilePath := "config.json"
  if !(← p.pathExists) then return {}
  match Json.parse (← IO.FS.readFile p) >>= fromJson? with
  | .ok c => return c
  | .error e => throw <| IO.userError s!"could not read config.json: {e}"

/-! ## Reading the submission -/

/-- Everything before `#lait` in a submission is ordinary Lean, and Lean runs
arbitrary `IO` at elaboration time -- a submission could rewrite `results.json`
outright.  After `#lait` the command parser is replaced by Lait's
(`Lait/Elab.lean:895-905`) and only Lait parses, which has no I/O and a hard step
limit.  So the header is the boundary that has to be policed: nothing may precede
`#lait` except `import Lait`, blank lines and comments. -/
structure Submission where
  /-- Lines after the `#lait` line. -/
  body : Array String
  /-- Number of lines dropped, so error positions can be mapped back. -/
  headerLines : Nat

/-- Remove comments from one line, given the block-comment depth on entry.
Returns the code outside comments and the depth on exit. -/
private def stripComments (line : String) (depth : Nat) : String × Nat := Id.run do
  let cs := line.toList
  let mut out : String := ""
  let mut d := depth
  let mut i := 0
  let arr := cs.toArray
  while i < arr.size do
    let c := arr[i]!
    let c2 := if i + 1 < arr.size then some arr[i + 1]! else none
    if c == '/' && c2 == some '-' then
      d := d + 1; i := i + 2
    else if c == '-' && c2 == some '/' && d > 0 then
      d := d - 1; i := i + 2
    else if d == 0 && c == '-' && c2 == some '-' then
      i := arr.size          -- line comment: ignore the rest of the line
    else
      if d == 0 then out := out.push c
      i := i + 1
  return (out, d)

def parseSubmission (text : String) : Except String Submission := do
  let lines := (text.replace "\r\n" "\n").splitOn "\n" |>.toArray
  let mut depth := 0
  for i in [0 : lines.size] do
    let (code, depth') := stripComments lines[i]! depth
    let trimmed := trimStr code
    if depth == 0 && trimmed == "#lait" then
      return { body := lines.extract (i + 1) lines.size, headerLines := i + 1 }
    if !trimmed.isEmpty && trimmed != "import Lait" then
      throw s!"line {i + 1} of your submission is `{trimmed}`.\n\n\
        A Lait file must begin with `import Lait` and `#lait`, and nothing else may \
        come before the `#lait` line. If you have Lean code above it, remove it and \
        resubmit."
    depth := depth'
  throw "your submission has no `#lait` line.\n\n\
    Every Lait file must start with `import Lait` on the first line and `#lait` on \
    the second."

/-- Every `.lean` file under `d`, recursively.  Gradescope hands over a directory,
which may be a single dropped file or a whole extracted repository. -/
partial def gatherLeanFiles (d : System.FilePath) : IO (Array System.FilePath) := do
  let mut acc := #[]
  for entry in ← d.readDir do
    if ← entry.path.isDir then
      acc := acc ++ (← gatherLeanFiles entry.path)
    else if entry.path.extension == some "lean" then
      acc := acc.push entry.path
  return acc

/-- Pick the file to grade out of an upload. -/
def findSubmission (cfg : Config) (dir : System.FilePath) : IO System.FilePath := do
  let files ← gatherLeanFiles dir
  match cfg.submission_file with
  | some want =>
    match files.find? (·.fileName == some want) with
    | some f => return f
    | none =>
      throw <| IO.userError s!"your submission does not contain a file named {want}."
  | none =>
    match files.size with
    | 0 =>
      throw <| IO.userError
        "your submission does not contain a .lean file. Upload the single .lean file \
         holding your solutions."
    | 1 => return files[0]!
    | _ =>
      throw <| IO.userError
        s!"your submission contains {files.size} .lean files, so the autograder does \
           not know which one to grade. Upload exactly one file."

/-! ## Running the grading file -/

/-- Rewrite `Run.lean:<line>:<col>` positions in Lean's output into positions in
the student's own file.

The submission occupies a known stretch of the generated file, so lines inside it
map back exactly.  Diagnostics outside that stretch are autograder internals --
typically the downstream `unknown lait module `Student`` -- and are dropped
whenever there is at least one diagnostic about the submission itself, since they
only distract.  If *every* diagnostic is internal the assignment is broken rather
than the submission, so they are kept and become the report. -/
def remapDiagnostics (out : String) (markerAt bodyLen headerLines : Nat) : String := Id.run do
  let mut submission : Array String := #[]
  let mut internal : Array String := #[]
  for line in out.splitOn "\n" do
    match line.splitOn "Run.lean:" with
    | [_, rest] =>
      match rest.splitOn ":" with
      | lineNo :: colNo :: msg =>
        let body := String.intercalate ":" msg
        match lineNo.toNat? with
        | some g =>
          if g ≥ markerAt && g < markerAt + bodyLen then
            submission := submission.push
              s!"line {g - markerAt + headerLines + 1}, column {colNo}:{body}"
          else
            internal := internal.push s!"(autograder):{body}"
        | none => submission := submission.push line
      | _ => submission := submission.push line
    | _ =>
      -- Not a positioned diagnostic (a continuation line, or lake noise).
      unless line.isEmpty do submission := submission.push line
  return String.intercalate "\n" (if submission.isEmpty then internal.toList else submission.toList)

/-- `timeout` from coreutils, or its Homebrew name, if either is on PATH. -/
def findTimeout : IO (Option String) := do
  for c in ["timeout", "gtimeout"] do
    let out ← IO.Process.output { cmd := "sh", args := #["-c", s!"command -v {c}"] }
    if out.exitCode == 0 then return some c
  return none

structure RunOutcome where
  exitCode : UInt32
  output : String
  timedOut : Bool

/-- Splice `body` into the assignment template and run `lean` over the result. -/
def runGrader (cfg : Config) (body : Array String) : IO (RunOutcome × Nat × Nat) := do
  let tplPath : System.FilePath := cfg.assignmentsDir / cfg.assignment / "Autograder.lean"
  unless ← tplPath.pathExists do
    throw <| IO.userError
      s!"the autograder has no assignment named {cfg.assignment} (expected {tplPath})"
  let tpl := (← IO.FS.readFile tplPath).splitOn "\n" |>.toArray
  let some markerIdx := tpl.findIdx? (trimStr · == markerLine)
    | throw <| IO.userError s!"{tplPath} has no `{markerLine}` marker line"
  let generated := tpl.extract 0 markerIdx ++ body ++ tpl.extract (markerIdx + 1) tpl.size
  IO.FS.createDirAll "Grading"
  IO.FS.writeFile runPath (String.intercalate "\n" generated.toList)
  if ← rawPath.pathExists then IO.FS.removeFile rawPath
  let leanArgs := #["env", "lean", runPath.toString]
  let (cmd, args) := match ← findTimeout with
    | some t => (t, #["-k", "5", toString cfg.timeout_seconds, "lake"] ++ leanArgs)
    | none   => ("lake", leanArgs)
  let child ← IO.Process.output
    { cmd, args, env := #[("LAIT_AG_RAW", some rawPath.toString)] }
  let outcome : RunOutcome :=
    { exitCode := child.exitCode
      output := trimStr (child.stdout ++ child.stderr)
      timedOut := child.exitCode == 124 }
  -- `markerIdx` is 0-based; Lean reports 1-based lines.
  return (outcome, markerIdx + 1, body.size)

/-! ## Assembling results -/

def readRubric : IO (Array TestMeta) := do
  if !(← rubricPath.pathExists) then return #[]
  match Json.parse (← IO.FS.readFile rubricPath) >>= fromJson? with
  | .ok r => return r
  | .error _ => return #[]

/-- Cap the instructor-facing text pasted into student output. -/
private def truncate (s : String) (n : Nat := 4000) : String :=
  if s.length ≤ n then s else (s.take n).toString ++ "\n… (output truncated)"

def gradeSubmission (cfg : Config) (text : String) : IO GradescopeResults := do
  match parseSubmission text with
  | .error e => return renderFailure (← readRubric) s!"Your submission was not graded: {e}"
  | .ok sub =>
    let (outcome, markerAt, bodyLen) ← runGrader cfg sub.body
    let diagnostics := truncate (remapDiagnostics outcome.output markerAt bodyLen sub.headerLines)
    if ← rawPath.pathExists then
      match Json.parse (← IO.FS.readFile rawPath) >>= fromJson? with
      | .ok (raw : RawResults) =>
        -- Lait reports failing `#test`s and erroring `#eval`s in the submission as
        -- errors, so a nonzero exit is normal and is not itself a verdict.
        return render raw (if raw.compileError?.isSome then diagnostics else "")
      | .error e =>
        return renderFailure (← readRubric)
          "The autograder could not read its own results file. Please tell your instructor."
          s!"{e}\n\n{diagnostics}"
    else if outcome.timedOut then
      return renderFailure (← readRubric)
        s!"Grading timed out after {cfg.timeout_seconds} seconds. This usually means a \
           definition that does not terminate."
        diagnostics
    else
      return renderFailure (← readRubric)
        "Your submission could not be compiled, so no tests could be run."
        diagnostics

/-! ## Entry points -/

def readSolution (cfg : Config) : IO String := do
  let p : System.FilePath := cfg.assignmentsDir / cfg.assignment / "Solution.lean"
  unless ← p.pathExists do
    throw <| IO.userError s!"no reference solution at {p}"
  IO.FS.readFile p

/-- Grade the reference solution, require full marks, and cache the rubric.

Run at image-build time, so a broken assignment fails the build rather than every
student's submission; the cached rubric is what lets a submission that does not
compile still be reported against the full list of problems. -/
def runCheck (cfg : Config) : IO UInt32 := do
  let res ← gradeSubmission cfg (← readSolution cfg)
  let scored := res.tests.foldl (· + ·.score) 0.0
  let total := res.tests.foldl (· + ·.max_score) 0.0
  IO.println s!"reference solution for {cfg.assignment}: {scored} / {total}"
  if scored != total || res.tests.isEmpty then
    for t in res.tests do
      if t.score != t.max_score then IO.println s!"  FAILED: {t.name}\n    {t.output}"
    IO.eprintln s!"the reference solution does not pass its own suite"
    return 1
  -- The rubric comes from the run we just did, so it cannot drift from the suite.
  match Json.parse (← IO.FS.readFile rawPath) >>= fromJson? with
  | .ok (raw : RawResults) =>
    IO.FS.writeFile rubricPath (toJson (raw.tests.map (·.info))).pretty
    IO.println s!"wrote {rubricPath}"
    return 0
  | .error e =>
    IO.eprintln s!"could not cache the rubric: {e}"
    return 1

def runGradescope (cfg : Config) : IO UInt32 := do
  IO.FS.createDirAll (resultsPath.parent.getD ".")
  let res ←
    try
      let file ← findSubmission cfg submissionDir
      gradeSubmission cfg (← IO.FS.readFile file)
    catch e =>
      pure <| renderFailure (← readRubric) s!"Your submission was not graded: {e}"
  IO.FS.writeFile resultsPath res.render
  return 0

def runLocal (cfg : Config) (file : System.FilePath) : IO UInt32 := do
  let res ← gradeSubmission cfg (← IO.FS.readFile file)
  for t in res.tests do
    IO.println s!"[{if t.score == t.max_score then "PASS" else "FAIL"}] \
      {t.name} ({t.score}/{t.max_score})"
    unless t.output == "Passed." do
      IO.println s!"        {t.output.replace "\n" "\n        "}"
  IO.println ""
  IO.println res.output
  IO.FS.writeFile "Grading/results.json" res.render
  return 0

def usage : String := String.intercalate "\n" [
  "lait-autograder — Gradescope autograder for Lait",
  "",
  "  lait-autograder                      grade /autograder/submission (Gradescope mode)",
  "  lait-autograder --local <file.lean>  grade one file and print the result",
  "  lait-autograder --check              grade the reference solution and cache the rubric",
  "",
  "Options:",
  "  --assignment <name>                  override config.json's assignment",
  "  --assignments-dir <dir>              override config.json's assignments_dir (default Assignments)"]

def main (argv : List String) : IO UInt32 := do
  let mut cfg ← readConfig
  let mut mode := "gradescope"
  let mut localFile : Option String := none
  let mut rest := argv
  while !rest.isEmpty do
    match rest with
    | "--assignment" :: a :: tl => cfg := { cfg with assignment := a }; rest := tl
    | "--assignments-dir" :: d :: tl => cfg := { cfg with assignments_dir := some d }; rest := tl
    | "--check" :: tl => mode := "check"; rest := tl
    | "--local" :: f :: tl => mode := "local"; localFile := some f; rest := tl
    | "--help" :: _ | "-h" :: _ => IO.println usage; return 0
    | a :: _ => IO.eprintln s!"unrecognised argument {a}\n\n{usage}"; return 2
    | [] => rest := []
  match mode, localFile with
  | "check", _ => runCheck cfg
  | "local", some f => runLocal cfg f
  | "local", none => IO.eprintln "--local needs a file"; return 2
  | _, _ => runGradescope cfg
