# tfc v2: a statically typed concatenative language

This is a design specification, not an implementation plan with dates. It
describes what tfc v2 is, the type system it rests on, the word set it keeps or
drops, and the order it could be built in. A closing section gives a relative
effort estimate in engineer-days, not a dated schedule.

## Relationship to v1

v1 is the current tfc: a dynamically typed Forth. Values carry a runtime type
tag (`TForthValue`), arithmetic promotes at runtime (`MatchMathTypes`), and the
only compile-time stack model is the target metacompiler's arity and depth
checker. It is the working prototype that informed this spec, and it remains the
dynamic language.

v2 is statically typed: every word has a known stack effect, and a program is
checked before it runs. Full Forth compatibility is not a goal. Words that
cannot be given a single static stack effect are adapted or removed rather than
kept.

`v1` and `v2` are this project's internal milestone labels, not a public or
API-facing version scheme (release versioning is separate, SemVer in the
`VERSION` file). There are no external consumers, so backward compatibility is
low-stakes. v1 is preserved rather than maintained forever: when the engine
begins diverging for v2, the working engine is frozen as a snapshot
(`tfcengine1.pas`, deprecated eventually), and the live, unnumbered
`tfcengine.pas` evolves into v2. The `v0.1.0` tag already pins v1 in history, so
the snapshot file is cut only when engine mutation actually starts, not before.

The payoff is that a large class of errors is caught at compile time, before
the first test runs: stack underflow, arity mismatch, type mismatch, and
branches that would leave the stack in different shapes.

## The core idea: row-polymorphic stack effects

A type per stack slot is not enough, because `DUP` must work on any stack. The
established solution, used by Cat, Kitten, and Factor's stack checker, is to
type each word with a stack effect that includes a row variable standing for
the untouched rest of the stack.

Notation used in this document:

- Lowercase letters `a b c` are element type variables (one stack slot each).
- An uppercase `R` or `S` is a row variable (a whole sub-stack, the part a word
  does not touch).
- A stack effect is written `( inputs -- outputs )`, both sides sharing the
  same row variable when the remainder is preserved.

Examples:

```
DUP   : ( R a      -- R a a )
DROP  : ( R a      -- R )
SWAP  : ( R a b     -- R b a )
OVER  : ( R a b     -- R a b a )
ROT   : ( R a b c   -- R b c a )
NIP   : ( R a b     -- R b )
TUCK  : ( R a b     -- R b a b )
```

Composition is unification: when word `f : (R -- S)` is followed by word
`g : (S' -- T)`, the checker unifies `S` with `S'`. If they unify, the combined
effect is `(R -- T)` under the resulting substitution. If they do not, it is a
type error at the point of composition.

A colon definition's effect is inferred by threading this unification through
its body. Annotations are optional and used at boundaries (see Inference
below).

## Types

Base types:

- `Int`: 64-bit signed integer. v2 drops v1's split between 32-bit Integer and
  64-bit Double. There is one integer type.
- `Real`: double-precision float.
- `Bool`: a distinct boolean type. Comparisons produce `Bool`, and `IF`
  consumes `Bool`. v2 does not reuse integers as flags.
- `String`: an immutable string value.
- `Addr a`: a memory address pointing at an element of type `a`, parametric over
  that element type, so `Addr Int` and `Addr COORD` are distinct. The element
  type drives pointer arithmetic and dereference. See Typed addresses and
  pointer arithmetic.

Compound types:

- Quotation or function types, written `( A -- B )` as a value. A quotation
  literal has a stack effect, and that effect is its type.
- Record and object types, named, with typed fields. See Records and objects.

There is no implicit numeric coercion in the base spec. `Int` and `Real` do not
mix without an explicit conversion (`>REAL`, `>INT`). This keeps inference
simple and behavior predictable. Implicit `Int` to `Real` widening is listed as
an open question, not adopted.

## Inference and annotations

The chosen approach is inference with boundary annotations:

- Each `:` definition infers its stack effect from its body by unification.
- An author may annotate a definition with an explicit effect. The annotation
  is checked against the inferred effect, and a mismatch is an error. This is
  used at public boundaries and for documentation.
- Where inference cannot proceed without help (recursive definitions, see
  below), an annotation is required rather than optional.

Recursion: a recursive word cannot have its effect inferred from a body that
calls itself, because the body's type depends on the word's type. v2 requires
an explicit effect annotation on any word that uses `RECURSE`, and checks the
body against it. This mirrors how the v1 target checker handles recursion
through a declared effect.

## Control flow

Control flow is typed through quotations, which keeps the rules uniform and
makes the constructs ordinary words rather than special syntax.

- `IF` takes a boolean and two quotations with the same effect:
  `IF : ( R Bool (R -- S) (R -- S) -- S )`. Both arms must have the same
  effect. A conditional that would leave different types, or a different number
  of items, on the two arms is illegal. This is the central restriction.
- A single-armed `IF` (then with no else) requires the then-arm to be stack
  neutral: `( R -- R )`.
- Counted and pre-test loops require their body to be stack neutral per
  iteration: `( R -- R )`. The loop index word has a fixed `Int` type inside
  the loop.

Surface syntax may still offer `IF ... ELSE ... THEN` and `BEGIN ... WHILE ...
REPEAT` for readability, lowering to the quotation-typed forms above.

## Quotations and higher order

A quotation literal `[: ... ;]` has a function type equal to its own inferred
effect:

```
[: 2 + ;]   : ( R -- R ( S Int -- S Int ) )
EXECUTE     : ( R ( R -- S ) -- S )
```

`EXECUTE` runs a quotation whose input row matches the current stack. This is
higher-order typing, and it is what lets map-style and apply-style words be
written and checked. The v1 quotations exist but carry no type; in v2 a
quotation carries its effect, and that is the only form.

## Numerics and overloading

Arithmetic is overloaded and resolved at compile time by operand types:

```
+  : ( R Int Int -- R Int )      and      ( R Real Real -- R Real )
```

The checker selects the instance from the operand types already on the type
stack. Mixed `Int` and `Real` operands are a type error until converted with an
explicit word. String joining is a distinct word (for example `CONCAT`), not an
overload of `+`. Beyond numbers, `+` and `-` also carry address instances for
pointer arithmetic (see Typed addresses and pointer arithmetic); `*`, `/`, and
`MOD` stay closed over numbers.

## Typed addresses and pointer arithmetic

Note: the scaled arithmetic described below was not adopted. The implementation
keeps addresses byte-granular, and the memory-and-address design note in the
Status section records why. The rest of this section is the original design.

`Addr a` is parametric over its element type, so the size of one element is known
at compile time. `+` and `-` are overloaded on addresses to step by whole
elements, with the step size folded into the emitted code. This gives C-style
pointer arithmetic: a byte pointer, a cell pointer, and a record pointer each
advance to the next element of their own kind, and nothing carries a runtime
stride.

The instances added to the arithmetic set:

```
+  : ( R (Addr a) Int      -- R (Addr a) )     \ base + index * sizeof a
+  : ( R Int (Addr a)      -- R (Addr a) )     \ commutative
-  : ( R (Addr a) Int      -- R (Addr a) )     \ step back
-  : ( R (Addr a) (Addr a) -- R Int )          \ difference / sizeof a
```

`sizeof a` is a compile-time constant. Base types have fixed sizes, and a record
or object type already carries a computed layout, so its size is known when the
checker resolves the operator. The code generator bakes `* sizeof a` into the
instruction stream, so the runtime pointer is a plain address and the scale
costs nothing. Pointer difference requires the two element types to unify, so
subtracting unrelated pointers is a type error rather than a silent result.

Dereference is typed from the same source:

```
@  : ( R (Addr a)   -- R a )
!  : ( R a (Addr a) -- R   )
```

so `p 3 + @` reads the fourth element as an `a`, and both the stride and the
result type come from the one element type. This is the gain over v1, where `@`
can only return a bare integer and an address keeps no element type once it
leaves the stack.

A raw, byte-granular pointer is `Addr Byte`, element size 1, the escape hatch for
low-level work, with `C@` and `C!` reading and writing through it. Whether `Byte`
is a first-class value type or only an address element is an open question; the
memory words need it only as an element.

Stepping a typed pointer from an aligned base stays aligned, since each step is a
whole multiple of the element size. Raw `Addr Byte` arithmetic can produce an
unaligned address, so typed `@` and `!` either require alignment or the VM
performs an unaligned access. This is settled with the memory model.

This is the scaled-index or autoincrement addressing mode of a CISC core, moved
to compile time. The scale lives in the instruction, the way `(A0)+` or
`[eax+ecx*4]` encode it, not in the pointer value. It reuses machinery the plan
already needs: the parametric element type and the unifier (phase 1), and
overload resolution for arithmetic (phase 5). The only new work is the per-type
size constant and the two dereference signatures.

Relation to v1: v1 keeps addresses untyped and byte-granular, and its `+` does
not accept an address at all, so stepping uses `CELL+` or a record `FIELD`. The
scaled, typed form is a v2-only feature, because it depends on the element type
being known at compile time. A dynamic v1 version would lose the element type the
moment a pointer is stored, so it is not attempted there.

Decisions this section fixes:

- Only `+` and `-` take address instances. `*`, `/`, and `MOD` stay closed over
  numbers.
- Scaling on a typed pointer is implicit, since it is type checked and costs
  nothing at runtime. Raw byte work stays explicit through `Addr Byte` and
  `C@` / `C!`.
- Pointer difference is measured in elements, not bytes, and demands matching
  element types.

## Records and objects

Records and objects are the same feature: a named type with typed fields, held
in a value-cell object store rather than the raw byte heap, so a field may hold
any type including a string or another object.

- A type descriptor records: name, optional single parent, field table (name,
  type, slot), method table (selector, effect, implementation), a sealed flag,
  and the total slot count.
- An instance is a value carrying its type identity and a handle into the
  object store. It is first class on the stack.

Default value semantics are by reference with explicit lifetime: a handle is
copied by `DUP` (an alias), and freed explicitly, consistent with v1's
`ALLOC` and `FREE`. A `COPY` word performs a deep value copy when value
semantics are wanted. Copy-on-write and small-record-in-value packing are
optimizations deferred to open questions.

### Dispatch and the selector convention

Dispatch is single receiver: a method is a generic word that resolves on the
type of the top-of-stack object. Arguments sit below the receiver, so a call
reads `args ... obj .selector`. By convention a selector word is named with a
leading dot (`.area`, `.move`), which both marks it as a method at the call
site and keeps it clear of ordinary words. The dot is part of the name, not
special syntax.

Because v2 is statically typed, the receiver's type is known at compile time at
most call sites, so a selector resolves to its method during compilation: the
compile-time vtable. Where only a parent type is known statically, the call
falls back to a runtime table keyed by the instance's type identity. This is
Go's split: a direct call when the concrete type is known, a table lookup
otherwise. (v1, being dynamic, implements only the runtime-table half; v2 adds
the static resolution on top of the same tables.)

### Fields are methods

A field does not get a bespoke accessor. Each field declaration generates two
generic methods that dispatch like any other: a getter `.name` with effect
`( R Self -- R T )` and a setter `.name!` with effect `( R T Self -- R )`.
Fields and methods therefore share one mechanism, same-named fields on
different types coexist, and inheritance and override apply to field access the
same way they apply to methods.

### Defining types and methods

A type is defined with its fields, optionally extending a single parent with
`EXTENDS`:

```
OBJECT POINT
  Int FIELD .X
  Int FIELD .Y
END-OBJECT

OBJECT POINT3 EXTENDS POINT
  Int FIELD .Z
END-OBJECT
```

