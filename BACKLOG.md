# Backlog

Open work, plus a compact record of what shipped and the ideas behind it. The
detail for finished work lives in the code, the commit history, `tfc.md`, and
`V2-SPEC.md`; this file keeps one entry each so the shape of the project stays
visible without re-reading all of it.

## Releases

- **v0.1.0**, tagged (annotated tag `v0.1.0`). First SemVer release, language
  milestone v1: the full v1 language plus distribution and embedding (baked
  libraries, the embeddable `tfcengine` unit, reset/shutdown, the host API, and
  binary session images).
- **v0.2.0**, `VERSION` bumped, tag pending. Language milestone v2: the static
  type system and everything in the V2-SPEC Progress section. v2 is gated behind
  the `TFC_LANG` fork; v1 stays frozen as `tfc1`.

## Open

- **Extend image coverage.** `SAVE-IMAGE`/`LOAD-IMAGE` refuse four constructs
  today and say so before writing anything: quotations and execution-token
  literals, `CREATE ... DOES>`, the object system, and user vocabularies. The
  core user-delta image (colon words, CONSTANT, VALUE, DEFER, VARIABLE, BUFFER:,
  plain CREATE data, and the byte heap) works. Finish these only if a full
  live-state image is wanted.
- **A host `[']`.** Compiles a fixed xt into a definition. `DEFER`/`IS` and
  quotations cover the need now, so this is a small, separate addition.
- **v2 roadmap.** The deferred and optional v2 items are tracked in `V2-SPEC.md`,
  with design notes recording which are closed as not worth the churn. Still
  genuinely open there: container Stage 2 (user-declarable parametric type
  constructors) and growing the typed core to words the gate now rejects (number
  bases, `DEFER`, and the like). Closed with rationale: typed globals, the memory
  and address refinements, the `ftBool`/`ftDouble` cleanups (the one real gap,
  out-of-range integer literals, is fixed), and subtyping through a type variable.

## Static typing (tfc v2)

Investigated whether tfc's stack could be typed at compile time. The v1 engine
had no compile-time type model (the metacompiler's `TCStack` is arity and depth,
target-only and integer-only), so static typing is a language redefinition, not a
v1 feature: the row-polymorphic design needs parametric shuffle-word signatures,
arithmetic overload resolution, and branch and loop unification, and several v1
words (`?DUP`, runtime-index `PICK`/`ROLL`, `CATCH`/`THROW`) have no single static
effect.

Decision: v1 stays dynamic and unchanged; v2 is a separate language, specified and
tracked in [V2-SPEC.md](V2-SPEC.md). It is built and runs through the engine gate.
The checker is `tfctypes.pas` (driven by `tctest.pas`); the engine is forked, with
`tfcengine1.pas`/`tfc1.pas` the frozen v1 snapshot and the live `tfcengine.pas`
embedding the checker to gate user input a unit at a time. See the V2-SPEC
Progress section for the feature-by-feature state.

## Shipped in v1 (from the tinylang review)

Reviewed `~/Vibe/tinylang`, a Forth-family seed language with a tiny C kernel and
a macro prelude. It is the inverse of tfc (every word is hand-written Pascal,
values are tagged at runtime), so a port would be a rewrite. The ideas that fit
landed as:

- Compile-time stack-effect checking for target words: a `( in -- out )` comment
  on a `T:` word turns on a depth model that `TIF`/`TELSE`/`TTHEN` and the loops
  verify, caught at compile time rather than at `RUN-TARGET`.
- A baked-in Forth prelude (the `PRELUDE` array in `tfc.pas`), compiled after the
  Pascal primitives. New convenience words go here when they reduce to existing
  primitives.
- Quotations `[: ... ;]`, named locals `{ ... }`, raw-memory records
  (`STRUCT`/`FIELD`), the dynamic object system (which doubles as the v2 runtime
  substrate, with generation-checked handles against use-after-free), and
  `RECURSE`.
- Exposed target-compile primitives (`T@` `T!` `TOPCODE` `TMACRO`, with the
  existing `THERE` `T,` `TC,` `TALLOT` `TCREATE` `T'`), so new target control flow
  is hand-assembled in host Forth with no Pascal change.

