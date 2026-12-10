\ v2 engine smoke test. Every line is valid under the v2 static type gate: it
\ uses only typed-core words, booleans come from comparisons (not truthy ints),
\ and string joins use CONCAT (not +). It also runs on the engine runtime. Each
\ check prints "ok " on success and "BAD " on failure; run2.sh fails the build
\ on any BAD, ERROR, TYPE ERROR, or unknown word. Runs against the live tfc.

: T? ( flag -- ) IF "ok " . ELSE "BAD " . THEN ;

\ integer arithmetic
2 3 + 5 = T?
10 3 - 7 = T?
6 7 * 42 = T?
20 4 / 5 = T?
17 5 MOD 2 = T?
-8 ABS 8 = T?
3 9 MIN 3 = T?
3 9 MAX 9 = T?

\ real arithmetic
2.5 4.0 * 10.0 = T?
9.0 3.0 / 3.0 = T?

\ comparisons produce booleans; equality is polymorphic
5 5 = T?
2 3 < T?
9 4 > T?
5 5 <= T?
5 5 >= T?
5 6 <> T?
"ab" "ab" = T?
"ab" "cd" <> T?

\ stack shuffles
1 2 SWAP 1 = T?
1 2 DROP 1 = T?
7 DUP = T?
1 2 OVER 1 = T?
1 2 3 ROT 1 = T?
1 2 NIP 2 = T?

\ control flow lives inside a word (IF is compile-mode only)
: CHOOSE ( flag -- n ) IF 11 ELSE 22 THEN ;
5 3 > CHOOSE 11 = T?
5 2 < CHOOSE 22 = T?

\ colon definitions, loops, recursion
: SQ ( n -- n ) DUP * ;
6 SQ 36 = T?
: WSUM ( n -- s ) 0 SWAP BEGIN DUP 0 > WHILE TUCK + SWAP 1 - REPEAT DROP ;
5 WSUM 15 = T?
: DSUM ( n -- s ) 0 SWAP 0 DO I + LOOP ;
5 DSUM 10 = T?
: FAC ( n -- n ) DUP 1 > IF DUP 1 - RECURSE * THEN ;
5 FAC 120 = T?

\ strings and conversions
"abc" STRLEN 3 = T?
"ab" "cd" CONCAT "abcd" = T?
"abcde" 2 3 SUBSTR "bcd" = T?
5 >STR "5" = T?
5 >REAL 5.0 = T?
2.9 >INT 2 = T?

\ memory and defining words
VARIABLE V
42 V ! V @ 42 = T?
5 V +! V @ 47 = T?
3 CELLS 12 = T?
\ compound-type annotation: a word can name ( Addr T ) in its signature, and the
\ engine skips the nested-paren comment whole
: FETCH ( ( Addr Int ) -- Int ) @ ;
99 V ! V FETCH 99 = T?
100 CONSTANT HUNDRED
HUNDRED 100 = T?
"tag" CONSTANT LABEL
LABEL STRLEN 3 = T?
0 VALUE CT
5 TO CT
CT 5 = T?
CT 1 + TO CT
CT 6 = T?

\ CREATE, DOES>, and data-space commas
CREATE TBL 10 , 20 , 30 ,
TBL @ 10 = T?
TBL 2 CELLS + @ 30 = T?
: MYCONST CREATE , DOES> @ ;
42 MYCONST ANSWER
ANSWER 42 = T?
: ARR CREATE CELLS ALLOT DOES> SWAP CELLS + ;
5 ARR SCORES
99 2 SCORES !
2 SCORES @ 99 = T?

\ generic vector: one container, parametric over its element type. Int elements,
\ index, length, and in-place set.
: V3 ( -- ( Vector Int ) ) VEC-NEW 10 OVER VEC-PUSH 20 OVER VEC-PUSH 30 OVER VEC-PUSH ;
V3 VEC-LEN 3 = T?
V3 1 VEC-AT 20 = T?
V3 DUP 1 99 VEC-SET 1 VEC-AT 99 = T?
\ the same container holds managed values (strings) with no change
: VS ( -- ( Vector String ) ) VEC-NEW "a" OVER VEC-PUSH "b" OVER VEC-PUSH ;
VS 0 VEC-AT "a" = T?
VS VEC-LEN 2 = T?
\ VEC-POP removes and returns the last element; VEC-EACH runs a quotation once
\ per element (here summing into a VALUE accumulator)
V3 VEC-POP 30 = T?
V3 DUP VEC-POP DROP VEC-LEN 2 = T?
0 VALUE VACC
: VADD ( Int -- ) VACC + TO VACC ;
V3 [: VADD ;] VEC-EACH VACC 60 = T?
\ nested quotation types in annotations: a higher-order word can name a
\ quotation parameter in its signature. WALK forwards to VEC-EACH; APPLY1
\ applies a one-in/one-out quotation to a value.
: WALK ( ( Vector a ) ( a -- ) -- ) VEC-EACH ;
0 TO VACC
V3 [: VADD ;] WALK VACC 60 = T?
: APPLY1 ( a ( a -- b ) -- b ) EXECUTE ;
5 [: 1 + ;] APPLY1 6 = T?
"hi" [: STRLEN ;] APPLY1 2 = T?

