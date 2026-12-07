# tfc: Typed Forth Calculator

tfc is a dynamically typed, dual-stack, direct-threaded Forth interpreter with
a cross-compiling metacompiler and a lightweight object system. Values carry a
runtime type tag, arithmetic promotes across numeric types, and definitions are
compiled to a threaded code array.

This manual documents the language as it is (v1). A statically typed successor
is designed separately in [V2-SPEC.md](V2-SPEC.md); v1 stays dynamic.

## Building and running

```
make tfc          # build the interpreter (fpc)
make check        # build and run the torture test suite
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
are reported and the session continues. A script, whether a file argument or
piped on standard input, recovers from ordinary errors but aborts on an unknown
word, so a typo fails the run with status 1 instead of being skipped. The
`INCLUDE` word is stricter: it stops on any error.

The REPL prompts with `ok>` when interpreting and `compiling>` while a
definition is open. Type `BYE` to quit, or send end of input (Ctrl-D). Load a
file from inside a session with `"path" INCLUDE`.

A line is split into whitespace-separated tokens, with double-quoted strings
kept whole. Comments: `\` runs to end of line, and `( ... )` is an inline
comment.

### Bundling a custom tfc

To ship a tfc that boots with your own library of words, bake a Forth source
file into the binary at build time:

```
make tfc LIB=yourlib.fth   # custom tfc with yourlib.fth baked in
make tfc                   # vanilla tfc
```

The library is compiled at startup right after the built-in prelude, so its
words are defined before any file, `-e` snippet, or REPL input runs. The source
stays part of the binary, with no runtime file dependency. To return to a
vanilla build, run `make clean` (which removes the generated include), then
`make tfc`. A library line longer than 255 characters is truncated, so keep
source lines within that; it is the same limit the prelude uses.

### Embedding the engine

The interpreter is a reusable Free Pascal unit, `tfcengine` (`tfcengine.pas`);
`tfc.pas` is a thin command-line front end that embeds it. A larger Pascal
program can do the same:

```pascal
uses tfcengine;
begin
  InitEngine;                 { build dictionary, heap, prelude, baked library }
  RunProtected('2 3 + .');    { evaluate a line; errors are contained, not fatal }
end.
```

The engine raises exceptions rather than calling `Halt`, so the host keeps
control of its own lifecycle. `RunScriptStream` and `RunScriptFile` run whole
scripts. `Eval` runs a multi-line source string with errors contained (returning
a result code, stopping at the first error), and `LoadSource` loads a block of
source, raising on the first error with its line number (and resetting to a
clean top-level state) for a host that wants exceptions.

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

Supply input the same way: assign the `TfcOnInput` hook and the REPL loop (run
with prompts) and the block editors take each line from it, returning `False` to
end input. A host can then drive an interactive session with no stream at all.
You can also supply input without a hook by calling `RunProtected` per line, or
`RunScriptStream` with your own text stream. File reads (`INCLUDE`, loading a
block file) always read the file and ignore the hook.

```pascal
function Feed(out Line: AnsiString): Boolean; { return next line, False to stop }
...
  TfcOnInput := @Feed;
  RunScriptStream(Input, True);  { REPL loop, but lines come from Feed }
```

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

### Saving a session image

`SAVE-IMAGE` writes the current session (every word you have defined since
startup, plus the byte heap they use) to a binary file, and `LOAD-IMAGE` reads
one back. `LOAD-IMAGE` starts from a clean engine, so loading an image is like
restarting tfc with those definitions already present.

```
: SQUARE DUP * ;
42 CONSTANT ANSWER
SAVE-IMAGE work.tfi        \ or:  "work.tfi" SAVE-IMAGE