Dropped: homoiconic macros (`{ ... }` with `$` holes). They do not shrink the
Pascal core and fight the effect checker; the exposed-primitives path gave the
extensibility instead. Skipped: the conservative GC'd region (no aggregate-return
need, and we have a free-list allocator) and the tiny-kernel purity (tfc is a
maximalist interpreter by construction). Modules are already covered by the
vocabulary words (`VOCABULARY`/`ALSO`/`ONLY`/`DEFINITIONS`/`ORDER`).

Removed from v2: the target metacompiler (`T:`, `RUN-TARGET`, the `TOP_*` target
VM and its `TCStack` checker, the exposed target primitives, and target macros)
is gone from the live `tfcengine.pas`. It was integer-only and unconnected to the
host type system, with no remaining use case. It stays in the frozen v1 and in
git history. See the V2-SPEC Metacompiler section.

## Shipped: classic Forth words

The everyday vocabulary an ANS/traditional Forth programmer expects, all done and
covered by torture tests. See `tfc.md` for usage.

- Number bases and formatted output: `BASE`, `DECIMAL`/`HEX`/`BINARY`/`OCTAL`,
  `.R`/`U.R`, pictured output (`<# # #S HOLD SIGN #>`), and the `#`/`$`/`%`
  literal prefixes.
- `CONSTANT`, `VALUE`, `TO` (the last two with deferred stores inside a colon).
- Memory words: `+!`, `FILL`, `MOVE`/`CMOVE`, `CELLS`, `CELL+`, and byte-granular
  address arithmetic on `+`/`-`.
- `DEFER`/`IS` vectored execution.
- `CREATE`/`DOES>` with the data-space commas `,` and `C,`.
- Introspection for interactive development: `WORDS` (optional name-prefix
  filter), `SEE` (decompile a colon word, describe other kinds), and `DUMP`.
  All three pass the v2 type gate as stack-neutral words.
- `PICK`/`ROLL` with a compile-time-constant (literal) index in the v2 typed
  core: the checker reads the depth from the literal and gives an exact effect.
  The runtime-index form stays dynamic-only (v1).

## Shipped: command-line handling

Positional file arguments (run in order, then exit), `-e`/`--eval` (repeatable),
`-i`/`--interactive`, `-q`/`--quiet`, `-V`/`--version`, `-h`/`--help`, `--`, and
`-` for standard input. With no file or `-e`, tfc runs the REPL at a terminal and
a clean script when input is piped. Exit status is 1 on a missing file or an
evaluated error, 2 on a bad option. The old EOF spin is fixed, and an unknown word
aborts a script with status 1 while an interactive session recovers.

## Shipped: distribution and embedding

Three goals on one idea: a small load-source / evaluate / save-image / load-image
engine surface, with the CLI, baked libraries, and embedders as consumers.

1. **Bake a custom library.** `make tfc LIB=yourlib.fth` amalgamates a Forth file
   into a generated `userlib.inc` compiled at startup after the prelude. With no
   `LIB`, the build writes an empty stub, so a vanilla checkout needs nothing
   committed.
2. **Binary session image.** `SAVE-IMAGE`/`LOAD-IMAGE` (Pascal `SaveImage`/
   `LoadImage`) serialize the user delta plus the byte heap, with no raw pointers
   dumped: code by a build-stable kind tag, base words by name, user words by
   index, colon bodies cell by cell (a `BodyLen` field makes them
   self-describing), and inline operands handled per op. A base-dictionary
   fingerprint build-locks the image. The refused constructs are in Open above.
3. **Embeddable engine unit and host API.** `tfcengine` is a unit a Pascal program
   embeds; `tfc.pas` is a thin CLI over it. Output and input run through the
   `TfcOnOutput`/`TfcOnInput` hooks, `ResetEngine`/`ShutdownEngine` drop user
   state to a pristine baseline, and the host API covers running words by name
   (`ExecuteWord`), stack exchange (`TfcPush*`/`TfcPop*`/`TfcStackDepth`/
   `TfcTopKind`/`TfcClearStack`), images (`SaveImage`/`LoadImage`), and source
   (`Eval`/`LoadSource`, both `AnsiString` so a whole block is not line-capped).