Methods are attached with a standalone defining word, which also serves later
open extension and override:

```
M: POINT .area   SELF .X SELF .Y * ;   \ attach .area to POINT
M: CIRCLE .area  SELF .R SELF .R * 3 * ; \ override on a derived type
```

A selector always consumes its receiver from the top of the stack, with effect
`( R Self -- R T )`, both at an external call site and inside a method body.
Inside an `M:` body the `SELF` word pushes the receiver, so `SELF .X` reads the
receiver's `.X` field. This keeps selectors uniform everywhere and leaves room
for a later `SUPER` word to reach a parent's overridden method. A child reads an
inherited field the same way, `SELF .X`, since prefix layout makes the parent's
fields the child's leading fields.

`M:` on a type whose parent already has that selector overrides it for the
derived type. `SEALED POINT` marks a type closed, after which `M:` on it
raises.

### Construction

`POINT NEW` allocates a zeroed instance and leaves it on the stack. If the type
defines an `.init` method, `NEW` runs it with effect `( args ... obj -- obj )`,
so a constructor can take arguments from below the new object and establish
invariants. With no `.init`, `NEW` just returns the zeroed instance.

### Inheritance

Single-parent nominal inheritance. A child type's field layout prefixes the
parent's, so a child handle is valid wherever a parent is expected, which is the
same prefix-layout trick Go uses for embedding. A child's method table begins as
a copy of the parent's and adds or overrides entries.

### Open and sealed

A type is open by default: methods may be attached with `M:` after its
definition. A sealed type refuses further attachment, raising at definition
time. Sealing is a flag on the type descriptor checked by `M:`. There are no
separate named interface types; a type's own (growable or sealed) method set is
its interface, and uniform treatment of several types is through a shared
parent.

## Word set: keep, adapt, drop

This is the policy for the current v1 word surface under v2's type rules.

Kept with row-polymorphic effects:

- Stack shuffles with a fixed, statically known shape: `DUP DROP SWAP OVER ROT
  -ROT NIP TUCK 2DUP 2DROP`.
- Return-stack transfer `>R R> R@`, typed so the moved item's type is tracked
  across the transfer within a definition.
- Arithmetic and comparison `+ - * / MOD = < > <= >= <>`, overloaded and
  resolved at compile time. Comparisons produce `Bool`.
- Typed memory and object words. `@` and `!` are typed over `Addr a`, and `+`
  and `-` gain address instances for pointer arithmetic (see Typed addresses and
  pointer arithmetic). Conversions `>INT >REAL >STR`, string words
  `STRLEN CONCAT SUBSTR`.
- Control flow `IF ELSE THEN`, loops, locals, records, quotations, `RECURSE`
  (with a required effect annotation).

Adapted:

- `PICK` and `ROLL` with a runtime index are untypeable, since the effect
  depends on a runtime value. v2 keeps them only with a compile-time constant
  index, or drops them in favor of fixed shuffles.
- `CATCH` and `THROW` change the stack shape by success or failure and do not
  have a single effect. v2 reformulates error handling as a typed construct:
  `RECOVER ( R (R -- S) (R -- S) -- S )` takes a protected quotation and a
  handler quotation (handler on top) that must share one effect, so success and
  failure leave the same stack type. The bare v1 `THROW` and `CATCH` are not
  carried over unchanged. The handler takes no error value in this first cut; an
  error-code variant `( R (R -- S) (R Int -- S) -- S )` is a deferred refinement.
- Numeric literals outside 32 bits are just `Int`; there is no separate Double
  path.
- `.` and `.S` print and consume in typed form; a generic stack dump over
  unknown types is a debugging facility outside the typed core.

Dropped:

- `?DUP` leaves either one or two items. It is the canonical variable-arity
  word and cannot be typed. It is removed; code that wants it restructures the
  conditional so both paths have the same shape.
- Any other word whose consumed or produced count depends on a runtime value.

## Metacompiler

The v1 target metacompiler (`T:`, `RUN-TARGET`, the `TOP_*` target VM, and its
own arity-and-depth checker) has been removed from the v2 engine. It was a
self-contained integer-only cross-compiler with no connection to the host type
system, and there is no use case for it going forward. It survives in the frozen
v1 snapshot (`tfcengine1.pas`) and in the git history for anyone who wants it.
v2 is a single typed language with no target sublanguage.

## Suggested build order

1. The stack-effect algebra and the unifier: element variables, row variables,
   substitution, composition. No language yet, just the checker over a token
   stream with a fixed table of core signatures.
2. Colon definitions with inference, and boundary annotations checked against
   inferred effects. Recursion with required annotations.
3. Typed control flow: `IF`/`ELSE`/`THEN` and loops as quotation-typed forms,
   with the same-effect rule on branches and the neutral-body rule on loops.
4. Quotations and `EXECUTE` as typed higher-order values.
5. Numerics: overload resolution and the conversion words.
6. Records and objects: the value-cell object store, fields as generic
   getter/setter methods, single parent inheritance with prefix layout, `M:`
   attachment, `NEW` with optional `.init`, open and sealed, static dispatch
   with a runtime fallback for parent-typed receivers.
7. The adapted error-handling construct.

Each step is checkable on its own and should carry its own tests, the same way
v1 features did.

## Implementation approach and effort estimate

### Approach: freeze the v1 engine, evolve the live engine into v2

Two ways to reach v2 were weighed: extend the live interpreter in place, or build
v2 by forking the runtime and adding a static type layer on top. The fork is both
the spec's intent and the more straightforward path. Concretely (decided for this
project): freeze the current working engine as a snapshot `tfcengine1.pas` and let
the live, unnumbered `tfcengine.pas` evolve into v2. The snapshot is the
deprecated-eventually fallback; the `v0.1.0` tag already pins v1 in history.

Grounding, from the current engine. Since this spec was drafted the engine was
extracted from the single-file program into a reusable unit, which makes the fork
cheaper than the estimate below assumed:

- The engine is now the `tfcengine` unit (`tfcengine.pas`, about 7,000 lines), a
  maximalist immediate-mode interpreter; `tfc.pas` is a thin CLI over it. Forking
  is a unit copy, and the CLI, I/O hooks, reset/shutdown, and host API
  (`Eval`/`LoadSource`, stack access) are already factored out.
- Values are runtime-tagged (`TForthType = (ftInteger, ftDouble, ftReal,
  ftString, ftCodeAddr, ftDataAddr, ftObject)`). There is no `ftBool`.
- The host `:` compiler has no compile-time stack model, but it already buffers a
  definition into `CompileBuffer` and finalizes at `;`, and `TWord.BodyLen` now
  records a body's length, so a body is self-describing. The two-phase
  "buffer, check, then compile" shape step 0 needs is therefore a smaller change
  than a pure immediate-mode loop would be: the checker runs over the buffered
  body before `OpSemicolon` commits it.
- The only existing compile-time checker is the target metacompiler's, and it is
  depth-only (a `MinIn`/`Delta` integer pair per opcode). It counts stack slots.
  It has no type variables, no row variables, and no unifier, so it does not
  reduce the v2 work. It only shows a simpler cousin was built.
- The object system was already built as v2's runtime substrate: single-receiver
  dispatch, method tables, inheritance by prefix layout, `NEW` with optional
  `.init`, `SEALED`, `COPY`. It has since been hardened in ways v2's typed object
  layer (step 6) reuses directly: `FREE` is guarded against use-after-free by a
  generation stamp in each handle, `=` compares objects by identity, and
  `DEEP-COPY` provides a recursive value copy.

Extension is the harder path, not the easier one:

1. v1 executes words as it reads them (immediate mode). A static checker needs a
   two-phase model: buffer a whole definition, check it, then compile. That
   fights v1's core loop.
2. v2's premise is that a program is checked before it runs. v1's whole value
   model is runtime tags plus `MatchMathTypes` promotion. Extending drags that
   dynamic machinery along as dead weight.
3. v2 removes words that are still in v1's Pascal core and prelude: `?DUP`,
   runtime-index `PICK` and `ROLL`, `CATCH` and `THROW`, the `ftDouble` split,
   and integer-as-flag.
4. It risks destabilizing a working, tested v1, which this spec says should stay
   exactly as it is.

The fork is cheaper because it reuses the engine, object store, dictionary,
vocabularies, locals, quotation runtime, I/O, and target metacompiler as they
are. The genuinely new code is the static type layer. So the rewrite here means
copying the engine unit, stripping the untypeable words, and adding a type
front-end, which is far less work than a from-scratch rebuild.

Sequencing that de-risks the critical path: step 1 (the unifier) is a pure
function of a token stream and a fixed signature table, with no language and no
engine dependency. So it is built first as a standalone unit (`tfctypes.pas`)
with its own test driver, changing no engine code and leaving the running v1
untouched. The engine freeze (cutting `tfcengine1.pas`) and the strip/two-phase
work of step 0 happen only once that unit is proven and ready to bind, so no
irreversible change is made while the highest-risk piece is still unvalidated.

### Estimate

Engineer-days below are focused solo work. New LOC is net new Pascal on top of
the forked runtime. Step numbers follow the build order above, with an added
step 0 for the fork. Execution order differs from the numbering: step 1 (the
standalone `tfctypes` unit) is built first to de-risk, and step 0 (the engine
freeze and strip) follows once the unifier is proven.

| # | Step | New LOC | Days | Risk |
|---|------|--------:|-----:|------|
| 0 | Freeze `tfcengine1.pas` and strip/adapt the live engine: remove `?DUP`, runtime `PICK`/`ROLL`, `CATCH`/`THROW`, collapse `ftDouble` into one Int, add `ftBool`, run the checker over the buffered body before `;` commits it (two-phase). Cheaper than first estimated: the unit is already extracted and `CompileBuffer` + `TWord.BodyLen` give the buffering | 250-450 | 2-3 | Med |
| 1 | Stack-effect algebra and unifier: element type vars, row vars, substitution, occurs-check, composition by unification, core signature table | 600-900 | 5-8 | High |
| 2 | Colon inference, boundary annotations, required-annotation recursion | 300-500 | 3-5 | Med |
| 3 | Typed control flow: `IF`/`ELSE`/`THEN` and loops, same-effect branch rule, neutral-body loop rule | 250-400 | 3-4 | Med |
| 4 | Quotations carry typed effects, typed `EXECUTE` (runtime forked from v1) | 200-300 | 2-3 | Low |
| 5 | Numerics: compile-time overload resolution, `>INT`/`>REAL`/`>STR` | 200-300 | 2-3 | Low |
| 6 | Objects typed layer: field type annotations, fields as typed methods, compile-time vtable with runtime fallback, check `M:`/`NEW` against declared effects (runtime store forked from v1) | 400-600 | 4-6 | Med |
| 7 | Typed error-handling construct: protected and handler quotations with matching output effect | 200-300 | 2-4 | Med |
| - | Integration, per-step negative-test suites (like `tests/badeffect.fth`), manual docs | - | 6-8 | - |

Totals: roughly 2,500 to 4,000 new LOC, and about 35 to 45 engineer-days, which
is near 7 to 9 focused weeks solo.

### What dominates and where the risk sits

- Step 1 is the critical path and the real risk. It gates steps 2 through 5, it
  has no precedent in the codebase, and getting unification, row variables, the
  occurs-check, and composition right is where this kind of project usually
  overruns. If step 1 lands clean, the rest is mechanical.
- Step 6 is cheaper than it looks only because the runtime half is forked from
  v1. Done from scratch it would be two to three times the figure above. This is
  the single biggest reason the fork beats both from-scratch and in-place
  extension.