\ later, in a fresh tfc:
LOAD-IMAGE work.tfi
7 SQUARE .                 \ 49
```

An image is tied to the exact tfc build that wrote it (a fingerprint of the
base dictionary is stored and checked), so an image from a different build, or
a file that is not a tfc image, is rejected. The header is checked before
anything is loaded, so a bad file leaves your current session untouched.

The image covers colon definitions, `CONSTANT`, `VALUE`, `DEFER`, `VARIABLE`,
`BUFFER:`, and plain `CREATE` data. It does not yet cover quotations and
execution-token literals, `CREATE ... DOES>` words, the object system, or user
vocabularies. `SAVE-IMAGE` detects any of these up front and stops with a
message naming the word, without writing a partial file, so an image is always
complete or absent, never half-faithful.

A host gets the same two operations as the `SaveImage` and `LoadImage`
procedures on the unit.

## Values and types

Every stack item is a tagged value. The types are:

- Integer: a 32-bit signed integer. Literals like `42` and `-7`.
- Double: a 64-bit integer. A literal outside the 32-bit range, such as
  `5000000000`, becomes a Double automatically.
- Real: a double-precision float. Literals with a decimal point, such as `2.5`.
- String: text. Literals in double quotes, such as `"hello"`.
- DataAddr: an address into the byte heap, produced by `HERE`, `ALLOC`, a
  `VARIABLE`, and similar.
- CodeAddr: an execution token, produced by `'` and `[: ... ;]`.
- Object: a handle to an instance in the object store, produced by `NEW`.

Comparisons and logical results use Forth flags: true is `-1`, false is `0`.
For branching, a value is false when it is zero, an empty string, a nil
address, or a zero data address, and true otherwise.

### Numeric promotion

Mixed arithmetic promotes to the wider type by rank: Integer is narrower than
Double, which is narrower than Real. For example `5 2.0 *` yields the Real
`10.0`, and `5000000000 2 *` yields a Double.

## Stacks

tfc has a data stack (where values live) and a return stack (used by the engine
for return addresses, loop control, and explicit transfers).

Stack effect comments are written `( before -- after )`, top of stack on the
right.

## Arithmetic and comparison

```
+  ( a b -- a+b )      add, or string concatenation when either side is a string
-  ( a b -- a-b )
*  ( a b -- a*b )
/  ( a b -- a/b )
MOD ( a b -- a%b )
=  ( a b -- flag )     equal (works across types; unlike types compare unequal)
<  ( a b -- flag )     less than
>  ( a b -- flag )     greater than
LSHIFT ( x n -- x<<n ) shift left by n bits
RSHIFT ( x n -- x>>n ) shift right by n bits, zero-filled (logical)
```

From the prelude:

```
ABS ( n -- |n| )       MIN ( a b -- min )     MAX ( a b -- max )
2* ( n -- n*2 )        2/ ( n -- n/2 )
```

`"val=" 42 +` gives `"val=42"`, and `"x" "y" +` gives `"xy"`.

Higher math, all producing Real:

```
SIN  ( n -- r )
COS  ( n -- r )
SQRT ( n -- r )
POW  ( base exp -- r )
```

## Stack manipulation

Primitives:

```
DROP ( a -- )
DUP  ( a -- a a )
SWAP ( a b -- b a )
OVER ( a b -- a b a )
PICK ( ... n -- ... x )   copy the item n deep, 0-based ( 0 PICK = DUP )
ROLL ( ... n -- ... x )   rotate the item n deep to the top ( 1 ROLL = SWAP )
>R   ( a -- )             move to the return stack
R>   ( -- a )             move back from the return stack
R@   ( -- a )             copy the top of the return stack
```

From the prelude (defined in Forth, loaded at startup):

```
NIP ( a b -- b )        TUCK ( a b -- b a b )     2DROP ( a b -- )
2DUP ( a b -- a b a b )  ROT ( a b c -- b c a )    -ROT ( a b c -- c a b )
NEGATE ( n -- -n )       1+ ( n -- n+1 )           1- ( n -- n-1 )
0= ( n -- flag )         0< ( n -- flag )          0> ( n -- flag )
<> ( a b -- flag )       <= ( a b -- flag )        >= ( a b -- flag )
?DUP ( n -- n n | 0 )    duplicate only if non-zero
```

## Strings

```
STRLEN ( s -- n )
CONCAT ( a b -- ab )
SUBSTR ( s start len -- sub )   start is 1-based
>STR  ( x -- s )   convert a value to its string form (in the current base)
>INT  ( s -- n )   parse an integer in the current base (0 if unparseable)
>REAL ( s -- r )   parse a real (always decimal)
```

## Printing and inspection

