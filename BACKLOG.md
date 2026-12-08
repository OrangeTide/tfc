# Backlog

Ideas and research queued for later; not yet scheduled work.

## Releases

- **v0.1.0** tagged (annotated tag `v0.1.0`). First SemVer release; language
  milestone v1. Covers the full v1 language plus the distribution and embedding
  work (baked libraries, the embeddable `tfcengine` unit with output/input
  hooks, reset/shutdown, the run-and-stack host API, and binary session images).

## tinylang research: findings

Reviewed `~/Vibe/tinylang` (a Forth-family seed language: tiny C kernel plus a
self-hosted prelude of macros). It is the inverse of tfc's architecture. Its
kernel has no type system and almost no language; `:`/`;`, control flow,
records, modules, locals, and static type checking are all library code built
by macros over a compile-time IR stack (S) and a compile-time tag stack (T).
tfc is the opposite: every word is hand-written Pascal and values are tagged at
runtime. A wholesale port would be a rewrite, not an enhancement. The ideas
that do fit land most naturally on the metacompiler, which is already the
tinylang-shaped part of tfc (small opcode VM, cross-compile, image, TSEE).

### Adopt

1. **Compile-time stack-effect / balance checking for target words.**
   tinylang's central idea (design sections 4, A.33, A.35, A.36): a separate
   compile-time stack; each word has a known effect; branches and loops must
   leave it balanced across arms and iterations; the definition close verifies
   the body against a declared effect, with no change to the runtime. Our
   target is integer-only, so we want the depth version, not a type lattice:
   every target opcode has a fixed stack delta, so `T:` can declare
   `( n n -- n )`, and TIF/TELSE/TTHEN/TDO/TLOOP/T; verify balance while
   compiling. Today a malformed target word only fails at RUN-TARGET; this
   catches it at compile time, reusing the branch-mark stack we already keep.
   **Done.** A `( in -- out )` comment on a `T:` word turns on a compile-time
   depth model; each opcode carries a fixed `MinIn`/`Delta` in TARGET_PRIMS;
   TIF/TELSE/TTHEN and the loops verify balance; T; checks the body against the
   declaration. Checking is off for undeclared words, so old target code is
   unaffected. Tested positive (linear, branch, else, DO/LOOP, BEGIN/UNTIL) and
   negative (tests/badeffect.fth, rejected with recovery).

