# Backlog

Ideas and research queued for later; not yet scheduled work.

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
  tables. Deferred: recursive deep COPY, double-free and use-after-free
  protection, field type annotations (fields are dynamically typed in v1).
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

### Skip

- Their conservative GC'd region (A.34, ~169 lines of C) exists mainly for
  aggregate-return. We have a free-list allocator and no aggregate-returning
  words, so it is not needed.
- The tiny-kernel purity itself does not transfer; tfc is a maximalist
  interpreter by construction.

## Research tinylang prelude system (original note)

Research `~/Vibe/tinylang` for advanced concepts that suit our stack-machine
and metacompiler design. Superseded by the findings above.