```
.      ( x -- )    print a value followed by a space
CR     ( -- )      print a newline
.S     ( -- )      print the data stack as <depth> then each value
DEPTH  ( -- n )    the number of items on the data stack
.TYPES ( -- )      show the data stack with type names (non-destructive)
.RTYPES ( -- )     same for the return stack
WORDS  ( -- )      list the dictionary; WORDS <prefix> filters by next token
DUMP   ( addr n -- )   hex dump n bytes of the byte heap
.R     ( n width -- )  print n right-justified in a field of width, signed
U.R    ( u width -- )  the same, unsigned
```

`.R` and `U.R` print in the current base with no trailing space, padding on the
left with spaces to at least width columns.

## Number base

Integers are read and printed in the current radix, held in the `BASE` variable
(decimal at startup). The selectors store into it:

```
DECIMAL  ( -- )    BASE := 10
HEX      ( -- )    BASE := 16
BINARY   ( -- )    BASE := 2
OCTAL    ( -- )    BASE := 8
BASE     ( -- addr )   the radix variable; read with @, set with !
```

Any radix from 2 to 36 is allowed; `36 BASE !` is the same as any other
setting, and digits above 9 use the letters `A` to `Z`.

A single number can override the base with a prefix, regardless of `BASE`:
`#` decimal, `$` hex, `%` binary (as in Forth 2012). A sign may come before or
after the prefix. Prefixes work in literals and in `>INT`.

```
$FF .      \ 255
%1010 .    \ 10
#255 .     \ 255
-$10 .     \ -16
```

```
HEX FF .          \ prints FF   (the literal FF is 255, shown in hex)
255 HEX . DECIMAL \ prints FF   (255 entered in decimal, shown in hex)
BINARY 1010 .     \ prints 1010 (ten)
DECIMAL
```

The base applies to Integer and Double values, in `.`, `.S`, `>STR`, `.R`,
`U.R`, `>INT`, and literal parsing, so `HEX "FF" >INT` is 255 and `>STR` then
`>INT` round-trip. Real numbers always print in decimal, and `>REAL` always
parses decimal, matching standard Forth where float conversion ignores the base.
The hex dumps `DUMP` and `.HEAP` are always hex.

### Pictured numeric output

For custom number formatting there is the classic pictured-output set. It builds
a string right to left between `<#` and `#>`, in the current base. Because tfc
strings are first-class, `#>` yields a string (not the standard address/length
pair), which you print with `.`.

```
<#    ( -- )        begin a conversion, clearing the buffer
#     ( n -- n' )   convert one least-significant digit, leaving the quotient
#S    ( n -- 0 )    convert all remaining digits (at least one)
HOLD  ( char -- )   insert a character into the buffer
SIGN  ( n -- )      prepend a minus sign when n is negative; drop n
#>    ( n -- str )  end the conversion and push the built string
```

`#` and `#S` consume the magnitude, so convert `ABS` and supply the sign with
`SIGN`, giving it the original value saved on the stack:

```
: U.  ( n -- )  <# #S #> . ;                   \ 255 U.  prints 255
: .N  ( n -- )  DUP ABS <# #S SWAP SIGN #> . ;  \ -42 .N  prints -42
: $.  ( cents -- )  <# # # 46 HOLD #S #> . ;    \ 12345 $.  prints 123.45
```

## Defining words

```
: NAME ... ;
```

`:` begins a definition and `;` ends it. Inside a definition, numbers and words
are compiled rather than executed. Example:

```
: SQUARE DUP * ;
5 SQUARE .        \ prints 25
```

`IMMEDIATE` marks the most recently defined word so it runs during compilation
instead of being compiled. `POSTPONE <name>` defers a word: for an immediate
word it compiles that word's compile-time behavior, for a plain word it
compiles a call. These are the tools the prelude uses to build `CASE`.

`RECURSE` compiles a call to the word currently being defined. A word's own name
is not visible in its body (so a redefinition can still refer to the previous
word of that name), so recursion uses `RECURSE`:

```
: FACT DUP 2 < IF DROP 1 ELSE DUP 1 - RECURSE * THEN ;
5 FACT .          \ prints 120
```

## Constants and values

`CONSTANT` names a fixed value. `VALUE` names a value that `TO` can change. A
value holds any type, not just an integer.

```
42 CONSTANT ANSWER
ANSWER .              \ 42

0 VALUE COUNTER
5 TO COUNTER
COUNTER .             \ 5
: BUMP COUNTER 1 + TO COUNTER ;
BUMP BUMP COUNTER .   \ 7
```