2. **A Forth prelude loaded at startup.** tinylang bakes its prelude into the
   binary so the kernel boots into a full language. **Done (mechanism).** The
   PRELUDE array in tfc.pas is amalgamated into the binary and compiled by
   LoadPrelude right after the Pascal primitives, so there is no runtime file
   dependency. It currently defines NIP TUCK 2DROP 2DUP ROT -ROT NEGATE 1+ 1-
   0= 0< 0> <> <= >= ?DUP in Forth, plus CASE/OF/ENDOF/ENDCASE. New convenience
   words go here, not into a new Pascal Op. CASE required new host primitives:
   IMMEDIATE, POSTPONE, and BEGIN/WHILE/REPEAT, and IF/ELSE/THEN now keep their
   compile-time marks on the data stack (so a POSTPONEd mark survives an
   immediate colon word's own return). Still available to move: anything else
   currently hand-written in Pascal that reduces to existing primitives.

3. **Narrow storage vs promoting arithmetic** (their section 4.3) is already
   what our rank-based promotion does (Integer < Double < Real). Validation,
   no work.

### Longer term

- **Quotations.** **Done (host level).** `[: ... ;]` compiles an anonymous
  colon word and leaves its xt, usable with EXECUTE/CATCH and so with
  higher-order words. It works in a definition (compiles a push of the xt) and
  at the top level (pushes the xt now), nests, and may contain control flow
  (the lifted body relocates its own branch targets). A quotation may read a
  local while the defining word's frame is live. Limitation: `I`/`J` do not
  reach an enclosing loop from inside a quotation, because EXECUTE adds a return
  frame and loop indices live on the return stack (same caveat as standard
  Forth quotations).
- **Homoiconic macros** (`{ ... }` with `$` holes; emit vs splice tiers,
  tinylang sections 3.3-3.4). **Dropped for tfc; belongs to tinylang.** It does
  not shrink our Pascal core: it would move ~130 lines of working, already
  effect-checked control-flow builders out of CompileTargetToken while adding a
  larger compile-time metaprogramming subsystem, and it fights the stack-effect
  checker, which is coupled to those builders. tinylang gets simplicity from it
  only because it is self-hosted with a tiny kernel; tfc is a two-language
  cross-compiler with a large host.
  Instead we took the cheaper extensibility path: the target compile primitives
  are exposed as host words, so new target control flow can be hand-assembled
  in host Forth with no Pascal change. T@ ( taddr -- n ) and T! ( n taddr -- )
  read and patch target cells; TOPCODE <name> ( -- opcode ) returns an opcode
  number from the one TARGET_PRIMS table. With the existing THERE / T, / TC, /
  TALLOT / TCREATE / T' these let host code build target words by hand and roll
  branches by emitting ZBRANCH/BRANCH and patching with T!. **Done.** The full
  macro redesign stays out of scope.
  Follow-up also done: TMACRO marks a host word as a target macro, so it runs
  during target compilation and can be used inside a T: definition like the
  built-in TIF/TTHEN. A user can now define new target control flow entirely in
  host Forth (e.g. `: MIF TOPCODE ZBRANCH T, THERE 0 T, ; TMACRO`) with no
  Pascal change. TOPCODE is immediate and State-aware so it works inside a
  definition (compiles the opcode as a literal) as well as at the top level.
  A target macro is refused inside an effect-checked word, since the checker
  cannot model opcodes a macro emits directly.
- **Locals (named arguments).** **Done.** `: W { a b } a b + ;` declares
  locals bound right to left from the data stack, referenced by name, and they
  shadow dictionary words. Implemented with host primitives (ENTER-LOCALS,
  EXIT-LOCALS, PUSH-LOCAL) over a dedicated locals-frame stack that saves the
  caller's base, so nested calls each get their own frame. The frame is torn
  down at `;` and reset on error. Recursion: use RECURSE (see below); it works
  with locals, each call getting its own frame.
- **Records.** **Done.** STRUCT / FIELD / END-STRUCT: each FIELD is an
  `( addr -- addr+offset )` one-cell accessor and END-STRUCT names a size
  constant for ALLOC. Implemented as Pascal defining words (like
  VARIABLE/BUFFER:). Fields are integer cells only. These are the raw-memory
  records; the typed, method-bearing aggregate is the object system below.
- **Objects (dynamic, v1).** **Done.** A lightweight OO model that doubles as
  the runtime substrate for v2. Instances are first-class handles on the stack
  (ftObject) into a value-cell object store, so a field holds any type. Design
  was fixed in an interview: single-receiver dispatch, open/sealed method sets
  (no separate interface types), reference handles with explicit COPY. Surface:
  methods are generic words that dispatch on the top-of-stack receiver, named
  `.selector` by convention; fields generate dispatching getter `.x` and setter
  `.x!`; `OBJECT [EXTENDS parent] ... FIELD ... END-OBJECT` defines a type;
  `M: TYPE .sel ... ;` attaches or overrides a method; `NEW` allocates and runs
  an optional `.init ( args obj -- obj )`; `SEALED` closes a type; `COPY` clones
  an instance (one level deep); `FREE` reclaims it via an object-store free
  list. Single-parent inheritance with prefix layout gives virtual dispatch.
  Aligned to [V2-SPEC.md](V2-SPEC.md); v2 adds static dispatch over the same
  tables.
  Use-after-free and double-free are now caught. Each object-store block carries
  a generation counter (a per-base `ObjSlots` liveness table); a handle packs
  the base in the low 16 bits of its index and the block's generation in the
  high 16 bits. `FREE` bumps the generation and marks the block dead, so any
  surviving handle, including one to a slot later reused by a new object, fails
  validation instead of silently reading or corrupting unrelated state. Field
  get/set, method dispatch, `COPY`, and `FREE` all validate first, and field
  access is bounds-checked against the block size. The one residual hole is
  generation wraparound after 65536 frees of the exact same base slot, which is
  not guarded.
  Recursive deep copy is now provided as `DEEP-COPY`, separate from the shallow
  `COPY`: it clones object-typed fields recursively with a visited map keyed by
  source base, so shared substructure stays shared and cycles terminate. `=` now
  compares two objects by identity (same instance and generation). Still
  deferred: field type annotations (fields are dynamically typed in v1).
- **Modules.** Essentially already provided by the existing vocabulary words
  (VOCABULARY / ALSO / ONLY / DEFINITIONS / ORDER). Like item #3, this is
  validation rather than new work unless we want module-scoped imports beyond
  what the search order already gives.
- **Recursion (RECURSE).** **Done.** An immediate RECURSE compiles a call to
  the word being defined. The word's PWord is created (unlinked) on first
  RECURSE and reused at `;`, so a name in the body still resolves to any earlier
  definition (standard Forth redefinition semantics). Works with locals.
- **CREATE/DOES>** (not a tinylang item, but the general enabler). Would let
  records and other defining words move into the prelude instead of Pascal.
  Intricate in a direct-threaded engine; worth it only if we want several more
  defining words.

## Classic Forth words tfc is missing

A review of how ordinary ANS/traditional Forth programs are written turned up a
set of standard words that tfc does not provide. None are exotic; they are the
everyday vocabulary a Forth programmer expects. Ranked by value to tfc as a
calculator.

1. **Number bases and formatted output.** **Done.**
   `BASE` is a heap variable (radix 2 to 36, decimal at startup); `DECIMAL`,
   `HEX`, `BINARY`, and `OCTAL` are prelude words that store into it. The base
   drives `.`, `.S`, `>STR`, `>INT`, and integer literal parsing (`IntToBase` /
   `TryParseIntInBase`), and applies to Integer and Double. `>INT` on a string
   parses in the current base, so `HEX "FF" >INT` is 255 and `>STR` / `>INT`
   round-trip (it still narrows to a 32-bit Integer). Real printing and `>REAL`
   stay decimal, matching standard Forth (float conversion ignores the base);
   the hex dumps are always hex. Added `.R ( n width -- )` and
   `U.R ( u width -- )`, right-justified in the current base. Covered by the
   base-* torture tests. Pictured numeric output is now implemented too:
   `<# # #S HOLD SIGN #>` build a string right to left in the current base, and
   `#>` yields a first-class string (not the standard address/length pair) since
   tfc strings are values. Covered by the pic-* torture tests. Everyday
   arithmetic helpers `ABS MIN MAX 2* 2/` were added to the prelude at the same
   time. Number prefixes are now implemented:
   `#` decimal, `$` hex, `%` binary (Forth 2012), with a sign allowed before or
   after the prefix, in both literals and `>INT`. The integer reader no longer
   delegates to FPC's parser, so its non-standard `&`/`0x` forms are gone.

2. **CONSTANT, VALUE, TO.** **Done.** `CONSTANT` and `VALUE` store a captured
   value (any type) in a `New(PForthValue)` cell and push a clone of it at
   runtime, via distinct runtime procs so `TO` can tell a `VALUE` from a
   `CONSTANT`. `TO` is immediate: it stores now at the top level, and inside a
   definition compiles a deferred store (the `(TO)` primitive plus the target
   cell), so `: BUMP N 1 + TO N ;` works. `TO` on a non-`VALUE` is rejected.
   Covered by the const/value-* torture tests.

3. **Memory and utility primitives: `+!`, `FILL`, `MOVE` / `CMOVE`, `CELLS`,
   `CELL+`.** **Done.** `+! ( n addr -- )` and `CELLS ( n -- n*4 )` are prelude
   words; `CELL+ ( addr -- addr+4 )`, `FILL ( addr n byte -- )`,
   `MOVE ( src dst n -- )` (overlap-safe), and `CMOVE` (low to high) are Pascal
   over the byte heap, taking a data address or an integer base. `+` and `-` now
   do byte address arithmetic: address plus or minus an integer is an address,
   and address minus address is the byte distance. Covered by the
   +!/cells/cell-plus/fill/move/cmove and addr-plus/diff/minus torture tests.

4. **DEFER / IS (vectored execution).** **Done.** `DEFER NAME` creates a word
   whose cell holds an xt (an `ftCodeAddr`, nil until set); its runtime pushes
   that xt and runs `EXECUTE`. `IS NAME ( xt -- )` stores the xt, and like `TO`
   it is immediate: it stores now at the top level and compiles a deferred store
   (reusing the `(TO)` primitive) inside a definition, so a word can install a
   handler from an xt on the stack. Running an unset deferred word raises, and
   `IS` on a non-`DEFER` is rejected. A deferred word compiled into a definition
   is late-bound. Covered by the defer-* torture tests and the `tests/defer.fth`
   negative fixture. Note: there is still no `[']`, so compiling a fixed target
   into a definition uses a quotation (`[: ;]`) or a run-time xt; a host `[']`
   would be a small, separate addition.

5. **CREATE / DOES>.** **Done.** `CREATE <name>` makes a word whose cell holds
   a `TCreateData` (data-field address plus an optional DOES> code pointer); its
   runtime pushes the data address. `,` and `C,` append a cell or a byte to the
   data space. `DOES>` runs at the defining word's runtime: it stores the code
   that follows it (the `IP` just past `DOES>` in the thread) into the most
   recent CREATE word, switches that word's runtime to push-address-then-run,
   and `EXIT`s the defining word. The created word's runtime pushes its data
   address and jumps to the stored code, returning to its caller at the trailing
   `EXIT`, mirroring the engine's docol. Verified with CONSTANT, an indexed
   ARRAY, and a comma-built table; covered by the create-buf / does-const /
   does-array / comma-table torture tests. Existing Pascal defining words
   (VARIABLE, BUFFER:, STRUCT/FIELD, CONSTANT, VALUE) are left as they are; this
   adds the general mechanism rather than rewriting them.

### Command-line handling

**Done.** Implemented as designed below: positional file arguments (run in
order, then exit), `-e`/`--eval` (repeatable), `-i`/`--interactive`,
`-q`/`--quiet`, `-V`/`--version`, `-h`/`--help`, `--`, and `-` for standard
input. With no file or `-e`, tfc runs the REPL at a terminal and a clean script
(no banner or prompts) when input is piped. Interactive detection uses `IsATTY`
(unit `termio`) on Unix and `GetFileType`/`GetStdHandle` on Windows. Exit status
is 1 on a missing file or an evaluated error, 2 on a bad option. The EOF spin is
fixed. An unknown word now raises `EUnknownWord`: a script aborts on a typo with
status 1, while an interactive session and ordinary (caught) errors still
recover and continue. A file argument and a piped standard input run through the
same per-line path, so they behave identically; the `INCLUDE` word stays strict
and stops on any error.

Original state and design follow.

tfc had no argument handling at all. It never read `ParamStr`/`ParamCount`; it
always printed the banner and always ran the interactive REPL, reading lines
from standard input. Two consequences:

- The documented `./tfc < file.fth` only works if the file ends in `BYE`. The
  REPL loop has no end-of-input guard, so at EOF `ReadLn` returns empty lines
  forever and the process spins, printing `ok>` endlessly (confirmed: a piped
  script without `BYE` hangs). This is really a bug, and the fix belongs with
  the CLI work.
- The banner and `ok>` / `compiling>` prompts are printed even when input is
  piped, polluting script output.

Proposed design, kept to Forth and Unix convention and deliberately small:

- **Positional file arguments.** `./tfc a.fth b.fth` loads each file in order
  through the existing `INCLUDE` path, then exits. This replaces the `< file`
  idiom and sidesteps the EOF loop. A lone `-` means "read standard input here".
- **`-e "words"` (`--eval`), repeatable.** Evaluate a string of Forth, in order
  with any file arguments. Good for one-liners and for scripting tfc from a
  shell.
- **`-i` (`--interactive`).** After loading files and evals, drop into the REPL
  instead of exiting (like `python -i`). Without it, a run that was given files
  or `-e` exits when they finish.
- **`-q` (`--quiet`).** Suppress the startup banner.
- **`--version`, `--help`.** Print and exit.
- **`--`** ends option parsing; everything after is a filename.
- **Default behavior with no file or `-e` arguments:** if standard input is an
  interactive terminal, run the REPL as today; if standard input is redirected
  (a pipe or file), read it as a script to EOF, suppress the banner and prompts,
  and exit cleanly. This is the EOF-loop fix.

Implementation notes (Free Pascal):

- Arguments: `ParamCount` / `ParamStr(i)`, parsed in a small loop before the
  main entry; files and evals go through the same `ProcessLine` path the REPL
  uses.
- EOF: guard the input loop with `Eof(Input)` (or test the `ReadLn` result) and
  break, so redirected input terminates.
- Interactive detection is the one portability wrinkle. FPC exposes `IsATTY` on
  Unix (unit `termio`), while Windows needs `GetFileType` / `IsConsole`. Confirm
  the exact cross-platform shim before relying on it; if it proves fiddly, fall
  back to making script-vs-interactive explicit through the flags above (treat
  non-interactive as the default whenever files or `-e` are present, and gate
  banner/prompt on `-q` plus an `-i` opt-in) rather than auto-detecting.

Scope guard: no config files, no environment-variable parsing, no long option
bundling beyond the above. A calculator wants a clear script mode, a clean REPL
mode, and a way to pass a file or a snippet.

## Static typing (tfc v2)

Investigated whether tfc's stack could be typed at compile time. The existing
compile-time stack model (the target metacompiler's TCStack) is arity and
depth, not type, and it is target-only and integer-only. The host `:` compiler
has no compile-time stack model at all. So compile-time type based dispatch,
and static type checking generally, do not exist today in any form.

Conclusion: static typing is not a v1 feature. It is a language redefinition,
because the proven design (row-polymorphic stack effects, as in Cat, Kitten,
and Factor's checker) requires parametric signatures for the shuffle words,
overload resolution for arithmetic, and branch and loop type unification, and
several current v1 words (?DUP, runtime-index PICK/ROLL, CATCH/THROW) cannot be
given a single static effect.

Decision: v1 stays dynamic and unchanged. Static typing is designed as a
separate language, tfc v2, specified in [V2-SPEC.md](V2-SPEC.md). The research
path that started from the tinylang review is closed; its actionable v1 results
are the Adopt and Longer term items above.

Status: the v2 type system is built and runs through the engine gate. The
standalone checker `tfctypes.pas` (stack-effect unifier, colon inference and
annotations, typed control flow, quotations and `EXECUTE`, numeric overloading
and conversions, records and objects, and `RECOVER` error handling) is driven by
`tctest.pas`. The engine is forked: `tfcengine1.pas` and `tfc1.pas` are the
frozen v1 snapshot (the v1 torture suite runs against `tfc1`), and the live
`tfcengine.pas` is v2. It embeds the checker and gates user input a definition or
phrase at a time, rejecting a type error before compiling or running it.
`tests/torture2.fth` and `run2.sh` test the gate. Work since the first cut adds
object subtyping, override conformance, generic `Vector` containers, quotation
types in annotations, the `ABORT`/`?ABORT`/`TYPE` words, an alias-safe loop
index, and an incremental re-check that keeps the gate linear over a session. The
V2-SPEC Progress section tracks each step and the refinements still deferred.

### Skip

- Their conservative GC'd region (A.34, ~169 lines of C) exists mainly for
  aggregate-return. We have a free-list allocator and no aggregate-returning
  words, so it is not needed.
- The tiny-kernel purity itself does not transfer; tfc is a maximalist
  interpreter by construction.

## Research tinylang prelude system (original note)

Research `~/Vibe/tinylang` for advanced concepts that suit our stack-machine
and metacompiler design. Superseded by the findings above.

## Distribution and embedding

Three related goals around shipping and reusing tfc. The first is done; the
other two are roadmap. All three sit on one idea: an engine with a small
"load source / evaluate / save-image / load-image" surface, with the CLI, a
baked library, and any embedder as consumers on top.

### 1. Ship a custom tfc with a library of words

**Done.** A Forth source file can be baked into the binary at build time with
`make tfc LIB=yourlib.fth`. The makefile amalgamates the file into a generated
`userlib.inc` (one `ProcessLine` call per line, single quotes doubled for
Pascal), which `LoadUserLib` in `tfc.pas` compiles at startup right after the
prelude. `userlib.inc` is gitignored; with no `LIB` the build writes an empty
stub, so a fresh checkout builds a vanilla tfc with nothing generated committed.
This reuses the existing prelude amalgamation idea rather than adding a Forth
word. A `SAVE`/`LOAD` word pair was considered and rejected: `LOAD` is the
classic Forth block word, and the source a user would bake is already just a
`.fth` file. Line length is capped at 255 characters (the `ProcessLine`
ShortString limit, same as the prelude).

### 2. True binary image (SAVE-IMAGE / LOAD-IMAGE)

**Done (core cut).** `SAVE-IMAGE ( "filename" | str -- )` serializes the user
delta (every definition added since InitEngine, plus the byte heap that backs
it) to a binary file, and `LOAD-IMAGE` restores it. The Pascal API is
`SaveImage` / `LoadImage`. `LOAD-IMAGE` first calls `ResetEngine`, then rebuilds
the saved definitions on the pristine base, so an image loads into a freshly
booted engine of the same build.

The dictionary is full of raw Pascal pointers valid only within one running
binary, so nothing is dumped verbatim: a word's code is saved by a build-stable
kind tag, a reference to a base word by name (re-resolved at load against the
pristine base chain only, so a user word that shadows a base name cannot capture
the reference), a reference to another user word by index, and a threaded colon
body cell by cell. Bodies became self-describing by adding a `BodyLen` field to
`TWord`, set where each body is built; without it a walker cannot find the true
end (an explicit `EXIT` also compiles the terminator). Inline operands are
handled per op: `(LIT)` value, `(TO)` value-cell alias (restored by naming the
owning VALUE or DEFER word), `(BRANCH)`/`(0BRANCH)`/`(LOOP)` body-relative
target, `(ENTER-LOCALS)`/`(PUSH-LOCAL)` integer, `(RUN-IMM)`/`(COMP-WORD)` word
reference. A base-dictionary fingerprint build-locks the image; a mismatched,
truncated, or non-image file is rejected, and the header is validated before any
reset so a bad file leaves the live engine untouched.

Covered: colon definitions (literals, strings, branches, loops, nested calls,
locals, RECURSE, POSTPONE), CONSTANT, VALUE, DEFER, VARIABLE, BUFFER:, and plain
CREATE data; plus the byte heap. The portable `ftDataAddr` values ride along in
the heap copy.

Refused at save time, cleanly and before any file is written, rather than
producing a corrupt image: quotations and execution-token literals (an
`ftCodeAddr` in a `(LIT)` or a value cell), `CREATE ... DOES>` (an interior
cross-body pointer), the object system (type descriptors, selectors, methods),
and user vocabularies. These are the follow-on coverage if a true full-state
image is wanted later. Free-list (`ALLOC`) memory is also outside the image; the
bump heap is what gets copied.

The existing `SAVE-TARGET` file image (flat opcodes, no pointers) was the model
for the file layout.

### 3. Embeddable engine unit and API

Make the Forth engine usable inside a larger Pascal program (a text editor,
game, or web server), not only as a standalone CLI.

**Increment 1 done (unit extraction).** The engine is now the `tfcengine` unit
(`tfcengine.pas`): dictionary, stacks, heap, object store, prelude, metacompiler,
and the line interpreter. `tfc.pas` is a thin `program` that embeds it, owning
argument parsing, terminal detection, the banner, and the exit status. The unit
exposes `InitEngine`, `RunProtected ( -- TRunResult)`, `RunScriptStream`, and
`RunScriptFile`. `Halt` is gone from the engine (a fatal prelude or baked-library
error raises, and the host maps it to an exit status); all six `Halt` calls live
in the CLI.

**Increment 2 done (output capture).** All engine console output is routed
through `EngineOut`, a text device whose handler forwards each chunk to the
`TfcOnOutput` hook when a host sets one, or to standard output otherwise. A host
captures everything the engine prints by assigning `TfcOnOutput`. A text device
(rather than a callback at every call site) preserves the field-width formatting
the inspection words use and kept the rewrite mechanical. Writes to explicit
files (SAVE-BUF, block-editor save) stay on their own handles. Verified by the
full suite (exact output unchanged) and a capture demo.

**Increment 3 done (input indirection).** Interactive input now goes through
`EngineReadLn`, which calls the `TfcOnInput` hook when a host set one (returning
False to end input) and otherwise reads standard input. The REPL loop uses it
when run with prompts, and both block editors use it, so a host can drive the
interactive loop line by line with no stream. File reads (INCLUDE, block-file
load) and piped/file script runs still read their own `Text` and ignore the
hook, so script and `make check` behavior is unchanged. Verified by the suite
and a demo that drives the REPL entirely through the input and output hooks.

**Increment 4 done (reset/shutdown).** `ResetEngine` returns the engine to its
pristine post-`InitEngine` state: it clears the stacks and compile state, resets
the byte heap, object store, number base, and metacompiler target, and drops
every user definition (words, vocabularies, variables, object types) back to a
baseline captured at the end of `InitEngine`. The built-in and prelude vocabulary
and any baked-in library stay. `ShutdownEngine` is the teardown alias. Dropped
dictionary words and their bodies and value cells (including held strings) are
freed; a small bounded residual (method bodies, user vocabulary lists, CREATE
data, object-store strings) is not individually reclaimed, by design. Verified
by the suite, a reset demo (user defs gone, base engine intact, redefine works),
and a 5000-cycle define/reset stress run with no leak-driven failure or
corruption.

**Increment 5 done (richer stack and execution API).** A host can now run a word
by name and exchange values with the engine directly, without going through a
line of source. `ExecuteWord ( name -- found )` finds a word and runs it through
the engine (so EXECUTE and CATCH behave as at the top level), returning False for
an unknown name and raising on a runtime error. `TfcPushInt`, `TfcPushReal`, and
`TfcPushString` push a value; `TfcPopInt`, `TfcPopReal`, and `TfcPopString` pop
one (the real and string pops convert, the int pop narrows a double cell).
`TfcStackDepth`, `TfcTopKind` (a `TTfcValueKind`), and `TfcClearStack` let a host
inspect and drain the stack. Verified by the suite and a demo (call a built-in
and a user word by name, round-trip integers, reals, and a string).

**Increment 6 done (image API).** `SaveImage` and `LoadImage` are exposed on the
unit (goal 2 above), so a host can snapshot and restore a session's user state,
not only run it. `LoadImage` resets the engine and rebuilds on the pristine base.

**Increment 7 done (source API).** `Eval ( source -- result )` runs a multi-line
source string with errors contained (one `RunProtected` per line, stopping at the
first error), and `LoadSource` loads a block raising on the first error with its
line number after resetting to a clean state. Both take an `AnsiString`, so a
source is not capped at the 255-char `ShortString` line limit (individual lines
still are). These are the ergonomic names the earlier increments anticipated over
`ProcessLine`.

Remaining work:
- Extend image coverage to the currently refused constructs (quotations and xt
  literals, DOES>, the object system, user vocabularies) if a full live-state
  image is wanted.