- Steps 4 and 5 are low-risk once step 1 exists.

### Step 1 task breakdown

Step 1 is the standalone checker: it runs over a token stream with a fixed
signature table, no colon definitions yet (those are step 2). The deliverable is
a checker you can feed a word sequence and get back either the composed effect or
a located type error. It breaks into ordered, independently testable pieces.

1. **Type-term and effect representation** (about 120 to 180 LOC, 1 day). Pascal
   structures for type terms (base types `Int Real Bool String Addr`, element
   type variables, and quotation types holding a nested effect), a node with a
   kind tag and a pointer payload. A stack is an ordered list of element terms
   with a row variable at the tail, and an effect is an input and output stack
   that share variables. A fresh-variable allocator (a monotonic counter) serves
   both element and row variables. Acceptance: build `( R a -- R a a )` in code
   and round-trip it through the printer (item 6).

2. **Substitution and occurs-check** (about 100 to 150 LOC, 1 day). An
   environment binding element and row variables to terms, a resolve that follows
   bindings to a term's current form, and an apply that materializes a fully
   substituted copy. The occurs-check refuses binding a variable to a term that
   contains it, for both element and row variables. Acceptance: binding
   `a := Int` then resolving `( R a -- R a a )` yields `( R Int -- R Int Int )`,
   and an occurs cycle is rejected.

3. **Unification of element terms** (about 120 to 180 LOC, 1.5 days). Unify two
   element terms: variable to anything with the occurs-check, base to the same
   base, and quotation to quotation by recursing into both effects through item
   4. A failure result carries the two terms that clashed. Acceptance: `Int ~ Int`
   succeeds, `Int ~ Bool` fails, `a ~ Int` binds `a`, and quotation effects unify
   element-wise.

4. **Unification of stacks and row variables** (about 150 to 220 LOC, 2 days).
   This is the hard part and where most of step 1's risk lives. Unify two stacks
   from the top down, pairing element terms, then unify the remaining tails. The
   row cases are row variable against row variable, and row variable against some
   elements followed by a row variable. A length mismatch where neither tail is an
   open row variable is a failure. Budget the schedule slip here. Acceptance:
   `R a b ~ S c` binds the rows and elements consistently, `R a ~ R a b` fails,
   and a dedicated negative-test file covers it.

5. **Composition over a token stream** (about 100 to 150 LOC, 1 day). Given
   `f : (R -- S)` then `g : (S' -- T)`, fresh-rename each word's signature per
   use, unify `S` with `S'`, and produce `(R -- T)` under the resulting
   substitution. Fold this across a token list, threading the running effect and
   substitution. On failure, report at the offending token, stop, then reset
   state for recovery, mirroring v1's `badeffect` handling. Acceptance: `DUP *`
   composes to `( R Int -- R Int )` under a monomorphic `*`, and `DROP DROP` on a
   one-deep input is a located error.

6. **Effect pretty-printer** (about 60 to 100 LOC, 0.5 day). Render an effect as
   `( R a a -- R a )` with stable, readable variable names assigned fresh per
   render, used by both error messages and tests. Expose it as a debug word so
   the test harness can print and assert. Acceptance: every example effect in this
   spec round-trips to a canonical string.

7. **Core signature table** (about 80 to 120 LOC, 0.5 day). Fixed signatures for
   the kept shuffles `DUP DROP SWAP OVER ROT -ROT NIP TUCK 2DUP 2DROP`, integer
   literals pushing `Int`, and arithmetic and comparison kept monomorphic here
   (`+ - * /` as `Int Int -- Int`, comparisons as `Int Int -- Bool`). Overload
   resolution is deferred to step 5, so this table is a placeholder for those.
   Acceptance: each shuffle's computed effect matches the notation in this spec.

8. **Checker driver and test suite** (about 80 to 120 LOC, 1 day). A mode or word
   that reads a token stream, runs item 5, and prints the composed effect or the
   error, with no colon parsing yet. Positive tests (shuffle compositions with
   known results) and negative tests (unify failure, underflow) live as
   `tests/*.fth` following the existing `tests/run.sh` pattern, including a step-1
   analog of `tests/badeffect.fth`. Acceptance: the suite passes and the negative
   cases fail with located, recoverable errors.

Dependency order: item 1, then item 2, then items 3 and 6, then item 4, then item
5, then items 7 and 8. Item 6 is pulled early because items 3 and 4 need it to be
testable at all. These subtasks sum to roughly 700 to 1,000 LOC and 8 to 9 days,
which sits at the top of step 1's band. The spread reflects item 4: a clean row
unifier comes in at the low end, a reworked one defines the high end.

### Caveats

These figures assume the spec is treated as fixed rather than redesigned
mid-build, and that the open questions below stay deferred rather than adopted.
Adding implicit Int to Real widening, or type classes, would push steps 1 and 5
up materially.

## Open questions

Locked for the first v2 (to hold the estimate and avoid mid-build redesign):
explicit numeric conversion only (no implicit `Int` to `Real` widening); a fixed
overload set only (no type classes); by-reference objects with explicit `COPY`
(no copy-on-write or value packing); no separate named interface types; and
modules are the existing vocabularies. Each item below stays a possible later
relaxation, not first-build work.

- Implicit `Int` to `Real` widening at well-defined points, versus explicit
  conversion only. The spec adopts explicit only; widening is a possible later
  relaxation.
- Ad-hoc polymorphism beyond fixed overload sets, for example type classes, if
  more than numeric overloading is wanted.
- Copy-on-write and small-record-in-value packing, deferred optimizations to
  the by-reference default.
- Decided: no separate named interface types. A type's open or sealed method
  set is its interface, and polymorphism over several types is through a shared
  parent (single-parent nominal inheritance). Structural interfaces in the Go
  sense were considered and dropped as more machinery than the model needs.
- Modules beyond what vocabularies already provide.

## Status

This closes the research path that began from the tinylang review. The findings
that were actionable on v1 (compile-time arity checking on the target, the
prelude, CASE, locals, records, quotations, exposed compile primitives, target
macros, RECURSE) are implemented. Static typing is a language redefinition
rather than a v1 feature, so it lives here as the v2 design.

v2 is now scheduled work, not just a design. The plan is phased: Phase 1 builds
the step-1 unifier as a standalone `tfctypes` unit with its own tests, changing
no engine code; later phases freeze `tfcengine1.pas`, evolve the live engine, and
add the typed language in the spec's build order. The fork shape and milestone
framing above are decided; the open-question items stay deferred.

Progress:
- **Step 1 done.** `tfctypes.pas` implements the stack-effect algebra and
  unifier: element and row variables, substitution with occurs-checks, element
  and stack/row unification, fresh instantiation of signature templates,
  composition over a token stream against a fixed core signature table, and a
  canonical effect printer. `tctest.pas` is the standalone driver (wired into
  `make check`), with positive cases (shuffles, compositions, literals,
  monomorphic arithmetic) and negative cases (type clashes, unknown words). No
  engine code changed; v1 still runs.
- **Step 2 done.** The checker now parses `:` definitions, infers each body's
  effect by composition, and adds it to a user signature table (later uses
  instantiate it fresh, so definitions are let-polymorphic). An optional
  `( ... -- ... )` annotation is parsed as a row-polymorphic effect and unified
  against the inferred body; a mismatch is a located error. A word that calls
  itself requires an annotation (and then recurses polymorphically through it);
  an unannotated self-call is rejected. Covered by new `tctest` cases. Known
  gap at the time, closed later (see the principal-type note below): a declared
  annotation more general than the body was accepted rather than narrowed.
- **Step 3 done.** Typed control flow via a recursive composer. `IF`/`ELSE`/`THEN`
  consumes a `Bool` and requires both arms to have the same stack effect; a
  single-armed `IF` requires a neutral then-arm. `BEGIN`/`UNTIL` requires the
  body to leave one `Bool`; `BEGIN`/`WHILE`/`REPEAT` requires a `Bool`-leaving
  condition and a neutral body; `DO`/`LOOP` consumes a limit and index and
  requires a neutral body. `I` and `J` push `Int` (loop-scoping them is a later
  refinement). Covered by new `tctest` cases, positive and negative. Still
  standalone.
- **Step 4 done.** Quotations and higher-order typing. A `[: ... ;]` literal
  infers its body's effect and pushes a value of that quotation type. `EXECUTE`
  is a typed special form `( R (R -- S) -- S )`: the top must be a quotation
  whose input matches the rest of the stack, and the result is its output, so a
  higher-order `APPLY` ( `: APPLY EXECUTE ;` ) infers
  `( R a ( R a -- S b ) -- S b )` style effects. This drove a correctness fix to
  stack unification (recurse and re-normalize after each paired element, instead
  of pairing then binding the tail, which could bind a row twice when an element
  was itself a quotation). Nested quotation types inside an annotation are parsed
  (see the quotation-annotation entry below); before that, higher-order words
  relied on inference. Covered by new `tctest` cases.
- **Step 5 done.** Numeric overloading and conversions. `+ - * / MOD` and the
  comparisons `= < > <= >= <>` are no longer monomorphic table entries; a single
  `ComposeArith` special form resolves each instance from the two operand types
  on top of the stack. Two `Int`s give `Int`, two `Real`s give `Real`, a free
  variable takes its partner's type, two free variables default to `Int`, and a
  mix of `Int` and `Real` is a located error (no implicit coercion). A
  comparison yields `Bool`. Real literals (a decimal point or exponent) are
  recognized and push `Real`. Conversions `>REAL ( Int -- Real )`,
  `>INT ( Real -- Int )`, and `>STR ( a -- String )` are added. Annotated
  definitions now seed the body's running stack from the annotation's declared
  input, so an overloaded operator inside the body resolves against the declared
  type (for example `: RSQ ( Real -- Real ) DUP * ;` is a Real multiply). The
  body-matches-annotation check then only unifies the output. Covered by new
  `tctest` cases, positive and negative. Still standalone.