\ higher-order vector words as library recipes (see tfc.md), each reading the
\ quotation from a local so it is consumed once per pass, not kept on the stack
: VEC-MAP ( ( Vector a ) ( a -- b ) -- ( Vector b ) ) { v q } VEC-NEW v VEC-LEN 0 DO v I VEC-AT q EXECUTE OVER VEC-PUSH LOOP ;
: VEC-FILTER ( ( Vector a ) ( a -- Bool ) -- ( Vector a ) ) { v q } VEC-NEW v VEC-LEN 0 DO v I VEC-AT DUP q EXECUTE IF OVER VEC-PUSH ELSE DROP THEN LOOP ;
: VEC-REDUCE ( ( Vector a ) b ( b a -- b ) -- b ) { v acc q } acc v VEC-LEN 0 DO v I VEC-AT q EXECUTE LOOP ;
V3 [: 1 + ;] VEC-MAP 1 VEC-AT 21 = T?
V3 [: 15 > ;] VEC-FILTER VEC-LEN 2 = T?
V3 0 [: + ;] VEC-REDUCE 60 = T?

\ typed return stack: >R R> R@
: NIPMID ( a b c -- a c ) >R DROP R> ;
1 2 3 NIPMID 3 = T? 1 = T?
: RDUP ( n -- n n ) >R R@ R> ;
5 RDUP + 10 = T?
: RID ( s -- s ) >R R> ;
"hi" RID STRLEN 2 = T?
: GACROSS ( n -- n ) >R 3 0 DO LOOP R> ;
7 GACROSS 7 = T?
\ the loop index has its own control stack: a >R in the body cannot alias I, so
\ the sum of indices is 0+1+2+3 (6), not 4 copies of the stashed 99
: ISUM ( Int -- Int ) 0 SWAP 0 DO 99 >R I + R> DROP LOOP ;
4 ISUM 6 = T?

\ named locals { ... }
: AVG { a b } a b + 2 / ;
10 20 AVG 15 = T?
: SUB2 { a b } a b - ;
7 3 SUB2 4 = T?
: SLEN { s } s STRLEN ;
"hello" SLEN 5 = T?

\ post-test loop (BEGIN/UNTIL)
: COUNTDOWN ( Int -- Int ) BEGIN 1 - DUP 0 = UNTIL ;
5 COUNTDOWN 0 = T?

\ RECOVER: success runs the protected arm, failure runs the handler. The
\ handler sees the same inputs, so a caught divide-by-zero still yields a value.
: RSAFE ( Int Int -- Int ) [: / ;] [: 2DROP -1 ;] RECOVER ;
10 2 RSAFE 5 = T?
10 0 RSAFE -1 = T?

\ ABORT raises a catchable error. A guarded abort inside the protected arm of
\ RECOVER runs the handler, so a domain check (not just an engine fault) can
\ fall through to a default. SAFE-DIV aborts on a zero divisor.
: SAFE-DIV ( Int Int -- Int ) [: DUP 0 = IF ABORT THEN / ;] [: 2DROP -1 ;] RECOVER ;
10 2 SAFE-DIV 5 = T?
10 0 SAFE-DIV -1 = T?
\ ?ABORT carries a string message (here a literal); TYPE prints a string exactly.
\ The guarded divide aborts with its message, caught by the handler.
: SAFE-DIV2 ( Int Int -- Int ) [: OVER 0 = "div by zero" ?ABORT / ;] [: 2DROP -1 ;] RECOVER ;
10 0 SAFE-DIV2 -1 = T?
10 2 SAFE-DIV2 5 = T?
\ RECOVER-WHY hands the error message to the handler. Here the handler keeps the
\ message as the result in a String VALUE, so the test can check it was passed.
"none" VALUE LAST-ERR
: DIV-DIAG ( Int Int -- Int ) [: DUP 0 = "zero divisor" ?ABORT / ;] [: TO LAST-ERR 2DROP -1 ;] RECOVER-WHY ;
10 2 DIV-DIAG 5 = T?
10 0 DIV-DIAG -1 = T?
LAST-ERR "zero divisor" = T?

\ objects: OBJECT/FIELD ( Type )/END-OBJECT, M: receiver-on-stack + { self },
\ NEW, .init, EXTENDS inheritance
OBJECT POINT FIELD .X ( Int ) FIELD .Y ( Int ) END-OBJECT
M: POINT .area { self } self .X self .Y * ;
POINT NEW 3 OVER .X! 4 OVER .Y! DUP .area 12 = T? DROP
OBJECT CIRCLE FIELD .RAD ( Int ) END-OBJECT
M: CIRCLE .init { r self } r self .RAD! self ;
5 CIRCLE NEW .RAD 5 = T?
OBJECT POINT3 EXTENDS POINT FIELD .Z ( Int ) END-OBJECT
POINT3 NEW 7 OVER .Y! DUP .Y 7 = T? DROP
POINT3 NEW 9 OVER .Z! .Z 9 = T?

