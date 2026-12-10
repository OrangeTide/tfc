# tfc: Typed Forth Calculator

tfc is a statically typed, dual-stack, direct-threaded Forth interpreter in Free
Pascal. Every definition and every top-level phrase is checked by a
stack-effect type system before it runs: the checker infers each word's effect,
rejects a program whose stacks do not line up, and only then lets the engine
compile and run it. Values still carry a runtime tag, but types are known ahead
of time, so a type error is reported with `TYPE ERROR` instead of surfacing at
runtime.

This manual documents the language as the type gate accepts it. The design
rationale and the road map are tracked in [V2-SPEC.md](V2-SPEC.md). Some engine
features that predate the type system are not yet part of the typed core, so
they are not reachable from typed source; the last section lists them.

## Building and running

```
make tfc          # build the interpreter (fpc)
make check        # build and run the test suites
./tfc             # start the REPL
./tfc file.fth    # run a script file, then exit
./tfc < file.fth  # run a script from standard input
```

### Command line

```
tfc [options] [file ...]
```

File arguments are evaluated in order, then tfc exits. A file argument behaves
the same as piping that file on standard input. With no file and no `-e`, tfc
reads standard input: it starts the REPL at a terminal, or runs the input as a
script when it is piped or redirected (no banner or prompts).

```
-e, --eval STR     evaluate STR (repeatable; runs in order with files)
-i, --interactive  enter the REPL after running files and -e
-q, --quiet        suppress the startup banner
-V, --version      print version and exit
-h, --help         print this help and exit
--                 treat the rest of the arguments as filenames
-                  read standard input at this point
```

Exit status is 1 if a file is missing or an evaluated file or snippet raises an
error, 2 for a bad option, and 0 otherwise. At an interactive terminal, errors
are reported and the session continues. When a phrase or definition faults at
run time, it is rolled back whole, so the data stack is left exactly as it was
before the phrase. A script, whether a file argument or piped on standard input,
recovers from ordinary errors but aborts on a type error or an unknown word, so
a typo fails the run with status 1 instead of being skipped.

The REPL prompts with `ok>` when interpreting and `compiling>` while a
definition is open. Type `BYE` to quit, or send end of input (Ctrl-D).