- **Step 6 done (standalone layer).** Records and objects as nominal object
  types. `OBJECT NAME [EXTENDS PARENT] <Type> FIELD .sel ... END-OBJECT` declares
  a type; each field generates a getter `.sel ( R Self -- R T )` and a setter
  `.sel! ( R T Self -- R )`. Methods attach with `M: TYPE .sel body ;`, inferred
  like a colon word with the receiver available through the `SELF` word (consumed
  at entry, so the external effect puts the receiver on top of the body's input).
  Selectors always consume their receiver and dispatch at compile time on the
  statically known object type on top of stack (the compile-time vtable); a
  non-object or unknown receiver type is a located error. `TYPE NEW` constructs
  an instance. `SEALED TYPE` refuses further `M:`. Single-parent inheritance
  copies the parent method table into the child, re-typing each receiver to the
  child, so inherited getters and methods work on a child handle. Object types
  are usable in `( ... -- ... )` annotations. Decisions taken here, not pinned in
  the prose above: `EXTENDS` for inheritance, and an explicit `SELF` word rather
  than an implicit receiver. Deferred refinements: subtype polymorphism (passing
  a child where a parent type is declared; unification is by exact identity for
  now), `.init` constructors run by `NEW`, a `SUPER` call to a parent's
  overridden method, Self-return re-typing on inheritance, and self-recursive
  methods through their own selector. The runtime half (the value-cell object
  store) is forked from v1 at integration (step 0), not in this unit. Covered by
  new `tctest` cases, positive and negative. Still standalone.
- **Step 7 done (standalone layer).** Typed error handling via `RECOVER`, a
  special form with effect `( R (R -- S) (R -- S) -- S )`. The handler quotation
  is on top and the protected quotation below it; the two are unified to one
  effect, the common input is matched against the rest of the stack, and the
  result is the shared output, so both the success and failure paths leave the
  same stack type. Decisions taken here, not pinned in the prose: the keyword is
  `RECOVER`, and the handler receives no error value in this cut (an error-code
  variant `( R (R -- S) (R Int -- S) -- S )` is deferred). The v1 `CATCH`/`THROW`
  are not carried over. Covered by new `tctest` cases, positive and negative.
  Still standalone.
- **Step 0 done (fork and gate).** The engine is forked and the checker is wired
  in. `tfcengine1.pas` plus `tfc1.pas` are the frozen v1 snapshot; the v1 torture
  suite now runs against `tfc1`. The live `tfcengine.pas` uses `tfctypes` and
  gates user input: `RunProtected` buffers a whole definition or top-level phrase
  (tracked by definition nesting across lines), runs the checker over all source
  accepted so far plus the new unit, and rejects a type error with a `TYPE ERROR`
  message before the engine compiles or runs the unit. The prelude and baked
  libraries load through `ProcessLine`, bypassing the gate. `tfc.pas` reports
  language `v2`. A new `tests/torture2.fth` plus `run2.sh` exercise the live
  engine through the gate and are part of `make check`. The checker's core table
  was extended to the typed-core word set (`STRLEN CONCAT SUBSTR`, `.` `CR`,
  `ABS MIN MAX`, polymorphic equality `=`/`<>`, `RECURSE`, string literals).
  Realized differently from the original plan: untypeable words (`?DUP`, runtime
  `PICK`/`ROLL`, `CATCH`/`THROW`) are not removed from the runtime dictionary;
  instead the strict gate rejects any unit that uses a word outside the typed
  core, so they are unreachable in v2 source. Runtime-representation refinements:
  the `ftDouble`/`ftBool` cleanups were researched and mostly closed as not worth
  the churn (see the design note below); the one real gap, an out-of-range
  integer literal, is fixed.
  Known limitation at the time: the accepted-source context is re-checked in
  full on each unit (quadratic over a long session). A second one, a
  runtime-error desync between the checker's model and the engine's stack, was
  closed later (see the rollback note below). The quadratic re-check was closed
  too (see the incremental-check note below).
- **Memory and defining words added to the typed core.** A parametric `Addr a`
  term joins the type language, unified by its element type. Typed dereference
  `@ ( (Addr a) -- a )` and `! ( a (Addr a) -- )`, plus `+!` `C@` `C!` `F@` `F!`
  `CELLS` `CELL+`. The defining words are handled in the composer: `VARIABLE` and
  `BUFFER:` create a name of type `( -- (Addr Int) )`, `CONSTANT` and `VALUE`
  take the type of the value they are given, and `TO` checks its value against
  the `VALUE`'s type. Address arithmetic is byte-granular to match the runtime:
  an address plus or minus an `Int` is an address, and one address minus another
  (of the same element type) is an `Int`. The spec's scaled, element-sized
  pointer arithmetic (folding `* sizeof a` into the code) is not adopted: it needs
  the checker to drive code generation, which the pure-checker gate does not do,
  and `n CELLS +` already expresses a cell step. See the memory-and-address design
  note. Covered by new `tctest` cases and exercised through the gate in
  `tests/torture2.fth`.
- **CREATE/DOES> and data-space commas added.** `CREATE <name>` registers a word
  of type `( -- (Addr Int) )`; `,` `C,` `ALLOT` are `( Int -- )`. A colon body
  that uses `CREATE` is a defining word: the composer splits it at `DOES>`, types
  the pre-`DOES>` part as the defining word's consumption (there `CREATE` reads
  no name and touches no stack, since the name is supplied when the defining word
  is invoked), and synthesizes the created word's effect by pushing an
  `(Addr Int)` and composing the `DOES>` part over it. Invoking a defining word
  consumes its inputs, reads the new name, and registers that name with the
  synthesized effect. This types the manual's examples: `: MYCONST CREATE , DOES>
  @ ;  42 MYCONST ANSWER` gives `ANSWER ( -- Int )`, and `: ARR CREATE CELLS
  ALLOT DOES> SWAP CELLS + ;  5 ARR SCORES` gives `SCORES ( Int -- (Addr Int) )`.
  A defining word with no `DOES>` gives the created word `CREATE`'s own
  `( -- (Addr Int) )`. The data element type is `Int` (one cell); tracking the
  actual stored type through `,` is not adopted, since the byte heap is `Int`-only
  and typed or managed data belongs in a `Vector` or an object. See the
  memory-and-address design note. Covered by new `tctest` cases and exercised
  through the gate in `tests/torture2.fth`.
- **Typed return stack (`>R`/`R>`/`R@`) added.** A compile-time return-stack
  model carries the types stashed by `>R`, so `R>` and `R@` restore the exact
  type (for example a `String` round-trips through `>R R>`). Following the
  StrongForth and Factor discipline (researched before implementing), the return
  stack is scratch tracked within a definition, quotation, or top-level phrase
  and never appears in a word's signature: it must be empty at each such
  boundary, both `IF` arms must leave it in the same state (depth and element
  types), and loop bodies must leave it unchanged (it may be non-empty across a
  control structure, as in `>R ... DO ... LOOP ... R>`). `R>`/`R@` on an empty
  model are errors. One rule is stricter than StrongForth and specific to tfc's
  runtime: `I` and `J` read a fixed return-stack slot, so a stashed item would
  alias the loop index (verified: `3 0 DO 99 >R I . R> DROP LOOP` prints
  `99 99 99`); the checker therefore rejects `I`/`J` while the model is
  non-empty, turning that silent runtime bug into a type error. Covered by new
  `tctest` cases (the design's full accept/reject pressure-test set) and
  exercised through the gate in `tests/torture2.fth`.
- **Named locals `{ ... }` added.** A `{ a b ... }` list at the head of a colon
  definition binds the top data items to names, right to left (the last name
  takes the top), popping them from the body input. A local reads its bound type
  by name and shadows dictionary words; the binding term is shared, so inference
  through a local flows back to its binding site, and an annotation gives locals
  their declared types. Locals are read-only (no `TO`), frame-scoped (live only
  within the one definition and cleared at its `;`), and may be read from inside
  a quotation (matching the runtime, which requires the frame to still be live
  when the quotation runs). This is the idiom StrongForth recommends over raw
  `>R`/`R>`. Method (`M:`) bodies use the same locals mechanism to bind the
  receiver (`{ self }`) and any arguments.
  Covered by new `tctest` cases and exercised through the gate in
  `tests/torture2.fth`.
- **Object layer reconciled with the engine.** The step-6 object typing now
  matches the words the engine actually implements, so v2 object programs run
  through the gate. A type is declared with `OBJECT NAME [EXTENDS PARENT] FIELD
  .sel ( Type ) ... END-OBJECT`: each field states its own type as a `( Type )`
  group after the selector (the engine skips that group as a comment, so no
  engine change was needed). Each field generates a getter `.sel ( R Self -- R T
  )` and a setter `.sel! ( R T Self -- R )`. Methods attach with `M: TYPE .sel
  body ;` after `END-OBJECT`; the receiver arrives on top of the stack and is
  bound with an ordinary `{ ... self }` local, so there is no `SELF` word. `TYPE
  NEW` constructs an instance and, when the type defines `.init ( args Self --
  Self )`, runs it so the constructor can consume arguments from below the new
  object. Selectors consume their receiver and dispatch at compile time on the
  static object type on top of stack; a non-object or unknown receiver is a
  located error. `SEALED TYPE` refuses further `M:`. Single-parent inheritance
  copies the parent method table into the child, so inherited getters and
  methods work on a child handle. Decisions taken here, superseding the step-6
  prose above: field type as `FIELD .sel ( Type )`, receiver on the stack plus
  an explicit `{ self }` local rather than a `SELF` word, and `NEW` runs
  `.init`. Deferred: subtype polymorphism (passing a child where a parent is
  declared; unification is still by exact identity). Covered by new `tctest`
  cases, positive and negative, and exercised through the gate in
  `tests/torture2.fth`.
- **Self-return re-typing and SUPER added.** A real `Self` type (a `tkSelf`
  term) now stands for the receiver type inside a method body. The receiver and
  the generated field accessors carry `Self`, and `Self` unifies with the
  concrete type currently being checked (so `self .X` composes). A method whose
  body returns the receiver reports `Self` in its output. At a selector call the
  checker substitutes `Self` with the static receiver type: a concrete receiver
  fixes it, so an inherited Self-returning method (for example a `.init` pulled
  down to a child) yields the child type and child-only selectors stay usable on
  the result. A method that instead builds a fresh object with `TYPE NEW`
  returns a concrete type, never `Self`, so that result is not re-typed. This
  removes the old receiver-rebind at inheritance: the parent methods are copied
  verbatim with `Self` left abstract. `SUPER .sel`, valid only in a method body,
  calls the parent type's `.sel` on the current receiver, bypassing this type's
  override. It is statically bound to the parent of the type being defined, not
  the receiver's dynamic type (the Smalltalk rule; Factor's `call-next-method`
  is the concatenative analogue), so the receiver stays `Self` and a `Self`
  return flows on. The engine word `SUPER` is an immediate that resolves the
  parent implementation at method-compile time and threads a direct call to it.
  General subtype polymorphism stays deferred; Self-return is the sound
  covariant subset (it only ever returns the receiver). Covered by new `tctest`
  cases, positive and negative (including the fresh-object soundness case), and
  exercised through the gate in `tests/torture2.fth`.
- **`UNTIL` and `RECOVER` wired into the v2 engine.** The checker had typing
  rules for both, but the engine implemented neither, so a program using them
  passed the gate and then failed at run time. The engine now has them, closing
  that mismatch. `UNTIL` is an immediate that compiles a conditional backward
  branch to `BEGIN`'s top, the post-test counterpart of the existing
  `WHILE`/`REPEAT`. `RECOVER ( R (R -- S) (R -- S) -- S )` runs the protected
  quotation and, on any built-in engine error (division by zero, use-after-free,
  and the like), restores the data and return stacks to their pre-run state and
  runs the handler. The data stack is snapshotted with strings cloned, so the
  handler sees the same inputs the protected arm consumed; on success the
  snapshot is freed. This is a stronger guarantee than v1 `CATCH`, which caught
  only an explicit `THROW`; v2 has no `THROW`, so a program cannot raise its own
  error, and the handler receives no error value yet (the `( ... (R Int -- S) )`
  variant stays deferred). The checker rules and the accept-side `tctest` cases
  are restored, and both are exercised end to end in `tests/torture2.fth`.
- **Object subtyping (input-only cut) added.** A child object is now accepted
  where a parent type is expected, superseding the exact-identity note in the
  object entries above. `IsSubtype(c, p)` walks the single-parent chain. The
  relaxation is applied in one place and one direction: `ComposeEffect` sets a
  flag while matching a word's declared input against the running stack, and the
  `tkObj`/`tkObj` case then accepts a provided child where a parent is expected.
  Everywhere else stays exact, because the symmetric agreement checks (IF arms,
  loop neutrality, annotation body-vs-declared, `RECOVER` arms) do not go through
  `ComposeEffect`, and the flag is cleared when matching a quotation effect or an
  `Addr` element, which stay invariant. Soundness rests on input-only widening:
  composition takes the word's own output, so a widened value is never narrowed
  through, and a child-only selector on such a result is rejected. Decisions, per
  review: widening fixes the value at the declared parent type; `IF` arms joined
  exactly in this cut (the common-ancestor join followed later, see below);
  subtyping through a type variable or a quotation argument stays deferred (it
  reintroduces the symmetric-unification clash and needs a constraint solver).
  Covered by new `tctest` cases, positive
  and negative (narrowing, sibling, no-widen-through, exact branches), and
  exercised through the gate in `tests/torture2.fth`.
- **Baked libraries load through the gate.** `make tfc LIB=yourlib.fth` bakes a
  Forth source file, and `LoadUserLib` previously ran it through `ProcessLine`
  (the ungated prelude path), so its words were defined in the engine but unknown
  to the checker and thus uncallable from gated v2 source. `LoadUserLib` now runs
  each baked line through `RunProtected`, so the baked definitions are
  type-checked and enter the checker's accepted context (`V2Accepted`), which
  makes them callable and usable in later definitions. `InitEngine` enables the
  gate after the prelude but before the baked library, and snapshots the
  post-boot context as `V2BaseAccepted`; `ResetEngine` restores to that, so the
  baked library is treated as base and survives a reset, like the prelude and the
  base dictionary. The prelude still bypasses the gate, since it uses constructs
  outside the typed core. A baked library must therefore be valid v2: a line the
  gate rejects stops the boot with an error naming it (decision taken: a baked
  library is gated like any v2 source, not partially admitted). Exercised by
  `tests/bake.sh` via `make check-bake`, which is separate from `make check`
  because it rebuilds `tfc`.
- **Annotation generality hole closed (narrow to principal type).** A definition
  with an annotation stored the declared annotation verbatim, even when the body
  constrained its type variables. So `: W ( a -- a ) 5 + ;` was stored as fully
  polymorphic though the body forces `a` to a number, and `"hi" W` then
  type-checked and ran v1 string-concat at runtime, laundering a type violation
  the gate rejects directly (`"hi" 5 +` is a type error). The fix stores the
  body-constrained annotation (the principal type) instead of the declared one:
  the body is seeded from the annotation input, composed, and its output unified
  with the declared output as before, and the stored signature is now
  `ApplyEffect` of that constrained annotation. `W` is stored as `( Int -- Int )`,
  so `"hi" W` is rejected at the call. A genuinely polymorphic body leaves its
  variables free, so its annotation is kept as written (`: FIRST ( a b -- a )
  DROP ;` stays `( a b -- a )`). Decision taken (per review): narrow rather than
  reject, so descriptive stack-comment names like `( n -- n )` and `( flag -- )`
  keep working, narrowed to their real types. Covered by new `tctest` cases
  (narrow accept, narrowed-call reject on input, output, and merged-variable
  forms, and genuine polymorphism preserved); one torture test's annotation was
  corrected where it had relied on the hole.
- **Runtime-error desync closed (whole-unit rollback).** When a unit
  type-checked and then faulted at runtime, `RunProtected` called
  `ResetAfterError(SavedDSP)`, which restored the stack depth to the pre-unit
  value. But a unit that consumed prior stack items before faulting had already
  freed those slots, so raising the depth back to `SavedDSP` exposed stale or
  freed values: the engine held the right depth with garbage contents, diverging
  from the checker, which re-derives its model from `V2Accepted` and never added
  the failed unit. The gated path now snapshots the data stack (strings cloned)
  before running a unit; on a fault it frees whatever is live and reinstalls the
  snapshot, rolling the unit back whole so the engine matches the checker
  exactly. The checker side already excluded the failed unit, so no change was
  needed there. Guarded by `tests/faults.sh` (run by `make check`): a consuming
  fault, a string fault (so a use-after-free would surface), and a push-only
  fault all leave the prior stack intact.
- **Alias-safe loop index added.** `DO`/`LOOP`/`I`/`J` kept the loop index and
  limit on the return stack, so a user `>R` inside a loop body aliased the index
  (`3 0 DO 99 >R I . R> DROP LOOP` printed `99 99 99`). The v2 engine now keeps
  them on a dedicated loop-control stack the return stack cannot touch: `OpDo`
  pushes an (index, limit) pair, `OpLoop` steps and pops it, and `I`/`J` read the
  innermost and next-outer index from it. A dedicated stack was chosen over the
  `LocalsStack` the deferred note suggested, because a loop is not a word-entry
  frame and reusing one would force `LocalBase`/`PUSH-LOCAL` index shifts; the
  separate stack is the classic Forth approach and entangles nothing. The control
  entries are plain integers (no cloning or freeing), and `ResetAfterError` and
  `RECOVER` reset or restore the loop-stack depth alongside the other stacks, so a
  fault mid-loop cannot leave a stale entry. With the aliasing gone, the checker's
  rule that rejected `I`/`J` while the return-stack model is non-empty is lifted;
  the same program now prints `0 1 2`. The frozen v1 engine keeps the old
  behavior. Covered by a flipped `tctest` case (`rs-i-stash`, now an accept) and a
  runtime regression in `tests/torture2.fth` that sums loop indices through a
  body `>R`.
- **Override conformance added.** Selector dispatch is dynamic at run time (the
  engine picks the method by the receiver's actual type tag) while the checker
  types a selector by the static receiver type, so every implementation under a
  selector must share one external effect or a call typed against the parent can
  run a differently-typed override. `AddMethod` overwrote entries with no check,
  so the subtype cut made this reachable: a child overriding a parent getter
  typed `-- Int` with one returning a `String` passed the gate and ran string
  code where `Int` was expected (found during the subtype research; see the
  design note). `M:` now requires an override of a selector the type already has
  (inherited or earlier) to match the existing effect. The test is invariant
  unification of fresh instances, not string equality: an inherited entry shares
  the parent's stored effect, whose row carries its own refinement, so a
  contract-equivalent override (a SUPER-chained constructor) can print
  differently yet still conform. This accepts the legitimate cases and rejects a
  real type divergence. Covered by `tctest` cases (`obj-override-ok`,
  `obj-override-clash`).
- **Override conformance tightened to equal-or-more-general.** The first cut
  used symmetric invariant unification, which also admitted an override that
  specialized a polymorphic parent method (a concrete type where the parent had
  a variable), unsound under dynamic dispatch: a call typed at the parent could
  pass a non-`Int` and reach an `Int`-only override. The check is now
  one-directional (`OverrideConforms`): the override instantiates with flexible
  variables, the parent with rigid skolems (each distinct parent element variable
  becomes a sentinel object with a unique out-of-range id, which unifies only
  with itself or a flexible variable). Unification then succeeds only when the
  parent is an instance of the override, so the override must be equal to or more
  general than the parent. A concrete type against a parent variable fails to
  unify with the skolem, and collapsing two parent variables fails because their
  skolems differ. Rows stay flexible, so the row-refinement reconciliation the
  `SUPER`-chained constructor relies on still works and `obj-super` keeps passing.
  Covered by new `tctest` cases: `obj-override-general` (an equally polymorphic
  override accepted) and `obj-override-specialize` (a parent `( a -- a )` pinned
  to `( Int -- Int )` rejected).
- **Quotation types in annotations added.** The annotation grammar now parses a
  nested stack effect as a quotation type, the Stage 0 extension the container
  note deferred. A parenthesized group whose head is not a container constructor
  (`Addr`/`Vector`) and which contains a `--` is read as a quotation, for example
  `( a -- )`, `( a -- b )`, or `( -- )`. Element names are shared with the
  enclosing annotation (`ParseAnnType` is nested inside the outer `VarFor` scope),
  so the `a` in `( ( Vector a ) ( a -- ) -- )` is one element type; each quotation
  gets its own fresh row, so it stays polymorphic in its rest, matching the
  hand-coded `VEC-EACH` signature. This lets a higher-order word declare its
  contract instead of leaning on inference: `: APPLY1 ( a ( a -- b ) -- b )
  EXECUTE ;` and a Forth `: WALK ( ( Vector a ) ( a -- ) -- ) VEC-EACH ;` now
  type-check and run through the gate. The annotation names the type but does not
  change how the body is checked, so a body that duplicates a quotation and keeps
  a copy on the stack across `EXECUTE` is still rejected (the row-based recursive
  stack); consume-once bodies and forwarders to a primitive are fine. The engine
  already skips the whole nested-paren annotation as a comment. Covered by new
  `tctest` cases (`ann-quot-apply`, `ann-quot-str`, `ann-quot-neutral`,
  `ann-quot-veceach`, and the `ann-quot-mismatch`/`ann-quot-badout` rejects) and
  runtime lines in `tests/torture2.fth`.
- **`ABORT` added (user-raised errors).** `RECOVER` previously caught only the
  engine's own faults, so a word that detected a domain error had no way to abort
  to the handler. `ABORT ( -- )` raises a catchable error unconditionally. The
  engine primitive is a one-line `raise`, which `OpRecover` already catches; with
  no guard it surfaces at the top level like any built-in error. The checker types
  it as a divergent `( R -- S )`, input and output on independent rows (the same
  two-row shape `VEC-EACH`'s callback uses), so it is callable on any stack and
  leaves a fresh one: code after `ABORT` is dead and types against the
  declaration, and `flag IF ABORT THEN` unifies the abort arm's fresh output with
  the fall-through arm, giving a conditional abort with no extra word. This is the
  v2-appropriate way to raise: v1 `THROW`/`CATCH` changed the stack shape by
  success versus failure, which is why they were dropped; `ABORT` diverges and
  `RECOVER`'s matched arms do the catching. An error value to the handler
  followed as `RECOVER-WHY` (see below). Covered by
  `tctest` cases (`abort-guard`, `abort-else`, `abort-recover`) and a `SAFE-DIV`
  line in `tests/torture2.fth`.
- **`?ABORT` and `TYPE` added (string output, no parsing words).** Instead of
  porting Forth's quote-parsing family (`."`, `S"`, `C"`, `ABORT"`), which exists
  only because Forth has no first-class string type, tfc expresses the same needs
  with first-class string values and ordinary words. A string literal `"ccc"` is
  already the `S"` equivalent. `?ABORT ( flag String -- )` is the conditional
  message abort, `( R Bool String -- R )` in the checker: it consumes the flag and
  message and is otherwise neutral (the abort path diverges). Because the message
  is a normal string, it can be computed (`"bad " n >STR CONCAT ?ABORT`), which
  `ABORT"`'s literal-only text cannot. `TYPE ( String -- )` prints a string
  exactly with no trailing space, the `."` equivalent, since `.` appends a space
  in number style. No tokenizer change, no glued-quote parsing word, and no
  precedent for a `WORD"` family. Covered by `tctest` (`qabort-recover`,
  `qabort-guard`, `type-print`, and the `qabort-flagtype`/`qabort-flagonly`
  rejects) and a `SAFE-DIV2` line in `tests/torture2.fth`.