`TO` works both at the top level and inside a definition, and is rejected on a
word that is not a `VALUE`. `CONSTANT` and `VALUE` read their value from the
stack, so they run outside a definition.

## Control flow

Conditionals:

```
: ABS DUP 0 < IF 0 SWAP - THEN ;
: SGN DUP 0 < IF DROP -1 ELSE DROP 1 THEN ;
```

Counted loops, with `I` and `J` for the innermost and next-outer loop index:

```
: SUM10 0 11 1 DO I + LOOP ;     \ 0 to 10
: GRID 0 3 0 DO 3 0 DO 1 + LOOP LOOP ;
```

`DO` takes `( limit start -- )` and `LOOP` increments until the index reaches
the limit.

Pre-test loops:

```
: COUNTDOWN BEGIN DUP . 1 - DUP WHILE REPEAT DROP ;
```

`BEGIN` marks the top, `WHILE` consumes a flag and exits when it is false, and
`REPEAT` jumps back to `BEGIN`.

Multi-way selection (from the prelude). `CASE` consumes the selector; a matching
`OF` runs its clause, and the default runs with the selector still on top, which
`ENDCASE` then drops:

```
: CLASSIFY CASE
  1 OF 10 ENDOF
  2 OF 20 ENDOF
  99 SWAP
ENDCASE ;
1 CLASSIFY .      \ 10
5 CLASSIFY .      \ 99
```

## Locals (named arguments)

A `{ ... }` list at the head of a definition binds the top stack items to names,
right to left. A name reads its value and shadows any dictionary word of the
same name. The frame is torn down automatically at `;`.

```
: AVG { a b } a b + 2 / ;
10 20 AVG .       \ 15
```

Locals work with `RECURSE`, each call getting its own frame.

## Quotations

`[: ... ;]` compiles an anonymous word and leaves its execution token on the
stack, for use with `EXECUTE` and higher-order words.

```
: APPLY EXECUTE ;
5 [: 2 + ;] APPLY .          \ 7

: TIMES SWAP 0 DO DUP EXECUTE LOOP DROP ;
3 [: 42 . ;] TIMES           \ prints 42 three times
```

A quotation may contain control flow and may read a local while the defining
word's frame is live. Note: `I` and `J` do not reach an enclosing loop from
inside a quotation, because `EXECUTE` adds a return frame.

## Execution tokens and error handling

```
'       ( "name" -- xt )   look up a word's execution token
[']     ( "name" -- xt )   compile a word's xt as a literal (use in a definition)
EXECUTE ( xt -- )          run an execution token
CATCH   ( xt -- code )     run xt, returning 0 normally or the THROW code
THROW   ( n -- )           raise; unwinds to the nearest CATCH
```

```
: GOOD 42 ;
: BAD 99 THROW ;
' GOOD EXECUTE .       \ 42
' BAD CATCH .          \ 99
' GOOD CATCH .         \ 0
```

`CATCH` only catches an explicit `THROW`. A built-in error, such as division by
zero or running an unset deferred word, is reported at the top level and is not
returned as a code.

## Deferred words

`DEFER` names a word whose behavior is set later with `IS`. The deferred word
runs whatever execution token it currently holds, so a definition can call it
before the target is chosen. This is the tool for hooks and late binding.

```
DEFER GREET
: HELLO 111 ;
' HELLO IS GREET
GREET .                \ 111
[: 999 ;] IS GREET     \ rebind to a quotation
GREET .                \ 999
```

`IS <name> ( xt -- )` points the deferred word at an execution token. It works
at the top level and inside a definition, where it compiles a store, so a word
can install a handler from an xt on the stack:

```
: INSTALL IS GREET ;
' HELLO INSTALL
```

Running a deferred word before `IS` sets it is an error, and `IS` is rejected on
a word that is not a `DEFER`. To compile a fixed target into a definition, use
`[']`:

```
: USE-HELLO ['] HELLO IS GREET ;
```

## Memory

### Byte heap