A line is split into whitespace-separated tokens, with double-quoted strings
kept whole. Comments: `\` runs to end of line, and `( ... )` is an inline
comment. A stack-effect comment `( before -- after )` on a definition is read by
the type checker, not skipped (see Defining words).

## The type gate

Every unit of source, a whole colon definition or one top-level phrase, is run
through the checker before the engine sees it. The checker tracks the type of
each stack item as a program composes word by word, so it catches a mismatch
before anything executes:

```
2 "x" +        \ TYPE ERROR: + mixes Int and String ... (nothing runs)
: BAD DUP ;    \ fine on its own: ( a -- a a )
3 TRUE +       \ TYPE ERROR: there is no TRUE; booleans come from comparisons
```

The gate accepts only the typed core described in this manual. A word outside
it, such as an engine word that was never typed, is reported as an unknown
word and the unit is rejected. The built-in prelude and any baked-in library
load through a path that bypasses the gate, so they may use the full engine; it
is user input, from files, `-e`, or the REPL, that is checked.

Numeric types do not promote implicitly. Mixing `Int` and `Real` in one
operation is an error; convert explicitly with `>REAL` or `>INT`.

## Values and types

The checker works with four value types:

- `Int`: a signed 32-bit integer. Literals like `42` and `-7`. A literal outside
  the 32-bit range is a type error, not a silently widened value.
- `Real`: a double-precision float. Literals with a decimal point, such as `2.5`.
- `Bool`: a truth value, produced by comparisons. It has no literal; there is no
  `TRUE` or `FALSE` word. At runtime a true flag prints as `-1` and false as `0`.
- `String`: text. Literals in double quotes, such as `"hello"`.

Two more types appear in effects but have no literal syntax: `(Addr a)`, an
address into the byte heap whose cell holds an `a` (see Memory), and an object
type named by an `OBJECT` declaration (see Objects). A quotation has the type of
its own stack effect (see Quotations).

A stack-effect annotation may name a compound type, not just a base type or a
one-letter type variable. An address is written with spaced parens as a group,
`( Addr T )`, where `T` is any type, including a variable or another address:
`: FETCH ( ( Addr Int ) -- Int ) @ ;` or, polymorphically,
`: GET ( ( Addr a ) -- a ) @ ;`. A vector is written the same way, `( Vector T )`.
The engine skips the whole annotation as a comment, nested parens included.

A quotation parameter is named by its own stack effect, a nested group with a
`--`: `( a -- )` consumes one element, `( a -- b )` maps one to another. Element
names are shared with the enclosing annotation, so the `a` in
`( ( Vector a ) ( a -- ) -- )` is one element type. Each quotation keeps its own
row, so it stays polymorphic in whatever sits below it on the stack. This lets a
higher-order word declare its contract:

```
: APPLY1 ( a ( a -- b ) -- b ) EXECUTE ;
5 [: 1 + ;] APPLY1 .            \ 6
: WALK ( ( Vector a ) ( a -- ) -- ) VEC-EACH ;
```

An annotation names a quotation's type but does not change how its body is
checked. A body that duplicates a quotation and runs it while keeping a copy on
the stack is still rejected (the row-based check sees the quotation's input
depending on itself). A word that consumes a quotation once, or forwards it to a
primitive like `VEC-EACH`, is fine.

## Stacks and stack effects

tfc has a data stack, where values live, and a return stack, used for return
addresses and for explicit transfers with `>R`/`R>`/`R@`.

A stack effect is written `( before -- after )`, with the top of stack on the
right. The checker is row-polymorphic: an effect names only the items a word
touches, and the untouched rest of the stack carries through. So `DUP` is
`( a -- a a )` for any one type `a`, and it composes over whatever sits below.

## Arithmetic and comparison

```
+   ( a a -- a )       add; a is Int or Real (both sides the same)
-   ( a a -- a )
*   ( a a -- a )
/   ( a a -- a )
MOD ( Int Int -- Int )
```

The four arithmetic operators are overloaded on `Int` and `Real`, resolved from
the operand types. Both operands must be the same numeric type.

```
=   ( a a -- Bool )    equal; works on any one type, both sides the same
<>  ( a a -- Bool )    not equal
<   ( a a -- Bool )    less than
>   ( a a -- Bool )
<=  ( a a -- Bool )
>=  ( a a -- Bool )
```

`=` and `<>` are polymorphic over any single type. The ordering comparisons take
the numeric types. Every comparison yields a `Bool`, which is what `IF` and the
loop conditionals consume.

```
ABS ( Int -- Int )     MIN ( Int Int -- Int )   MAX ( Int Int -- Int )
```

### Conversions

```
>REAL ( Int -- Real )     widen an integer to a real
>INT  ( Real -- Int )     truncate a real to an integer
>STR  ( a -- String )     the string form of any one value
```

```
2 3 + .          \ 5
2.5 4.0 * .      \ 10.0000
5 >REAL 2.0 * .  \ 10.0000
2 3 < .          \ -1   (a true Bool)
```

## Stack manipulation

```
DUP  ( a -- a a )
DROP ( a -- )
SWAP ( a b -- b a )
OVER ( a b -- a b a )
ROT  ( a b c -- b c a )
-ROT ( a b c -- c a b )
NIP  ( a b -- b )
TUCK ( a b -- b a b )
2DUP ( a b -- a b a b )
2DROP ( a b -- )
```

`PICK` and `ROLL` take the depth as an integer literal written immediately
before the word, so the checker knows the exact depth and gives a precise stack
effect. The index counts from zero at the top.

```
0 PICK   \ same as DUP:  ( a -- a a )
1 PICK   \ same as OVER: ( a b -- a b a )
2 PICK   \ ( a b c -- a b c a )
0 ROLL   \ no-op
1 ROLL   \ same as SWAP: ( a b -- b a )
2 ROLL   \ same as ROT:  ( a b c -- b c a )
```

A non-literal index (`DUP PICK`, or an index from a variable) is not part of the
typed core and is rejected.

## Strings

```
STRLEN ( String -- Int )
CONCAT ( String String -- String )   join two strings
SUBSTR ( String Int Int -- String )  substring; start then length, start is 1-based
TYPE   ( String -- )                 print a string exactly, no trailing space
```

String joining uses `CONCAT`; `+` does not join strings in v2. A string literal
is written `"ccc"` and is an ordinary value, so tfc has no `S"` word: the literal
already puts a string on the stack.

```
"ab" "cd" CONCAT .        \ abcd
"abcde" 2 3 SUBSTR .      \ bcd
"hello" STRLEN .          \ 5
```

## Printing

```
.    ( a -- )      print one value, followed by a space
TYPE ( String -- ) print a string exactly, no trailing space
CR   ( -- )        print a newline
```

`.` prints any single value and consumes it. A `Bool` prints as `-1` or `0`, a
`Real` with a fixed number of decimals. `TYPE` is the string-exact counterpart:
it prints the string with no trailing space, so it is the tfc equivalent of
Forth's `."`. There is no `."` parsing word; write `"ccc" TYPE`.

## Number base

The radix for integer input and output lives in the `BASE` variable (2 to 36).
`DECIMAL` `HEX` `BINARY` `OCTAL` set it; `.`, `.R`, `U.R`, `>STR`, and literal
reading all honor it. `>REAL` and real printing stay decimal.

```
BASE ( -- (Addr Int) )   the radix variable, one cell
DECIMAL ( -- )           HEX ( -- )  BINARY ( -- )  OCTAL ( -- )
.R  ( n width -- )        print a signed Int right-justified in a field
U.R ( u width -- )        the unsigned form
```

The input radix is a runtime value, so the checker cannot type a bare
non-decimal literal such as `FF`; it is read as an unknown word. Write a
base-explicit prefix instead, which fixes the radix for that one number
regardless of `BASE`: `#` decimal, `$` hex, `%` binary, with the sign before or
after the prefix.

```
$FF .        \ 255
%1010 .      \ 10
#99 .        \ 99
$-1A .       \ -26
```