- **`RECOVER-WHY` added (error value to the handler).** The deferred refinement
  from the `RECOVER` entry, as a separate word rather than a change to `RECOVER`.
  `RECOVER-WHY ( R (R -- S) (R String -- S) -- S )` runs the protected quotation,
  and on a fault restores the stacks, pushes the error message, and runs the
  handler. The handler takes the protected inputs plus a `String` and leaves the
  same output. The checker types the two arms asymmetrically: the protected arm
  is `(R -- S)`, and the handler input is unified with the protected input plus a
  `String` on top (`PushElem`), the handler output with the protected output.
  Keeping it a separate word leaves `RECOVER`'s common default-value case clean,
  matching the `ABORT`/`?ABORT` split; forcing every handler to drop a reason it
  ignores was the alternative. The message is uniform: whatever an uncaught error
  would print, from `ABORT`, `?ABORT`, or a built-in fault (`E.Message`). The one
  deferred piece here is now closed. Covered by `tctest` (`recwhy-ok`, and the
  `recwhy-nomsg`/`recwhy-outclash` rejects) and a `DIV-DIAG` line in
  `tests/torture2.fth` that stashes the passed message in a `VALUE`.
- **`IF`-arm common-ancestor join added.** The two arms of an `IF` no longer
  have to leave the same type. Their outputs are joined: equal types stay, a
  variable binds, and two distinct object types widen to their nearest common
  ancestor (`CommonAncestor` over the single-parent chain). So a `BOX` arm and a
  `SHAPE` arm leave a `SHAPE`, and two siblings leave their shared parent. The
  join (`JoinStack`/`JoinTerm`) mirrors `UnifyStack` top down, so a divergent arm
  whose output row is independent (an `ABORT`) still absorbs anything, while a
  single-armed non-neutral `IF` is still an occurs-check error. The one behavior
  that changed is the object-mismatch case: formerly rejected, now joined. The
  result is typed at the ancestor, so composition takes that type and a
  child-only selector on it is rejected, the same soundness as input widening;
  arms with no common ancestor are still an error. Covered by `tctest`
  (`sub-branch`, `sub-branch-sib` accepted; `sub-branch-child`,
  `sub-branch-unrel` rejected) and a `PICK-SHAPE` runtime line in
  `tests/torture2.fth`.