\ self-return re-typing: an inherited Self-returning .init yields the child, so
\ a child-only field is reachable on the result of NEW
OBJECT PARENT FIELD .A ( Int ) END-OBJECT
M: PARENT .init { v self } v self .A! self ;
OBJECT SUB EXTENDS PARENT FIELD .B ( Int ) END-OBJECT
5 SUB NEW 9 OVER .B! DUP .A 5 = T? .B 9 = T?

\ SUPER: a child .init chains to the parent's .init, then sets its own field
M: SUB .init { v self } v self SUPER .init 7 SWAP .B! self ;
5 SUB NEW DUP .A 5 = T? .B 7 = T?
\ SUPER bypasses the override and calls the parent method (no self-recursion)
M: PARENT .val { self } self .A 1 + ;
M: SUB .val { self } self SUPER .val 100 + ;
SUB NEW 10 OVER .A! DUP .val 111 = T? DROP

\ subtype polymorphism: a child is accepted where a parent input is expected,
\ and the runtime reads the inherited field correctly
OBJECT SHAPE FIELD .NM ( Int ) END-OBJECT
OBJECT BOXX EXTENDS SHAPE FIELD .WD ( Int ) END-OBJECT
: NAME-OF ( SHAPE -- Int ) .NM ;
BOXX NEW 8 OVER .NM! NAME-OF 8 = T?
\ IF arms join to their common ancestor: a BOXX arm and a SHAPE arm leave a
\ SHAPE, so the inherited .NM reads correctly whichever branch ran
: PICK-SHAPE ( Bool -- SHAPE ) IF BOXX NEW ELSE SHAPE NEW THEN ;
1 2 < PICK-SHAPE 5 OVER .NM! .NM 5 = T?
2 1 < PICK-SHAPE 6 OVER .NM! .NM 6 = T?

\ generic (parametric) object types: a type over parameters, applied per instance
OBJECT ( Pair a b ) FIELD .fst ( a ) FIELD .snd ( b ) END-OBJECT
M: Pair .init { f s self } f self .fst! s self .snd! self ;
42 "hi" Pair NEW DUP .fst 42 = T? .snd "hi" = T?
OBJECT ( Box a ) FIELD .it ( a ) END-OBJECT
M: Box .init { v self } v self .it! self ;
99 Box NEW .it 99 = T?
\ a word annotated with an applied-constructor type threads the instance through
: idpair ( ( Pair a b ) -- ( Pair a b ) ) ;
1 2 Pair NEW idpair .fst 1 = T?

\ a field selector that shares a name with a core word (.r vs .R) is not
\ shadowed: the receiver decides which runs
OBJECT HOLDER FIELD .r ( Int ) END-OBJECT
HOLDER NEW 55 OVER .r! .r 55 = T?
8 3 .R CR                       \ core .R still formats an Int ("  8")
\ a type name that shares a name with a core word (a type BASE vs the core BASE
\ variable) constructs only before NEW; used otherwise it reaches the core word
OBJECT BASE FIELD .v ( Int ) END-OBJECT
BASE NEW 66 OVER .v! .v 66 = T?
BASE @ 10 = T?                  \ core BASE variable, default decimal radix

\ compile-time-constant PICK and ROLL (index is a literal)
5 0 PICK = T?                   \ 0 PICK is DUP: 5 5 -> equal
10 20 1 PICK 10 = T? 20 = T? 10 = T?   \ 1 PICK is OVER: 10 20 10
10 20 1 ROLL 10 = T? 20 = T?           \ 1 ROLL is SWAP: 20 10
10 20 30 2 ROLL 10 = T? 30 = T? 20 = T? \ 2 ROLL is ROT: 20 30 10

\ number base: setters, BASE variable, prefix literals, formatted output
BASE @ 10 = T?                  \ default base is decimal
$FF 255 = T?                    \ hex prefix literal
%1010 10 = T?                   \ binary prefix literal
#99 99 = T?                     \ decimal prefix literal
$-10 -16 = T?                   \ sign after prefix
HEX $1F #31 = T? DECIMAL        \ setters stack-neutral; prefixes override base
255 <# #S #> "255" = T?         \ pictured: value to string
-42 DUP ABS <# #S SWAP SIGN #> "-42" = T?

\ execution tokens: tick, EXECUTE, DEFER/IS, >BODY
5 ' DUP EXECUTE = T?                    \ ' pushes an xt; EXECUTE runs it
: INC1 ( Int -- Int ) 1 + ;
DEFER GREET ( Int -- Int )
' INC1 IS GREET
4 GREET 5 = T?                          \ GREET now behaves as INC1
: SETUP-GREET ['] INC1 IS GREET ;       \ ['] is the compiled tick
SETUP-GREET  9 GREET 10 = T?
VARIABLE XV  7 XV !
' XV >BODY @ 7 = T?                      \ >BODY gives the data-field address

\ introspection words pass the gate, are stack-neutral, and run without error
WORDS DUP
: SEE-ME DUP * ;
SEE SEE-ME
42 CONSTANT SEE-C
SEE SEE-C
VARIABLE DUMP-BUF
DUMP-BUF 4 DUMP

CR
"V2-SMOKE-DONE" . CR