Pictured numeric output builds a string digit by digit, honoring `BASE`. The
value to convert sits on the stack across `<#`; `#` emits one digit and `#S` the
rest; `HOLD` inserts a character and `SIGN` a leading `-` for a negative
operand; `#>` ends the conversion and leaves the finished `String`.

```
<#  ( -- )            #  ( n -- n' )        #S ( n -- 0 )
HOLD ( char -- )      SIGN ( n -- )         #> ( n -- String )

-42 DUP ABS <# #S SWAP SIGN #> TYPE   \ -42
```

## Defining words

```
: NAME ( effect ) ... ;
```

`:` begins a definition and `;` ends it. Inside a definition, numbers and words
are compiled rather than run. The checker infers the definition's effect from
its body:

```
: SQUARE DUP * ;
5 SQUARE .        \ 25
```

A stack-effect comment is optional for a straight-line word, where the effect is
inferred. It is required when the body calls itself with `RECURSE`, because the
checker needs a declared effect to compose the self-call against. When a comment
is present, the checker verifies the body matches it.

In an annotation, a lowercase name that is not a type (`n`, `flag`, `a`) is a
type variable, so `( a -- a )` is polymorphic. If the body constrains such a
variable to a concrete type, the stored signature is narrowed to that type: `:
SQ ( n -- n ) DUP * ;` is recorded as `( Int -- Int )`, because `*` forces `n`
to an integer, and `"x" SQ` is then a type error. A variable the body leaves
free stays polymorphic, so `: FIRST ( a b -- a ) DROP ;` keeps `( a b -- a )`.

```
: FACT ( Int -- Int ) DUP 1 > IF DUP 1 - RECURSE * THEN ;
5 FACT .          \ 120
```

The word's own name is not visible inside its body, so a redefinition can still
refer to the previous word of that name; recursion goes through `RECURSE`.

## Constants and values

`CONSTANT` names a fixed value. `VALUE` names a value that `TO` can change. Each
takes the type of the value it is given.

```
42 CONSTANT ANSWER
ANSWER .              \ 42

0 VALUE COUNTER
5 TO COUNTER
COUNTER .             \ 5
: BUMP COUNTER 1 + TO COUNTER ;
BUMP BUMP COUNTER .   \ 7
```

`TO` works at the top level and inside a definition, and is rejected on a word
that is not a `VALUE`. `CONSTANT` and `VALUE` read their value from the stack, so
they run outside a definition.

## Control flow

The control-flow words are compile-mode constructs, so they live inside a
definition. Each branch of a conditional, and each loop body, must agree on the
stack so the effect is well defined whichever way control goes.

Conditionals. `IF` consumes a `Bool`:

```
: CHOOSE ( Bool -- Int ) IF 11 ELSE 22 THEN ;
: POS? ( Int -- Int ) DUP 0 < IF 0 SWAP - THEN ;   \ negate if negative
```

Both arms of an `IF`/`ELSE`/`THEN` must leave the same stack. A single-armed
`IF`/`THEN` must leave the stack unchanged on the path that skips it.

Pre-test loop. `BEGIN` marks the top, `WHILE` consumes a `Bool` and exits when it
is false, and `REPEAT` jumps back to `BEGIN`:

```
: WSUM ( Int -- Int ) 0 SWAP BEGIN DUP 0 > WHILE TUCK + SWAP 1 - REPEAT DROP ;
5 WSUM .          \ 15
```

Post-test loop. `BEGIN ... UNTIL` runs the body at least once and loops back to
`BEGIN` until the body leaves a true `Bool`. The body must leave exactly one
`Bool`:

```
: COUNTDOWN ( Int -- Int ) BEGIN 1 - DUP 0 = UNTIL ;
5 COUNTDOWN .     \ 0
```

Counted loop. `DO` takes `( limit start -- )`; `LOOP` increments the index until
it reaches the limit. `I` is the innermost index and `J` the next one out, each
an `Int`:

```
: DSUM ( Int -- Int ) 0 SWAP 0 DO I + LOOP ;
5 DSUM .          \ 10  (0+1+2+3+4)
```

`I` and `J` read the loop index from a dedicated loop-control stack, separate
from the return stack, so they stay correct even while items are stashed on the
return stack with `>R` inside the loop body (see Return stack).

## Locals (named arguments)

A `{ ... }` list at the head of a definition binds the top data items to names,
right to left, so the last name takes the top. A name reads its bound value and
shadows any dictionary word of the same name. Locals are read-only and
frame-scoped: they live only within the one definition and are gone at `;`.

```
: AVG { a b } a b + 2 / ;
10 20 AVG .       \ 15
```

The checker infers a local's type from what is bound to it, and an annotation
fixes it. A local may be read from inside a quotation while the defining word's
frame is live.

## Quotations

`[: ... ;]` compiles an anonymous body and leaves a value with that body's stack
effect, for use with `EXECUTE` and higher-order words. The checker types a
quotation by its effect, and `EXECUTE` requires the quotation's input to match
the stack beneath it.