- **`>BODY` added to the engine; execution-token typing deferred.**
  `>BODY ( xt -- addr )` converts an execution token to the byte-heap data-field
  address of a `CREATE`, `VARIABLE`, `BUFFER:`, or `DOES>` word, so
  `' SOMEVAR >BODY n DUMP` can inspect a word's data. It is in the live engine
  but outside the typed core, so v2 source cannot reach it yet: the
  token-producing words `'` and `[']` are not typed, and the gate rejects them
  (and `>BODY`) as unknown words. Typing them is the deferred piece. An execution
  token would carry the referenced word's stack effect as its type, the same
  shape a quotation literal already has, so a typed `'` would push a
  quotation-typed value that the existing typed `EXECUTE ( R (R -- S) -- S )`
  runs directly. `>BODY` would then need its own signature, a `( xt -- (Addr Int) )`
  restricted to words that have a data field. That restriction is a property the
  current term language does not carry, so it needs either a dedicated term kind
  or a conservative `(Addr Int)` result. Until the token words are typed, `>BODY`
  is reachable only through the host API and baked libraries. The introspection
  words `WORDS`, `SEE`, and `DUMP` are typed and reachable now; only the
  xt-producing path is pending.
- **Compile-time-constant `PICK` and `ROLL` added to the typed core.** The index
  must be an integer literal written immediately before the word, so the checker
  reads the depth from the token stream and gives an exact effect (`0 PICK` is
  `DUP`, `1 PICK` is `OVER`; `1 ROLL` is `SWAP`, `2 ROLL` is `ROT`). The engine's
  existing `OpPick`/`OpRoll` pop the index at runtime, which is correct for a
  literal, so only the checker changed. A non-literal (runtime) index is rejected
  and stays out of the typed core.
- **The target metacompiler was removed from the v2 engine.** `T:`, `RUN-TARGET`,
  the `TOP_*` target VM, the target dictionary and image, the `TCStack` depth
  checker, and the `IsTargetMacro` word flag are gone from `tfcengine.pas` (about
  1000 lines). It was an integer-only cross-compiler unconnected to the host type
  system with no remaining use case. It stays in the frozen v1 (`tfcengine1.pas`)
  and in git history. See the Metacompiler section.

### Incremental re-check of the accepted context (done)

Implemented as the freeze-to-template approach below. After it, the checker's own
contribution is linear: the N=1600 file dropped from 6.95s to 0.12s, and across
200 to 12800 definitions the v2 time tracks the gate-free v1 engine closely (the
residual superlinear growth is the engine's own dictionary lookup during
compilation, present in v1 too, not the type gate). `CheckProgram` is kept as the
standalone whole-program entry point the `tctest` driver uses; the gate calls the
incremental `CheckUnit`/`CommitUnit` instead.

The gate's cost was quadratic over a session. `RunProtected` called
`CheckProgram(V2Accepted + V2Pending)` once per accepted unit, and
`CheckProgram` begins with `ResetTypes` and then re-parses and re-infers the
whole accumulated source. So unit N pays again for units 1..N-1. Measured on a
file of trivial definitions: 200 defs 0.24s, 400 0.98s, 800 2.94s, 1600 6.95s,
scaling with N squared. A large baked library pays this at every boot.

The fix is to check only the new unit, carrying the checker's context forward
between units instead of rebuilding it. The obstacle is memory lifetime. The
context the next unit needs (`UserSigs`, `TypeTable` methods, `ValueNames`,
`DefWords`, and the accumulated top-level stack) is all built in the per-run
arena (`TermArena`, `EffArena`) that `ResetTypes` frees. Not resetting is not
enough on its own, because the running arena also holds every transient inference term
from every past unit, so it would grow without bound and keep live bindings
alive across unit boundaries.

Chosen approach: freeze-to-template. Keep checking each unit in a fresh per-run
arena, exactly as today, so the per-unit inference stays pure and the
fresh-arena invariant we rely on is preserved. On accept, freeze the unit's new
declarations and the new accumulated top-level stack into the persistent
template arena (`TmplArena`/`TmplEffArena`), the same store `BuildTemplates` and
`Instantiate` already use for the core and user signatures. The next unit seeds
its run from the frozen stack (re-instantiated, so shared variables keep their
identity) and sees the frozen declarations. Each unit then costs
O(unit + current stack depth) rather than O(all accepted source).

Mechanics:
- A `FreezeEffect` (and `FreezeTerm`/`FreezeStack`) that deep-copies a resolved
  effect into the template arena, remapping its remaining free element and row
  variables to template numbering. This is the template-building analogue of
  `ApplyEffect`; it leans on the existing `TNewTerm`/`TBase`/`TElem` builders.
- A persistent context: frozen `UserSigs`, `TypeTable`, `ValueNames`,
  `DefWords`, and a frozen `AccStack` (the accepted top-level stack). A
  `CheckUnit(const Unit)` entry point resets only the per-run arena, re-seeds
  `run` from `Instantiate(AccStack)`, pre-loads the frozen context, checks the
  one unit, and on success re-freezes the updated context and `AccStack`.
- Transactional rollback. A unit can be rejected (type error) or type-check and
  then fault at runtime. Both must leave the persistent context untouched. The
  context is only re-frozen on a fully successful unit, and a checkpoint (the
  array lengths plus the saved `AccStack` pointer) lets `RunProtected` restore it
  if `V2RunPending` faults, coordinated with the existing data-stack rollback.
- Base and reset. After the prelude and baked library load, the frozen context
  is captured as a base (alongside `V2BaseAccepted`), so `ResetEngine` drops user
  declarations back to that base. `CheckProgram` stays as the standalone
  whole-program entry point `tctest` drives, unchanged.

Memory: the per-run arena is reclaimed each unit as it is now; the template
arena grows only with surviving declarations, bounded by program size, not by
session length. Risk sits in `FreezeEffect` and the checkpoint, not in the
unifier.

Deferred runtime-change candidates (need engine work, not just the checker):
- The alias-safe loop index was the one item here; it is now done (see the
  "Alias-safe loop index added" progress entry above). No runtime-change
  candidates remain open.

### Design note: how far to take subtype polymorphism

Research and a decision on whether to extend subtyping, add coercion, or stop.

What tfc already has. The runtime dispatches selectors dynamically: each selector
is one dictionary word whose code reads the receiver's stored type tag
(`OpDispatch` on `DStack[DSP].ObjType`) and looks up the implementation for that
actual type. Only `SUPER` is statically bound. The checker, in contrast, types a
selector by the static receiver type, picking that type's method signature. The
input-only subtype cut then lets a child flow into a parent-typed input. Put
together, tfc already does real virtual dispatch: a word written over a parent,
called on a child, runs the child's override. That is the core object-oriented
payoff, and it costs the checker one flag in `ComposeEffect`.

What other concatenative languages do. Factor is dynamically typed: it gets this
same polymorphism purely at run time through generic words and tuple
inheritance, with `call-next-method` as the `SUPER` analogue, and does no static
stack-effect checking of it. The statically typed concatenative languages avoid
subtyping. Cat and Kitten both use Hindley-Milner inference with row-polymorphic
stack types; Kitten adds ad-hoc polymorphism through traits and instances
(typeclass style) and effect tracking through permissions, not a subtype lattice.
StrongForth has a nominal type hierarchy used to resolve overloaded words, but it
is cast-overridable and not a soundness guarantee. The type-theory reason is
consistent across sources: Hindley-Milner inference is first-order unification,
while subtyping turns inference into inequality-constraint solving (biunification,
as in MLsub/Simple-sub, or bidirectional local inference). That is a different and
harder engine than the unifier tfc has.

A soundness hole the cut exposed, found during this research. `AddMethod`
overwrites a selector's entry with no check that an override conforms to the
signature it replaces. Before the subtype cut a static parent value was always a
runtime parent, so the static signature always matched the dispatched body. The
cut lets a static parent hold a runtime child, and dispatch is dynamic, so a
non-conformant override is now a type hole:

    OBJECT A FIELD .X ( Int ) END-OBJECT
    M: A .get { self } self .X ;          \ A.get : ( A -- Int )
    OBJECT B EXTENDS A FIELD .Y ( Int ) END-OBJECT
    M: B .get { self } "oops" ;           \ B.get : ( B -- String ), not conformant
    : USE ( A -- Int ) .get 1 + ;
    B NEW 7 OVER .X! USE .                \ gate accepts; prints "oops1" at run time

`USE` is typed with `A.get` (`-- Int`), but `B NEW` dispatches to `B.get`, which
returns a `String`, and `1 +` then runs string concatenation. This is the
method-override analogue of the annotation-generality hole closed earlier.

Recommendation.
- Keep the input-only cut. Combined with the runtime's existing dynamic dispatch
  it already delivers virtual methods through a parent reference, at negligible
  checker cost. Dropping it would discard working polymorphism.
- Do not pursue general subtyping (through a type variable or a quotation
  argument) now. It requires moving the checker off unification onto constraint
  solving or bidirectional inference, a large change to the just-hardened core,
  for expressive gains tfc cannot yet use: there are no generic containers, and
  no higher-order-over-objects idioms in the code to serve. This matches the
  statically typed concatenative precedent, which omits subtyping and reaches for
  parametric polymorphism plus traits instead.
- Decline type coercion for this arc. An object up-cast is subsumption, a no-op
  on the handle, not a conversion, so it needs no coercion machinery and already
  works. Implicit value coercion (for example `Int` to `Real`) was already ruled
  out in the Open questions and should stay ruled out; it fights the
  explicit-conversion design and buys nothing the object model needs.
- The actionable work was the override-conformance check, not more subtyping;
  it is now done (see the "Override conformance added" progress entry). `M:`
  requires an override of a selector the type already has to match the existing
  effect, by invariant unification (which tolerates the inherited entry's row
  refinement). This closes the hole above. Covariant return and contravariant
  input, and rejecting an override that merely specializes a polymorphic parent
  method, stay later refinements.
- Optional, only if a need appears: join `IF` arms to a common ancestor. This is a
  lattice least-upper-bound, not constraint solving, so it is cheap, but nothing
  in the current programs needs it.