```
HERE  ( -- addr )     the next free byte-heap address
ALLOT ( n -- )        reserve n bytes
!     ( n addr -- )   store a cell (32-bit integer)
@     ( addr -- n )   fetch a cell
C!    ( b addr -- )   store a byte
C@    ( addr -- b )   fetch a byte
F!    ( r addr -- )   store an 8-byte real
F@    ( addr -- r )   fetch an 8-byte real
+!    ( n addr -- )   add n to the cell at addr
CELLS ( n -- n*4 )    bytes in n cells (a cell is 4 bytes)
CELL+ ( addr -- addr' )   advance one cell
FILL  ( addr n byte -- )  set n bytes at addr to byte
MOVE  ( src dst n -- )    copy n bytes, overlap-safe
CMOVE ( src dst n -- )    copy n bytes, low to high
```

`!` and `@` move integers; use `F!` and `F@` for arrays of reals. Addresses
support byte arithmetic: an address plus or minus an integer is an address (the
offset is in bytes), and one address minus another is the byte distance between
them. `CELL+` steps by a cell, and a record `FIELD` steps by a named offset.

### Named heap variables

```
VARIABLE COUNTER      \ COUNTER pushes its address
42 COUNTER !
COUNTER @ .           \ 42
10 BUFFER: SCRATCH    \ reserve 10 bytes; SCRATCH pushes its address
.VARS                 \ list named heap allocations
```

### CREATE, DOES>, and data-space commas

`CREATE <name>` makes a word that pushes the current data-space address, its
data field. `,` ( n -- ) appends a cell there and `C,` ( b -- ) appends a byte,
so `CREATE` builds tables and buffers.

```
CREATE PRIMES 2 , 3 , 5 , 7 , 11 ,   \ five cells
PRIMES 2 CELLS + @ .                 \ 5
CREATE BUF 100 ALLOT                 \ a 100-byte buffer
```

`DOES>`, used inside a definition, gives the created word a behavior. The code
before `DOES>` runs when the defining word is used (it does the `CREATE` and any
data setup); the code after `DOES>` runs each time the created word is used, with
the data address already on the stack. This is how custom defining words are
built.

```
: CONSTANT CREATE , DOES> @ ;
42 CONSTANT ANSWER
ANSWER .              \ 42

: ARRAY CREATE CELLS ALLOT DOES> SWAP CELLS + ;   \ ( i -- addr )
5 ARRAY SCORES
10 0 SCORES !
0 SCORES @ .          \ 10
```

`CREATE` works at the top level too, but `DOES>` belongs inside a definition.

### Free-list allocator

A separate region in the upper half of the byte heap, with reuse:

```
ALLOC ( size -- addr )
FREE  ( addr -- )      ( also frees an object, see below )
.HEAPMAP ( -- )        show the allocator's blocks
```

## Records

Records are raw-memory aggregates over the byte heap. Each `FIELD` is an
accessor that adds its offset to a base address, and `END-STRUCT` names a size
constant for `ALLOC`.

```
STRUCT
  FIELD CX            \ ( addr -- addr+0 )
  FIELD CY            \ ( addr -- addr+4 )
END-STRUCT COORD      \ COORD pushes the byte size

: SUM COORD ALLOC { p }
  3 p CX ! 4 p CY !
  p CX @ p CY @ + p FREE ;
```

Fields are one cell each, accessed through the byte-heap `!` and `@`. The dot
naming convention is reserved for object accessors. For typed, method-bearing
aggregates, use objects.

## Objects

An object instance is a first-class handle on the stack, held in a value-cell
store, so a field may hold any type. Methods are generic words that dispatch on
the type of the top-of-stack receiver. By convention a method or accessor is
named with a leading dot.

### Defining a type

```
OBJECT POINT
  FIELD .X            \ generates getter .X ( obj -- v ) and setter .X! ( v obj -- )
  FIELD .Y
END-OBJECT
```

`POINT` becomes a word that pushes the type id, consumed by `NEW`.

### Methods

`M: TYPE .selector ... ;` defines a method and attaches it to the type. The
receiver is on top of the stack when a method runs, so accessors that consume it
are paired with `DUP` as needed.

```
M: POINT .area DUP .X SWAP .Y * ;

POINT NEW           \ a zeroed instance on the stack
3 OVER .X!
4 OVER .Y!
DUP .area .         \ 12
FREE
```

### Construction