```
: APPLY EXECUTE ;            \ ( Int (Int -- Int) -- Int ), inferred
5 [: 2 + ;] APPLY .          \ 7
```

A stack-effect annotation can name a quotation type as a nested group with its
own `--` (see the annotation note near the top), so a higher-order word's
contract can be written out rather than left to inference.

A quotation gets its own return stack and must leave it balanced. It may contain
control flow and may read an enclosing local while that frame is live.

## Execution tokens

`' name` (and `['] name` for the compiled form inside a definition) pushes the
named word's execution token. An xt is typed exactly like a quotation, carrying
that word's stack effect, so `EXECUTE` runs it the same way:

```
5 ' DUP EXECUTE . .      \ 5 5
```

`DEFER name ( in -- out )` declares a word whose behavior is set later. The
stack-effect annotation is required, because a call site is checked against it;
it is written as an ordinary `( ... )` group. `IS name ( xt -- )` points the
deferred word at a token, which must have the declared effect:

```
DEFER GREET ( Int -- Int )
: INC ( Int -- Int ) 1 + ;
' INC IS GREET
4 GREET .                \ 5
```

An xt whose effect does not match is rejected at `IS`. A `DEFER` without an
annotation is rejected, as is `'` applied to a literal or an unknown word.

`>BODY ( xt -- (Addr Int) )` returns the data-field address of a word made by
`CREATE` or `VARIABLE`, so its storage can be read or written through the
address words:

```
VARIABLE V  7 V !
' V >BODY @ .            \ 7
```

The checker accepts any xt as `>BODY`'s input; if the word has no data field the
engine raises at run time rather than returning a bad address.

## Return stack

`>R` moves the data-stack top to the return stack, `R>` moves it back, and `R@`
copies it without removing it. The checker tracks the type stashed by each `>R`,
so the value comes back with its exact type:

```
: NIPMID ( a b c -- a c ) >R DROP R> ;
1 2 3 NIPMID . .         \ 3 1
```

The return stack is scratch space within a single definition, quotation, or
top-level phrase. It must be empty at each of those boundaries, both arms of an
`IF` must leave it the same, and a loop body must leave it unchanged. It may stay
non-empty across a control structure, as in `>R ... DO ... LOOP ... R>`. `R>` or
`R@` on an empty return stack is an error. `I` and `J` are unaffected by the
return stack: the loop index lives on its own control stack, so a `>R` in the
loop body cannot alias it.

## Error handling

`RECOVER` runs a protected quotation and, if it raises a built-in engine error,
runs a handler quotation instead. The two sit on the stack with the protected
one below and the handler on top:

```
RECOVER ( R (R -- S) (R -- S) -- S )
```

Both quotations have the same stack effect, so the program leaves the same
result whether the protected arm succeeds or the handler takes over. The handler
sees the same inputs the protected arm started with, so a caught error can be
retried or defaulted:

```
: RSAFE ( Int Int -- Int ) [: / ;] [: 2DROP -1 ;] RECOVER ;
10 2 RSAFE .      \ 5     (the protected divide succeeds)
10 0 RSAFE .      \ -1    (divide by zero is caught; the handler runs)
```

`RECOVER` catches the engine's own errors, such as division by zero or a
use-after-free, which are otherwise fatal to the phrase. Its handler does not
see why it ran.

`RECOVER-WHY ( R (R -- S) (R String -- S) -- S )` is the same, except it hands
the handler the error message on top of the restored stack. The message is the
same text an uncaught error would print, whichever error fired, so the handler
can report or branch on the reason:

```
: DIV-DIAG ( Int Int -- Int )
  [: DUP 0 = "zero divisor" ?ABORT / ;]
  [: TYPE CR 2DROP -1 ;] RECOVER-WHY ;
10 0 DIV-DIAG .   \ prints "zero divisor", then -1
```

`ABORT ( -- )` raises such an error on purpose, so your own code can signal a
failure that a surrounding `RECOVER` catches. It never returns, so the checker
lets it stand in for any stack: write `flag IF ABORT THEN` to abort on a
condition, or use it as the failing arm of a choice. With no `RECOVER` around
the call, an `ABORT` is reported at the top level like any other engine error.

`?ABORT ( flag String -- )` aborts with a message when the flag is true, and
otherwise drops both and continues. The message is a first-class string, so it
can be built at run time rather than fixed as literal text:

```
: SAFE-DIV ( Int Int -- Int ) [: OVER 0 = "div by zero" ?ABORT / ;] [: 2DROP -1 ;] RECOVER ;
10 0 SAFE-DIV .   \ -1   (the zero check aborts with its message; the handler runs)
: CHECK ( Int -- Int ) DUP 0 < "negative: " ROT >STR CONCAT ?ABORT ;
```

With no `RECOVER` around the call, the message surfaces at the top level, for
example `ERROR: div by zero`. A plain `ABORT ( -- )` is the no-message form: it
never returns, so the checker lets it stand in for any stack. Write `flag IF
ABORT THEN` to abort on a condition, or use it as the failing arm of a choice.