### Design note: a framework for container types

The question: for arrays, stacks, queues, lists, maps and the like, do we need
generics or subtyping, or do the current pieces cover most of it? Short answer:
we need a small amount of parametric generics (ML style, not C++ templates), we
do not need subtyping, and what we have today covers only flat `Int` buffers, not
containers in general.

What tfc can represent today. There are two memory worlds, and neither gives a
general container:
- The raw byte heap (`VARIABLE`, `BUFFER:`, `CREATE`/`,`/`ALLOT`, `@` `!` `C@`
  `C!` `F@` `F!`, byte-granular address arithmetic). The checker has a parametric
  `Addr a` term and parametric `@ ( (Addr a) -- a )` / `! ( a (Addr a) -- )`, so
  in principle this is a typed pointer to any element type. In practice it is
  `Int`-only: every defining word yields `(Addr Int)`, the runtime `@`/`!` move a
  fixed four-byte integer (`F@`/`F!` a real, `C@`/`C!` a byte), and the raw heap
  cannot hold a managed value at all, because a string is a pointer and an object
  is a store handle. So the raw heap is for scalars, and the gate sees only `Int`.
- The object store (`ObjStore`) is an array of value cells that holds any
  `TForthValue`, typed per field by the nominal object type. So a field may be
  `Int`, `Real`, `Bool`, `String`, or an object type, and managed values are
  stored safely here. But objects are fixed-shape records with monomorphic
  fields: there is no indexed or variable-length access, and no field of a type
  parameter.
Two gaps follow. There is no way to write a compound type in a signature: the
annotation grammar accepts only a base type or a one-token type variable, so even
`(Addr a)` or `(Addr Int)` cannot be named, which is why a polymorphic accessor
over the raw heap cannot be annotated and inference alone picks `Int` arithmetic
for `+` and then fails at `@`. And there is no container type that is parametric
over its element type.

Why not subtyping. A subtyping route means a top `Object` type, heterogeneous
containers of `Object`, and a checked downcast on retrieval. That is the
pre-generics Java design: it throws away the static element type and needs a
downcast mechanism tfc does not have (its subtyping is input-only, no downcast).
It is the wrong tool for homogeneous collections, which is what almost all
container use is.

Why not C++ templates. Templates monomorphize: a separate `vector<Int>` and
`vector<String>` are generated per element type. tfc already reuses code at the
word level through let-polymorphism, and its runtime is uniform, so there is
nothing to monomorphize. Template-style per-type generation would be bloat with
no benefit.

What fits: erasure-style parametric generics. tfc's runtime already stores
uniform value cells (`TForthValue`, as in `ObjStore`), which is exactly the
erasure substrate that makes parametric generics cheap: a container holds cells,
and the element type is a checker-only parameter, erased at run time. This is the
Java/ML model, and it is the choice the comparable statically typed concatenative
language, Kitten, made (generic functions over type parameters, plus algebraic
data types; no subtyping). The checker already has the kernel: `Addr a` is a
one-parameter type constructor threaded by unification, so adding more parametric
constructors is within the existing unification engine, not a move to constraint
solving.

Recommended framework, staged so each stage stands alone:
- Stage 0, compound-type annotation syntax (done). A signature can now name a
  compound type with spaced parens: `( Addr T )`, where `T` is any type,
  including a variable or a nested `( Addr ... )`. `ParseAnnotation` reads each
  element through a recursive `ParseAnnType`, and the engine's paren-comment
  skipper (`OpParenComment`) was changed to balance nesting so the whole
  annotation is skipped, not cut at the first inner `)`. The grammar is written
  so applied container constructors like `( Vector a )` and quotation types
  attach at the same point later; for now only `Addr` is a known constructor and
  any other is a located error. This already lets address-passing words be
  annotated, concretely (`( ( Addr Int ) -- Int )`) or polymorphically
  (`( ( Addr a ) -- a )`). Covered by `tctest` `ann-*` cases and a runtime line
  in `tests/torture2.fth`.
- Stage 1, one built-in generic container (done): a value-cell vector
  `(Vector a)`. In the checker `tkVec` is a one-parameter type constructor
  threaded by unification, mirroring `tkAddr`: it is invariant in its element (a
  mutable container is neither covariant nor contravariant), and the annotation
  grammar from Stage 0 accepts `( Vector T )` alongside `( Addr T )`. At run time
  a new `TForthType` variant `ftVector` holds an index into `VecStore`, a growable
  array of value cells with a logical length, so the element type is erased and
  one implementation serves `Int`, `String`, objects, anything. The words are
  `VEC-NEW ( -- (Vector a) )`, `VEC-PUSH ( a (Vector a) -- )`,
  `VEC-AT ( (Vector a) Int -- a )`, `VEC-SET ( (Vector a) Int a -- )` (the value
  last, matching `VEC-AT`'s prefix), and `VEC-LEN ( (Vector a) -- Int )`;
  out-of-range `VEC-AT`/`VEC-SET` raise a `RECOVER`-catchable error. A value
  restriction guards soundness: `CONSTANT` and `VALUE` reject a container whose
  element type is still a free variable, because that binding aliases one vector
  while its element would generalize per use, so the same vector could be written
  and read at two types. A word that allocates a fresh vector per call is
  unaffected, which is the common case. Covered by `tctest` `vec-*` cases and
  runtime lines in `tests/torture2.fth`. Stack, queue, list, set, and (with a
  key/value pair) a simple map now build on `Vector` as ordinary definitions, so
  a single parametric constructor plus the object model covers most container
  types. `VEC-POP ( (Vector a) -- a )` and `VEC-EACH ( (Vector a) ( a -- ) -- )`
  round out the core word set. Both are engine primitives rather than prelude
  definitions: `VEC-POP` shrinks the backing store, and a Forth `VEC-EACH` would
  keep the quotation on the stack across `EXECUTE`, which the row-based checker
  rejects as a recursive stack (the quotation's input row would have to contain
  itself). As a primitive, `VEC-EACH` carries a hand-coded signature whose
  callback uses its own row, independent of the caller's, so it stays polymorphic
  in whatever sits below the element. Nested quotation types in annotations are
  now supported (see the progress entry above), so a higher-order helper that
  forwards to `VEC-EACH` can be written and annotated in Forth; `VEC-EACH` itself
  stays a primitive because its own body would keep the quotation on the stack
  across `EXECUTE`. `VEC-MAP`, `VEC-FILTER`, and `VEC-REDUCE` are library recipes,
  not built-ins (see the higher-order vector note below). (Typed globals turned
  out to be mostly a non-item: `VALUE`/`TO`
  already holds a determined container or any other determined type, so the only
  uncovered case is an addressable typed cell, which the typed-globals design
  note below recommends against building for now.)
- Stage 2, optional: user-declarable parametric type constructors (generic
  objects, for example `OBJECT (Pair a b) ...`), if first-class user-defined
  generic containers are wanted beyond the built-in `Vector`. This is the largest
  step and only worth it once a concrete need appears; the checker change is still
  unification over applied constructors, never subtyping.

Net: keep going with parametric polymorphism, which the checker already does for
words and (through `Addr a`) for one type constructor. The minimum that unlocks
real containers is Stage 0 plus Stage 1: compound-type syntax and one erased
value-cell `Vector a`. Subtyping and templates are both the wrong direction for
this.

### Design note: typed globals and mutable references

"Typed globals" sounds like a missing feature, but most of it already works. The
question this note settles is what, if anything, is left to build, and how the
other languages that faced the same choice handled it.

What tfc has now:

- `VALUE`/`TO` is a typed mutable global for any determined type. The runtime
  keeps a full tagged `TForthValue` in the word's cell (`OpStoreToValue` frees
  the old and stores the new), so a `VALUE` holds an `Int`, a `String`, an
  object, or a `Vector` with no special case. `VEC-NEW 5 OVER VEC-PUSH VALUE V`
  then `7 V VEC-PUSH` and `V VEC-LEN` all work today, and `TO` reassigns.
- `CONSTANT` is the immutable version, same storage.
- `VARIABLE`, `BUFFER:`, and `CREATE` give a byte-heap cell typed `(Addr Int)`.
  The address is a first-class value, so it supports `+!`, `CELLS`, `CELL+`,
  byte-granular `+`/`-`, `FILL`, and `MOVE`. The store and fetch are raw: `!`
  writes four bytes from `IntVal` and `@` reads four bytes as an `Int`,
  regardless of the checker's polymorphic `( (Addr a) -- a )`. That stays sound
  only because `VARIABLE` is the sole address producer and it is pinned to
  `(Addr Int)`.
- `Vector` and object handles are already references. The handle is an index into
  a side store, so putting a vector in a `VALUE` and mutating it through
  `VEC-PUSH`/`VEC-SET` shares one container across words without any address.

So the only piece not covered is an addressable cell typed `(Addr T)` for a `T`
other than `Int`: a place whose address you can take and hand to another word
that writes through it.

Concrete use cases, and whether they already work:

1. Global `Int` counter or accumulator. Works: `VARIABLE` plus `+!`, or `VALUE`.
2. Global growable collection mutated across words. Works through a `VALUE`
   holding the handle; the handle is the shared reference.
3. Global current-thing of `String` or an object, reassignable. Works: `VALUE`
   plus `TO`.
4. Out-parameter: pass "a cell to fill" to a word, generic over `T`, for example
   `PARSE-INT ( String (Addr Int) -- Bool )` generalized to any result type. Not
   covered for `T` other than `Int`. But a stack language returns results on the
   stack, so the out-parameter is a C habit the stack already replaces.
5. A collection of mutable cells, `Vector (Ref T)`. Not covered. Served instead
   by a vector of vectors or a vector of objects. Niche.

The audit says the demand for a typed addressable cell is weak: the first three
cases, which are the common ones, are already served, and the two that are not
are either un-idiomatic for a stack language or rare.

How other languages drew the line:

- ANS Forth keeps memory untyped and sizes cells by word: `VARIABLE`,
  `FVARIABLE`, `2VARIABLE`, with `@`/`!` oblivious to what a cell holds. Simple
  and predictable, and it is exactly the source of the "fetched a float cell as
  an int" class of bug. tfc already left this world by typing the stack.
- C gives typed pointers with arithmetic scaled by `sizeof`. One uniform, sharp
  tool, and the whole memory-safety bug category comes with it. Overloading
  tfc's byte-heap `@`/`!` to be typed and letting typed cells share the address
  space with byte arithmetic walks straight back into this. A byte offset could
  land in the middle of a `String` cell and read it as an `Int`.
- ML (`'a ref` with `!` and `:=`), Go (`*T` from `new`, no arithmetic), and
  Factor (boxed reference objects) all land in the same place: one parametric
  reference type, heap-allocated, with no raw arithmetic, kept separate from any
  unsafe memory story. OCaml refuses pointer arithmetic in the safe subset on
  purpose. Rust is explicit about the split: `&mut T`/`Box<T>` are safe and
  typed, `*mut T` and arithmetic are `unsafe`. The reference and the raw pointer
  are different tools with different names.

The lesson is consistent. A safe language that wants a mutable typed cell adds a
parametric boxed reference, and does not teach its raw memory operators to be
typed. For tfc that means a `Ref a`: a first-class handle into a `RefStore`, the
same shape as `Vector a` and object handles, carrying a full tagged value.
Operations would be a constructor (`REF` or `BOX`), a fetch, and a store, with no
byte arithmetic, so it never touches the `(Addr Int)` heap. The element is erased
to a value cell at run time, like `Vector`, and the checker treats `Ref a` as
invariant, like `Addr a`. The byte heap stays `Int`-only and unsafe-by-nature,
which matches where scaled pointer arithmetic was already deferred to.