`NEW` allocates a zeroed instance. If the type defines `.init`, `NEW` runs it as
`( args ... obj -- obj )`, so a constructor can take arguments and set fields.

```
OBJECT CIRCLE
  FIELD .R
END-OBJECT
M: CIRCLE .init { r self } r self .R! self ;
M: CIRCLE .area DUP .R SWAP .R * ;
5 CIRCLE NEW DUP .area . FREE    \ 25
```

### Inheritance

`OBJECT CHILD EXTENDS PARENT ...` derives a type. The child's fields follow the
parent's in memory, so inherited accessors work on a child and a child handle is
usable where a parent is expected. A method defined on the child with a selector
the parent also has overrides it. Dispatch is always on the runtime type, so an
inherited method that calls a selector reaches the child's override (virtual
dispatch).

```
OBJECT SHAPE FIELD .NAME END-OBJECT
M: SHAPE .area 0 SWAP DROP ;
M: SHAPE .scaled DUP .area 2 * SWAP DROP ;
OBJECT BOX EXTENDS SHAPE FIELD .W FIELD .H END-OBJECT
M: BOX .area DUP .W SWAP .H * ;
3 BOX NEW 4 OVER .W! 5 OVER .H! DUP .scaled . FREE   \ 40
```

### Open, sealed, copy, free

A type is open by default, so methods may be attached at any time. `SEALED TYPE`
closes it, after which `M:` on that type is rejected. `COPY ( obj -- obj2 )`
clones an instance, one level deep (string fields are copied, a field holding
another object is shared). `DEEP-COPY ( obj -- obj2 )` clones recursively, so the
result shares no mutable instance with the original; shared substructure stays
shared in the copy and cycles terminate. `=` on two objects is identity: true
only for the same instance, so `OBJ OBJ =` is true but `OBJ COPY OBJ =` is false.
`FREE ( obj -- )` reclaims an instance; the same
`FREE` word also frees byte-heap allocations. Lifetime is manual, but using a
freed object is caught, not silent: a handle to a freed instance (or re-freeing
one, or a stale handle to a slot that a newer object has since reused) is
rejected as a use-after-free rather than reading or corrupting other state.

## Example: vectors and matrices

`linalg.fth` is a worked example of extending the language, built on objects and
the real heap words. A vector or matrix is an object whose header holds the
dimensions and a `.data` field pointing at an `ALLOC`'d block of reals, accessed
with `F!` and `F@`. Load it with `"linalg.fth" INCLUDE`.

```forth
1.0 2.0 3.0 3 >VEC        \ a vector from three scalars
[ 4.0 5.0 6.0 ]           \ the same, as a written literal
3 IDENTITY                \ a 3x3 identity matrix
10.0 20.0 30.0 TRANSLATE  \ a 4x4 translation matrix
1.0 2.0 2 >VEC  2 IDENTITY .apply   \ apply a matrix to a vector
A B .mul                  \ matrix product
U V .dot                  \ dot product
```

It illustrates the two data-literal styles: a count constructor
(`x1 ... xn n >VEC`) that works for computed values, and a `[ ... ]` literal for
written constants, implemented in Forth with `DEPTH` and a mark variable.
Constructors like `IDENTITY` and `TRANSLATE` are ordinary words that allocate
and fill, and operations like `.dot`, `.apply`, and `.mul` are methods that
dispatch on the receiver. Each type has a `.destroy` method that frees the data
block and then the handle, since object `FREE` is one level deep.

## Vocabularies

tfc supports multiple word lists and a search order.

```
VOCABULARY TOOLS      \ create a vocabulary
ALSO TOOLS            \ add it to the search order
DEFINITIONS           \ new definitions go into the top of the order
: HELPER 123 ;
ONLY FORTH            \ reset the search order to just FORTH
```

Also available: `WORDLIST`, `GET-CURRENT`, `SET-CURRENT`, `GET-ORDER`,
`SET-ORDER`, `ORDER`.

## Text editor and blocks

A line buffer for building and running small programs:

```
CLEAR                 \ empty the buffer
"10 20 +" APPEND      \ add a line
"100 +" APPEND
LIST                  \ show the buffer
RUN                   \ evaluate the buffer, leaving its result
"1 +" APPEND
1 "100" INSERT-LINE   \ insert a line
DELETE-LINE           \ remove a line
"DUP +" "DUP *" FIND-REPLACE
"prog.fth" SAVE-BUF
"prog.fth" LOAD-BUF
EDIT                  \ interactive line entry
```