tfc has no `THROW`/`CATCH` pair. Such a pair would change the stack shape by
success or failure; `ABORT` diverges instead, and `RECOVER`'s matched arms do
the catching.
Because strings are first-class, tfc also has no `ABORT"` parsing word: the
message is an ordinary string on the stack.

## Memory

Addresses are typed as `(Addr a)`: fetching yields an `a`, storing takes one.
Address arithmetic is byte-granular, matching the runtime.

A cell holds one 4-byte integer, so `@` and `!` accept only an element that fits
a cell: an `Int`, a `Bool`, or an address. A `Real` is eight bytes and a
`String`, quotation, object, or vector is a tagged handle, so `@`/`!` reject it
rather than truncate it silently. Store a real with `F!`/`F@`, or convert to an
`Int` first with `>INT` when a narrowing store is what you mean.

```
@     ( (Addr a) -- a )       fetch a cell (a fits a cell: Int, Bool, or Addr)
!     ( a (Addr a) -- )       store a cell (a fits a cell)
+!    ( Int (Addr Int) -- )   add to an integer cell
C@    ( (Addr a) -- Int )     fetch a byte
C!    ( Int (Addr a) -- )     store a byte
F@    ( (Addr a) -- Real )    fetch an 8-byte real
F!    ( Real (Addr a) -- )    store an 8-byte real
CELLS ( Int -- Int )          bytes in n cells (a cell is 4 bytes)
CELL+ ( (Addr a) -- (Addr a) ) advance one cell
```

`+` and `-` do byte address arithmetic: an address plus or minus an `Int` is an
address, and one address minus another of the same element type is the `Int`
byte distance.

### Heap variables

`VARIABLE` names a cell whose word pushes its address, type `( -- (Addr Int) )`.
`BUFFER:` reserves a block of bytes and names its address.

```
VARIABLE COUNTER
42 COUNTER !
5 COUNTER +!
COUNTER @ .           \ 47

8 BUFFER: SCRATCH     \ 8 bytes; SCRATCH pushes its address
2.5 SCRATCH F!
SCRATCH F@ .          \ 2.5000
```

### CREATE, DOES>, and data-space commas

`CREATE <name>` makes a word that pushes its data-space address. `,` appends a
cell there and `C,` appends a byte, so `CREATE` builds tables; `ALLOT` reserves
space.

```
CREATE PRIMES 2 , 3 , 5 , 7 , 11 ,
PRIMES 2 CELLS + @ .                 \ 5
```

`DOES>`, inside a definition, gives the created word a run-time behavior. The
code before `DOES>` runs when the defining word is used and does the `CREATE`;
the code after runs each time a created word is used, with its data address
already on the stack. The checker infers the created word's effect from the
`DOES>` part:

```
: MYCONST CREATE , DOES> @ ;          \ makes ( -- Int ) words
42 MYCONST THE-ANSWER
THE-ANSWER .                          \ 42

: ARR CREATE CELLS ALLOT DOES> SWAP CELLS + ;   \ makes ( Int -- (Addr Int) )
5 ARR SCORES
99 2 SCORES !
2 SCORES @ .                          \ 99
```

## Introspection

Three words inspect the dictionary and memory for interactive development. They
pass through the type gate but are neutral on the data stack, so they do not
compose into typed phrases the way ordinary words do.

`WORDS` lists the dictionary, newest first, grouped by word list. A name prefix
after it restricts the listing to words that start with that prefix.

```
WORDS                 \ every word
WORDS SW              \ only words starting with SW
```

`SEE <name>` shows how a word is built. A colon definition is decompiled to an
indexed listing of its body, one cell per line, with each literal, call, and
branch target shown. A branch prints the cell index it jumps to. Other kinds of
word report their nature and current value.

```
: SQUARE DUP * ;
SEE SQUARE
: SQUARE
     0: DUP
     1: *
;

5 CONSTANT FIVE
SEE FIVE              \ FIVE is a CONSTANT = 5
```

`DUMP ( (Addr a) Int -- )` prints a byte range as a hex-and-ASCII grid, starting
at the address and running for the given count.

```
VARIABLE COUNTER
COUNTER 4 DUMP
```

## Objects

An object is a first-class handle on the stack, held in a value-cell store, so a
field may hold any type. A type is nominal: it has a name, typed fields, and
methods that dispatch on the receiver type. By convention a method or accessor
is named with a leading dot.

### Defining a type

A type lists its fields, each with its own type in a `( Type )` group:

```
OBJECT POINT
  FIELD .X ( Int )     \ getter .X ( obj -- Int ), setter .X! ( Int obj -- )
  FIELD .Y ( Int )
END-OBJECT
```

`POINT` becomes a word that pushes the type, consumed by `NEW`. Each field
generates a getter `.sel` and a setter `.sel!`, both consuming the receiver.

A type name acts as a constructor only immediately before `NEW`. If it shares a
name with an existing word, that word still works everywhere else: a type named
`BASE` does not hide the core `BASE` variable, and `BASE NEW` still builds an
instance. The same holds for a field or method selector that shares a name with
a core word, such as a field `.r` beside the core `.R`: the receiver on the stack
decides which runs.

### Methods