Recommendation: do not build the addressable typed cell yet, and never build it
by overloading the byte-heap `@`/`!` (the C trap). Record that typed globals are
delivered by `VALUE` plus the handle nature of containers and objects, and that
the byte `VARIABLE` stays `(Addr Int)` by design. Keep the `Ref a` design on the
shelf behind a concrete trigger: a real need for a shared mutable cell passed by
reference, or a collection of such cells, that a `VALUE` or an object field
cannot already express. The `Ref a` work is small when it comes (a new handle
store plus three words and one invariant type constructor), and the object model
plus `VALUE` is likely to absorb the need before then.

### Design note: the memory and address refinements

Two address refinements sit in the deferred list: scaled pointer arithmetic
(folding `* sizeof a` so `p 3 +` steps by whole elements), and tracking the
stored type through `,` so a `CREATE`d area holds something other than `Int`
cells. Both turn out to be blocked by the same wall as typed globals, and both
are already covered by other features, so neither is worth building.

What the checker and runtime actually hold:

- An address is `Addr a` at check time, parametric in its element. At run time it
  is a bare byte offset (`ftDataAddr` is one `Integer`), carrying no element type
  and no stride. The element type exists only in the checker's `tkAddr`.
- `+` and `-` on addresses are byte arithmetic in the engine (`DataAddr +
  IntVal`), so stepping a cell uses an explicit `CELLS`: `p 3 CELLS +`.
- The byte heap stores raw `Int` cells. `,` appends one `Int`; `@`/`!` read and
  write four bytes. A managed value (a `String`, a handle) cannot live in a heap
  cell soundly, the same limit the typed-globals note describes.

Scaled pointer arithmetic needs the stride at the `+`. Only the checker knows the
element type, and the runtime address has no type, so the scale has to come from
the checker. But the v2 gate is a pure checker: it accepts or rejects a unit and
then lets the engine compile the same source. It does not rewrite tokens or emit
code. Making `p 3 +` scale would require one of two things, both large and both
against the grain:

1. Turn the gate into a transformer that rewrites address `+` into `sizeof a *
   +`. That couples the checker to code generation and desyncs it from the engine,
   which would no longer compile the source the user wrote.
2. Give the runtime element-typed addresses (a pointer that carries its stride),
   a representation change to a structure the v1 fork shares and keeps byte-flat.

The payoff does not justify either. `n CELLS +` already expresses the step, it is
explicit, and tfc elsewhere keeps raw memory explicit on purpose (the same stance
the typed-globals note takes). C-style implicit scaling buys a little sugar and
hides a stride, which is a footgun, not a safety gain.

Tracking the stored type through `,` hits the Int-only heap directly. A typed
area would have to store managed values in heap cells, which is unsound, or move
them to a side store, which is what `Vector` and the object store already do. The
real use cases are covered: a homogeneous run of managed values is a `Vector a`,
and a heterogeneous typed record is an `OBJECT`. `CREATE` with `,` stays the
raw-`Int`-memory tool it is, and anything richer belongs in `Vector` or an object.

Recommendation: close both refinements rather than carry them as pending. Keep
addresses byte-granular and explicit, keep the byte heap `Int`-only, and point
typed or managed data at `Vector` and objects. Reopen scaled arithmetic only if
the runtime ever gains typed addresses for another reason, since that is the one
change that would make it cheap rather than architectural.

### Design note: higher-order vector words are library recipes

`VEC-MAP` was on the deferred list as a built-in. It is not needed as one. Map,
filter, and reduce are all expressible as ordinary gated v2 definitions over the
existing `VEC-*` words, locals, nested-quotation annotations, and a counted loop.
The three were written and run through the gate, including a map that changes the
element type (`Int` to `String`) and a reduce whose accumulator, quotation
result, and return share one element variable:

```
: VEC-MAP ( ( Vector a ) ( a -- b ) -- ( Vector b ) )
  { v q } VEC-NEW
  v VEC-LEN 0 DO  v I VEC-AT  q EXECUTE  OVER VEC-PUSH  LOOP ;
: VEC-FILTER ( ( Vector a ) ( a -- Bool ) -- ( Vector a ) )
  { v q } VEC-NEW
  v VEC-LEN 0 DO  v I VEC-AT  DUP q EXECUTE
    IF OVER VEC-PUSH ELSE DROP THEN  LOOP ;
: VEC-REDUCE ( ( Vector a ) b ( b a -- b ) -- b )
  { v acc q } acc  v VEC-LEN 0 DO  v I VEC-AT  q EXECUTE  LOOP ;
```

The enabling idiom is reading the quotation from a local each pass, not keeping
it on the data stack. A quotation held on the stack across `EXECUTE` is rejected,
since its input stack would contain itself (a recursive stack). That was the
blocker that made `VEC-EACH` a primitive. Reading the quotation from a local is a
fresh consume each pass, so the occurs check never fires. A side consequence:
`VEC-EACH` did not strictly need to be a primitive either (`: VEC-EACH ( ( Vector
a ) ( a -- ) -- ) { v q } v VEC-LEN 0 DO v I VEC-AT q EXECUTE LOOP ;` type-checks).
It is already a working primitive, so it stays, but the earlier "must be a
primitive" claim was too strong.

Homing: the prelude bypasses the gate, so it cannot host words a v2 program calls.
The recipes live in the manual, and a user who wants them baked in can build with
`make tfc LIB=yourlib.fth`, which compiles them through the gate into the accepted
context. If a v2 standard library ever grows past a handful of words, a gated
load-at-boot standard library is the mechanism to add then. For now the family is
documented, not built in.

### Design note: the ftBool and ftDouble runtime cleanups

The engine still tags values with v1's set: `ftInteger` (32-bit), `ftDouble` (a
64-bit double-cell integer), `ftReal`, and the rest, and it represents a boolean
as an integer flag, not a distinct tag. v2's type language has `Int`, `Real`, and
`Bool` and no 64-bit integer, so two tidies were on the deferred list: remove
`ftDouble`, and add a runtime `ftBool`. Both were researched and mostly closed as
not worth the churn.

The reason is that the gate makes the runtime representation invisible to a
correct v2 program. The checker enforces the `Int`/`Real`/`Bool` distinctions
before anything runs, so a bool conflated with an integer, or a stray wide
integer, cannot arise from source the gate accepted. Removing `ftDouble` would
touch its forty-odd sites across arithmetic, promotion, printing, comparison, the
image format, and the metacompiler, and adding `ftBool` would touch every
comparison, branch, print, and the image format, all for no observable change (the
manual already fixes `.` on a flag as `-1` or `0`). A real `ftBool` would let the
embedding API's `TfcTopKind` report a bool, which is the only concrete gain, and a
small one.

The one case that was genuinely wrong is fixed. An integer literal outside the
32-bit range parsed to an `ftDouble` at run time while the gate typed it as `Int`,
so a later op reading the cell as a 32-bit `Int` got the wrong value. Both the
checker (`IntLiteralInRange`) and the engine's number reader now reject an
out-of-range integer literal, so `Int` is 32-bit consistently and no v2 source
produces an `ftDouble`. The `ftDouble` tag stays in the engine, now unreachable
from v2 source, rather than being surgically removed. Covered by `tctest`
`int-max`/`int-min` (boundaries accepted) and `int-over`/`int-under` (rejected).

### Design note: subtyping through a type variable

This is the last deferred subtyping item and the hardest. The input-only cut lets
a child widen to a parent at a concrete object input, and the `IF`-arm join lets
two object arms meet at a common ancestor. What stays unsolved is subtyping at a
position that is a type variable, not a concrete type.

The concrete symptom is order dependence. Take `: PAIR2 ( a a -- a ) DROP ;` with
a `BOX` that extends `SHAPE`. `BOX NEW SHAPE NEW PAIR2` is accepted and `a` is
`SHAPE`, but `SHAPE NEW BOX NEW PAIR2` is rejected with "cannot unify SHAPE with
BOX". The unifier binds `a` to whichever occurrence it meets first (the top of
the stack), and the rest must be subtypes of that binding. The order-independent
answer a reader expects is `a = SHAPE`, the least upper bound of the two
arguments, regardless of which is on top.

The root cause is that Hindley-Milner unification binds a variable to one exact
type, symmetrically, while subtyping is directional. A variable cannot stand for
"`SHAPE` or any subtype," so the two ideas collide at a variable position.

A sound fix has to respect variance, which is why a plain join is not enough. In
a tfc signature a type variable can occur three ways:

- covariant, as a plain stack element: an input widens child to parent, and an
  output is produced at the bound type;
- invariant, inside `Addr a` or `Vector a`: it must match exactly, because a
  `Vector SHAPE` is not interchangeable with a `Vector BOX` (a stored child could
  be read back as a parent, or a parent written where a child is required);
- contravariant, inside a quotation input: a `( SHAPE -- )` quotation is usable
  where a `( BOX -- )` is wanted, since it accepts a `SHAPE` and so any `BOX`.

Binding a variable to the least upper bound of its occurrences is sound only for
the purely covariant ones. An invariant occurrence must pin the variable exactly,
and a contravariant one flips the direction to a greatest lower bound. So the
general problem is variance-aware subtype-constraint solving, not a join. That is
the constraint solver the earlier entries kept deferring.

The approaches, from heaviest to lightest:

1. Subtype-constraint inference (Fuh and Mishra, Pottier): collect constraints
   `t <= a` and `a <= t`, close and simplify them, and report a constrained type.
   Principal and complete, and a substantial subsystem (a constraint store,
   simplification, entailment) bolted onto the current ground unifier.
2. Bounded quantification (System F-sub): write the bound in the signature,
   `all a <= SHAPE`. But tfc signatures do not carry bounds and the bound is not
   inferred, so this needs new surface syntax and still an ordering discipline.
3. Local or LUB-based inference (Pierce and Turner, and what Java and C#
   generics do): at a call, solve each variable to the least upper bound of its
   covariant argument occurrences, pinned by any invariant occurrence. A
   restricted constraint solve, reusing `CommonAncestor`, but it still needs a
   variance scan of the signature and a two-phase bind in the composer.

Weighing it for tfc: the input-only cut and the `IF` join already cover the cases
that come up. Passing a child where a parent input is expected works, and pushing
a child into a parent container works too, confirmed, because `VEC-PUSH` takes the
container on top so the variable binds to the container's element type first and
the pushed child widens into it. The gaps that remain are a variable that appears
in several covariant positions fed different subtypes in the wrong order (the
`PAIR2` case, rare in a stack language where one seldom hands two sibling objects
to a single `( a a -- )` word), and contravariant subtyping through a quotation
argument (niche; quotation effects unify invariantly today). Against that, the
full fix is the largest and riskiest remaining v2 change, and a naive join that
ignored variance would be unsound inside `Vector` and `Addr`.

Recommendation: do not build the constraint solver now. Keep the current rule,
that a variable binds to its first (topmost) occurrence and the rest must be
subtypes of it, and document it. If a real program keeps hitting the order
dependence, the proportionate next step is option 3 restricted to variables that
occur only in covariant stack positions: bind such a variable to the LUB of the
provided types with `CommonAncestor`, and leave any variable that also appears
inside a `Vector`, `Addr`, or quotation exact, as it is now. That removes the
`PAIR2` surprise soundly without a general solver, at the cost of a variance scan
over the signature. Full constraint-based subtyping stays out of scope unless the
language grows a need the object model and `IF` join cannot meet.