A 64 by 16 screen block editor backed by a file:

```
"screens.blk" BLOCK-FILE
1 LIST-BLOCK
1 EDIT-BLOCK
1 SAVE-BLOCK
1 LOAD-BLOCK
1 EVAL-BLOCK          \ evaluate the block as source
```

## Files

```
"path" INCLUDE        \ read and evaluate a file
OPEN-FILE  ( "name" mode -- handle )   mode 0 read, 1 write, 2 append
READ-LINE  ( handle -- line )
WRITE-LINE ( line handle -- )
CLOSE-FILE ( handle -- )
```

## Metacompiler

The metacompiler cross-compiles a separate, token-threaded target program into
its own image and runs it on a small opcode virtual machine.

### Defining target words

```
T: SQUARE DUP * T;
5 1 T' SQUARE RUN-TARGET .      \ 25
```

`T:` begins a target definition and `T;` ends it. Inside, every token is
compiled into the target image. `T'` returns a target execution token and
`RUN-TARGET ( args ... n xt -- results )` runs it with `n` arguments taken from
the data stack.

The target vocabulary (usable only inside `T: ... T;`):

- Stack and math: `DUP DROP SWAP OVER ROT NIP TUCK 2DUP + - * / MOD NEGATE 1+ 1-`
- Logic and compare: `= < > AND OR XOR`
- Output: `.` `CR` `EMIT` and a `"..."` string literal that prints
- Memory: `@` `!`
- Loops: `TDO ... TLOOP` with `I` and `J`
- Conditionals: `TIF ... TELSE ... TTHEN`
- Pre-test loops: `TBEGIN ... TUNTIL` and `TBEGIN ... TAGAIN`
- Integer literals, and `TPOSTPONE` to force-compile a word

### Stack-effect checking

A target word may declare a stack effect with a `( in -- out )` comment, which
turns on compile-time checking for that word. The checker models stack depth as
opcodes are emitted, requires both arms of `TIF`/`TELSE`/`TTHEN` and each loop
body to stay balanced, and verifies the body matches the declaration at `T;`.
Words with no declaration compile unchecked.

```
T: SUMN ( n -- n ) 0 SWAP 0 TDO I + TLOOP T;
```

### Target data and introspection

```
TVARIABLE V              \ a target variable; V pushes its address in target code
7 TCONSTANT SEVEN        \ a target constant
TCREATE NAME             \ a target header pointing at the current image position
THERE  ( -- taddr )      \ current target image position
TALLOT ( n -- )          \ reserve target bytes
T, ( n -- )              \ emit a cell
TC, ( b -- )             \ emit a byte
T@ ( taddr -- n )        \ read a target cell
T! ( n taddr -- )        \ patch a target cell
TOPCODE <name> ( -- op ) \ the opcode number for a target mnemonic
TWORDS ( -- )            \ list target words
TSEE <name>              \ disassemble a target word
0 64 .THEAP              \ dump a range of the target image
"img.tgt" SAVE-TARGET    \ save the image
"img.tgt" LOAD-TARGET    \ load an image
```

### Extending the target with host macros

`T@`, `T!`, and `TOPCODE` let host code hand-assemble target words. `TMACRO`
marks a host word as a target macro, so it runs during target compilation and
can be used inside `T:` like the built-in control words. This lets new target
control flow be defined in host Forth with no change to the Pascal core.

```
: MIF   TOPCODE ZBRANCH T, THERE 0 T, ;  TMACRO
: MTHEN THERE SWAP T! ;                   TMACRO
T: MABS DUP 0 < MIF 0 SWAP - MTHEN T;
```

A target macro cannot be used inside an effect-checked target word, since the
checker cannot model the opcodes a macro emits directly.

## Testing

`tests/torture.fth` is a self-checking exerciser: each test prints a label and
`PASS` or `FAIL`. `tests/run.sh` runs it through the interpreter and fails the
build on any `FAIL`, error, or unknown word, on a missing completion marker, or
on a non-empty final stack. It also runs small negative fixtures that must be
rejected and recovered from. Run everything with `make check`.