`M: TYPE .selector ... ;` attaches a method, defined after `END-OBJECT`. The
receiver arrives on top of the stack; bind it with a local, usually `{ self }`.
There is no `SELF` word.

```
M: POINT .area { self } self .X self .Y * ;

POINT NEW
3 OVER .X!
4 OVER .Y!
DUP .area .         \ 12
```

A selector consumes its receiver and dispatches at compile time on the static
object type on top of the stack. A receiver that is not a known object type is a
type error.

### Construction

`NEW` makes a zeroed instance. If the type defines `.init`, `NEW` runs it, so a
constructor can take arguments and set fields. By convention `.init` ends with
the receiver so it returns the new object.

```
OBJECT CIRCLE
  FIELD .RAD ( Int )
END-OBJECT
M: CIRCLE .init { r self } r self .RAD! self ;
M: CIRCLE .area { self } self .RAD self .RAD * ;
5 CIRCLE NEW .area .      \ 25
```

### Inheritance

`OBJECT CHILD EXTENDS PARENT ...` derives a type. The child's fields follow the
parent's, so inherited getters and methods work on a child handle. A method
defined on the child with a selector the parent also has overrides it. Because
dispatch picks the method by the receiver's runtime type while the checker types
a selector by its static type, an override must be equal to or more general than
the one it replaces. Returning a different type, or pinning a polymorphic method
to a concrete one, is rejected at `M:`.

```
OBJECT POINT3 EXTENDS POINT
  FIELD .Z ( Int )
END-OBJECT
POINT3 NEW 7 OVER .Y! DUP .Y .       \ 7, an inherited field
```

A method that returns its receiver reports the type it was called on, not the
type it was defined on. So an inherited `Self`-returning `.init` yields the
child, and child-only selectors stay usable on the result:

```
OBJECT PARENT
  FIELD .A ( Int )
END-OBJECT
M: PARENT .init { v self } v self .A! self ;
OBJECT SUB EXTENDS PARENT
  FIELD .B ( Int )
END-OBJECT
5 SUB NEW 9 OVER .B! DUP .A . .B .   \ 5 9  (.A set by the inherited .init)
```

### SUPER

`SUPER .selector` calls the parent type's method on the current receiver,
bypassing this type's override. It is valid only inside a method body and binds
statically to the parent of the type being defined, not the receiver's runtime
type, so a child method can extend the parent's behavior without recursing into
itself. The common use is a child `.init` chaining to the parent's.

```
M: SUB .init { v self } v self SUPER .init 7 SWAP .B! self ;
5 SUB NEW DUP .A . .B .              \ 5 7  (parent .init set .A, then .B=7)
```

### Sealing

A type is open by default, so methods may be attached at any time. `SEALED TYPE`
closes it, after which `M:` on that type is rejected.

### Subtyping

A child object is accepted where a parent type is expected, so a word written
against a parent works on any descendant:

```
OBJECT SHAPE FIELD .NAME ( Int ) END-OBJECT
OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT
: NAME-OF ( SHAPE -- Int ) .NAME ;
BOX NEW NAME-OF .      \ a BOX is accepted where a SHAPE is expected
```

Subtyping applies only when a value is consumed as a word input, and only one
direction: a parent is never accepted where a child is required, and a sibling
type is never accepted. Widening fixes the value at the declared parent type, so
the result of such a word is typed as the parent, and a child-only selector on
that result is rejected. The two arms of an `IF` join to their nearest common
object ancestor: a `BOX` arm and a `SHAPE` arm leave a `SHAPE`, and two siblings
leave their shared parent. The result is typed at that ancestor, so a child-only
selector on it is rejected, and arms with no common ancestor are still a type
error. Subtyping through a type variable or a quotation argument is not supported
in this cut.

### Generic types

A type may take type parameters. Name them in a parenthesized head, then use a
parameter name wherever a field type is expected:

```
OBJECT ( Pair a b )
  FIELD .fst ( a )
  FIELD .snd ( b )
END-OBJECT
M: Pair .init { f s self } f self .fst! s self .snd! self ;
42 "hi" Pair NEW DUP .fst . .snd .     \ 42 hi
```

Each instance carries its own arguments. `NEW` makes an instance whose arguments
are fixed by `.init` and by how the result is used, so `42 "hi" Pair NEW` has
type `(Pair Int String)` and `.fst` on it yields `Int`. Two instances at
different arguments are different types: `(Box Int)` and `(Box String)` do not
unify. The arguments are invariant, with no subtyping between them, and a generic
type has no parent (no `EXTENDS`). The parameters are erased at run time; an
instance is an ordinary object whose field cells hold whatever the arguments
resolve to.

An applied type is written the same way in an annotation, with spaces around the
parentheses:

```
: swap-fst ( ( Pair a b ) ( Pair a b ) -- ) 2DROP ;
```

The argument count in an annotation must match the type's parameter count.

## Vectors

`Vector a` is a growable array, generic over its element type. One container type
serves every element: the element type is tracked by the checker and erased at
run time, so a vector holds `Int`, `String`, an object, or whatever `a` resolves
to, with no per-type boilerplate. The words:

```
VEC-NEW  ( -- ( Vector a ) )           a fresh empty vector
VEC-PUSH ( a ( Vector a ) -- )         append an element
VEC-AT   ( ( Vector a ) Int -- a )     read element at an index
VEC-SET  ( ( Vector a ) Int a -- )     overwrite element at an index
VEC-LEN  ( ( Vector a ) -- Int )       current length
VEC-POP  ( ( Vector a ) -- a )         remove and return the last element
VEC-EACH ( ( Vector a ) ( a -- ) -- )  run a quotation once per element
```

`VEC-POP` shrinks the vector by one and returns the removed element. It is the
dual of `VEC-PUSH`. Popping an empty vector is a runtime error.

`VEC-EACH` applies a quotation to each element in order, oldest first. The
quotation consumes one element and leaves the rest of the stack unchanged, so a
typical callback reads the element and updates a `VALUE` or prints it:

```
0 VALUE TOTAL
: ADD ( Int -- ) TOTAL + TO TOTAL ;
V3 [: ADD ;] VEC-EACH    \ TOTAL is now 30
```

```
: V3 ( -- ( Vector Int ) ) VEC-NEW 10 OVER VEC-PUSH 20 OVER VEC-PUSH ;
V3 VEC-LEN .          \ 2
V3 1 VEC-AT .         \ 20
```

The element type is fixed by use. A fresh `VEC-NEW` has an undetermined element;
the first `VEC-PUSH` (or an annotation like `( Vector Int )`) pins it, and after
that a value of a different type is a type error. A vector is mutable, so its
element type is invariant: a `Vector BOX` is not a `Vector SHAPE`, even though a
`BOX` is a `SHAPE`, because a stored child could be read back where a parent was
promised, or a parent written where a child is required.

`VEC-AT` and `VEC-SET` raise a runtime error on an index outside `0 .. len-1`,
which `RECOVER` can catch.

A vector cannot be captured by `CONSTANT` or `VALUE` while its element type is
still undetermined. The binding would name one container but let each use pick a
fresh element type, so the same vector could be written and read at different
types. Give it a determined element first, or keep it on the stack and pass it
as an argument. Stacks, queues, and the like are built from `Vector` as ordinary
word definitions.

### Higher-order vector words

`VEC-NEW` plus a counted loop and the `VEC-*` words express map, filter, and
reduce as ordinary definitions, so they are library recipes rather than built in.
Map and filter return a new vector; reduce folds to a single value. Copy the ones
you need, or bake them in with `make tfc LIB=yourlib.fth`.

```
: VEC-MAP ( ( Vector a ) ( a -- b ) -- ( Vector b ) )
  { v q } VEC-NEW
  v VEC-LEN 0 DO  v I VEC-AT  q EXECUTE  OVER VEC-PUSH  LOOP ;

: VEC-FILTER ( ( Vector a ) ( a -- Bool ) -- ( Vector a ) )
  { v q } VEC-NEW
  v VEC-LEN 0 DO  v I VEC-AT  DUP q EXECUTE
    IF OVER VEC-PUSH ELSE DROP THEN  LOOP ;

: VEC-REDUCE ( ( Vector a ) b ( b a -- b ) -- b )
  { v acc q } acc
  v VEC-LEN 0 DO  v I VEC-AT  q EXECUTE  LOOP ;
```

```
V3 [: 1 + ;] VEC-MAP 1 VEC-AT .        \ 21
V3 [: 15 > ;] VEC-FILTER VEC-LEN .     \ 2
V3 0 [: + ;] VEC-REDUCE .              \ 60
```

The one idiom to notice: each reads the mapping or folding quotation from the
local `q` on every pass. A quotation kept on the data stack across `EXECUTE` is
rejected, because its input stack would then contain itself (a recursive stack).
Reading it from a local is a fresh consume each pass, so the loop type-checks.
`VEC-REDUCE` names the accumulator, the quotation result, and the return all `b`,
so the fold stays one type throughout.

## Bundling a custom tfc

To ship a tfc that boots with your own library of words, bake a Forth source
file into the binary at build time:

```
make tfc LIB=yourlib.fth   # custom tfc with yourlib.fth baked in
make tfc                   # vanilla tfc
```

The library loads at startup right after the built-in prelude, so its words are
defined before any file, `-e` snippet, or REPL input runs. The source stays part
of the binary, with no runtime file dependency. To return to a vanilla build,
run `make clean` (which removes the generated include), then `make tfc`. A
library line longer than 255 characters is truncated, so keep source lines within
that; it is the same limit the prelude uses.

Unlike the prelude, a baked library is loaded through the type gate, so its words
enter the checker's context and are callable from gated v2 source and usable in
later definitions. A baked library must therefore be valid v2: a line the gate
rejects (for example one using a word outside the typed core) stops the boot with
an error naming it, rather than defining a word the gate cannot see. Build the
bake path test with `make check-bake`.

## Embedding the engine

The interpreter is a reusable Free Pascal unit, `tfcengine` (`tfcengine.pas`);
`tfc.pas` is a thin command-line front end that embeds it. A larger Pascal
program can do the same:

```pascal
uses tfcengine;
begin
  InitEngine;                 { build dictionary, heap, prelude, baked library }
  RunProtected('2 3 + .');    { gate, then evaluate a line; errors are contained }
end.
```

`RunProtected` runs a line through the type gate and then the engine, with
errors contained rather than fatal. The engine raises exceptions rather than
calling `Halt`, so the host keeps control of its own lifecycle.
`RunScriptStream` and `RunScriptFile` run whole scripts. `Eval` runs a
multi-line source string with errors contained, stopping at the first error, and
`LoadSource` loads a block of source, raising on the first error with its line
number for a host that wants exceptions.

`ResetEngine` returns the engine to its freshly-initialized state, dropping every
user definition so a long-running host can start a clean session; the built-in
words, the prelude, and any baked-in library remain. `ShutdownEngine` is the
same, for a host that is finished with the engine.

To capture everything the engine prints, assign the `TfcOnOutput` hook. It
receives each chunk of output as the engine emits it; while it is set, nothing
goes to standard output. Clear it (set it to `nil`) to send output back to the
terminal.

```pascal
var Captured: AnsiString = '';
procedure Grab(const Chunk: AnsiString); begin Captured := Captured + Chunk; end;
begin
  InitEngine;
  TfcOnOutput := @Grab;       { capture into a buffer, a GUI, a log... }
  RunProtected('11 22 + .');  { "33 " is appended to Captured, not printed }
end.
```

Supply input the same way: assign the `TfcOnInput` hook and the REPL loop and the
block editors take each line from it, returning `False` to end input. A host can
then drive an interactive session with no stream at all. You can also supply
input without a hook by calling `RunProtected` per line, or `RunScriptStream`
with your own text stream.

A host can also run a word by name and exchange values with the stack directly,
without a line of source. `ExecuteWord` runs a word (returning `False` for an
unknown name); `TfcPushInt`, `TfcPushReal`, and `TfcPushString` push values, and
`TfcPopInt`, `TfcPopReal`, and `TfcPopString` pop them. `TfcStackDepth`,
`TfcTopKind`, and `TfcClearStack` inspect and drain the stack.

```pascal
begin
  InitEngine;
  RunProtected(': SQUARE DUP * ;');
  TfcPushInt(9);
  ExecuteWord('SQUARE');
  WriteLn(TfcPopInt);           { 81 }
end.
```

## Session images

`SaveImage` writes the current session (every word defined since startup, plus
the byte heap they use) to a binary file, and `LoadImage` reads one back.
`LoadImage` starts from a clean engine, so loading an image is like restarting
tfc with those definitions already present. These are host operations on the
unit; the matching Forth words are not in the typed core, so they are driven by
an embedding host rather than from gated source.

An image is tied to the exact tfc build that wrote it (a fingerprint of the base
dictionary is stored and checked), so an image from a different build, or a file
that is not a tfc image, is rejected. The header is checked before anything is
loaded, so a bad file leaves the current session untouched.

The image covers colon definitions, `CONSTANT`, `VALUE`, `VARIABLE`, `BUFFER:`,
and plain `CREATE` data. It does not yet cover quotations, `CREATE ... DOES>`
words, or the object system. `SaveImage` detects any of these up front and stops
with a message naming the word, without writing a partial file, so an image is
always complete or absent, never half-faithful.

## Not yet in the typed core

A few engine features remain outside the typed core, so they are not reachable
from typed source. They are deferred, kept in the engine pending a decision or
design, and tracked in [V2-SPEC.md](V2-SPEC.md):

- A `CATCH`/`THROW` pair. tfc raises with `ABORT`/`?ABORT` and catches with
  `RECOVER` instead (see Error handling). This is a design choice, not a gap.
- Implicit numeric promotion; tfc requires explicit `>REAL`/`>INT`.
- The memory-management words: the free-list allocator (`ALLOC`/`FREE`) and
  object `COPY`/`DEEP-COPY`/`FREE`, pending a v2 memory model. `FREE` is shared
  between the two, so they move together.
- Vocabularies (`VOCABULARY`/`ALSO`/`ONLY`/`DEFINITIONS`/`ORDER`), pending the
  modules question.
- File loading (`INCLUDE`) and the binary session image (`SAVE-IMAGE`/
  `LOAD-IMAGE`), which both need the gate to check the source or state they
  bring in.
- Byte-heap raw-memory ops (`HERE`/`FILL`/`MOVE`/`CMOVE`).
- Object subtyping through a type variable or a quotation argument; the direct
  input case and the `IF`-arm common-ancestor join are supported (see Subtyping).

Raw-memory records (`STRUCT`), the line and block editors, and the dynamic
predecessor language have been removed; objects are the record story, and the
editors were interactive dev tools with no place in the typed surface. They
remain in git history (the predecessor at the `v0.1.0` tag).

## Testing

`make check` builds the binaries and runs the suites: the engine smoke test
through the gate against `tfc` (`tests/run2.sh`), the runtime-fault rollback
tests (`tests/faults.sh`), and the standalone type-checker suite (`tctest`). See
`tests/torture2.fth` for a worked set of valid phrases.
