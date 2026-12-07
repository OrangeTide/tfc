\ Torture / exerciser script for the Typed Forth Calculator.
\ Each test prints a label followed by PASS or FAIL. The test runner
\ fails the build if any FAIL, ERROR, or unknown word appears, and if
\ the final TORTURE-COMPLETE marker and empty-stack report are missing.
\ Every test must leave the data stack balanced.

\ ?= compares the top two values and reports the result.
: ?= = IF "PASS" . ELSE "FAIL" . THEN ;

\ --- Integer arithmetic ---
"int-add" . 2 3 + 5 ?=
"int-sub" . 10 4 - 6 ?=
"int-mul" . 6 7 * 42 ?=
"int-div" . 20 6 / 3 ?=
"int-mod" . 17 5 MOD 2 ?=
"int-neg" . 0 5 - -5 ?=

\ --- Logical bit shifts ---
"lshift" . 1 4 LSHIFT 16 ?=
"rshift" . 255 4 RSHIFT 15 ?=
"lshift-pack" . 13 3 LSHIFT 104 ?=
"lshift-signbit" . 1 31 LSHIFT -2147483648 ?=
"lshift-wide" . 1 32 LSHIFT 0 ?=
"rshift-logical" . -1 1 RSHIFT 2147483647 ?=

\ --- Real arithmetic and mixed promotion ---
"real-div" . 7.0 2.0 / 3.5 ?=
"mix-mul" . 5 2.0 * 10.0 ?=
"mix-add" . 1.5 2 + 3.5 ?=

\ --- Double-cell integers (literals beyond 32-bit become ftDouble) ---
"dbl-add" . 5000000000 5000000000 + 10000000000 ?=
"dbl-mul" . 3000000000 2 * 6000000000 ?=
"dbl-sub" . 10000000000 4000000000 - 6000000000 ?=
"dbl-str" . 5000000000 >STR "5000000000" ?=
"dbl-cmp" . 5000000000 4000000000 > -1 ?=
"dbl-sqrt" . 10000000000 SQRT 100000.0 ?=
"dbl-pow" . 3000000000 0 POW 1.0 ?=
"dbl-sin" . 10000000000 SIN DROP 1 1 ?=
"dbl-real" . 3000000000 0.5 * 1500000000.0 ?=

\ --- Comparisons ---
"lt" . 3 5 < -1 ?=
"gt" . 5 3 > -1 ?=
"eq" . 4 4 = -1 ?=
"neq" . 4 5 = 0 ?=
"eq-incompat" . 5 "x" = 0 ?=
"mod-dbl" . 17 5000000000 MOD 17 ?=

\ --- Stack shuffling ---
"dup" . 5 DUP + 10 ?=
"swap" . 1 2 SWAP - 1 ?=
"over" . 10 20 OVER + + 40 ?=
"drop" . 1 2 DROP 1 ?=
"pick" . 11 22 33 2 PICK 11 ?= DROP DROP DROP
"roll" . 1 2 3 2 ROLL 1 ?= DROP DROP

\ --- Return stack ---
"to-r" . 5 >R R> 5 ?=
"r-fetch" . 9 >R R@ R> + 18 ?=

\ --- Advanced math ---
"sin0" . 0 SIN 0.0 ?=
"cos0" . 0 COS 1.0 ?=
"sqrt9" . 9 SQRT 3.0 ?=
"pow" . 2 10 POW 1024.0 ?=

\ --- String words ---
"concat" . "AB" "CD" CONCAT "ABCD" ?=
"strlen" . "HELLO" STRLEN 5 ?=
"substr" . "HELLO" 2 3 SUBSTR "ELL" ?=
"to-str" . 42 >STR "42" ?=
"to-int" . "123" >INT 123 ?=
"to-real" . "2.5" >REAL 2.5 ?=
"str-plus" . "val=" 42 + "val=42" ?=
"str-plus2" . "x" "y" + "xy" ?=

\ --- Heap memory ---
"store-fetch" . HERE DUP 1234 SWAP ! @ 1234 ?=
"cstore-fetch" . HERE DUP 65 SWAP C! C@ 65 ?=
"allot" . HERE >INT 8 ALLOT HERE >INT SWAP - 8 ?=

\ --- Colon definitions, nesting, control flow ---
: SQ DUP * ;
: QUAD SQ SQ ;
"nest" . 2 QUAD 16 ?=

: ABSX DUP 0 < IF 0 SWAP - THEN ;
"if" . -5 ABSX 5 ?=
"if2" . 5 ABSX 5 ?=

: SGN DUP 0 < IF DROP -1 ELSE DROP 1 THEN ;
"else-neg" . -3 SGN -1 ?=
"else-pos" . 7 SGN 1 ?=

\ --- Loops (counted) ---
: SUM10 0 11 1 DO I + LOOP ;
"loop-sum" . SUM10 55 ?=

: BIGLOOP 0 1000 0 DO 1 + LOOP ;
"loop-big" . BIGLOOP 1000 ?=

\ Nested loops exercise I and J.
: NESTED 0 3 0 DO 3 0 DO 1 + LOOP LOOP ;
"loop-nested" . NESTED 9 ?=

\ --- Tick, EXECUTE, CATCH / THROW ---
: GOOD42 42 ;
: THROWER 99 THROW ;
"execute" . ' GOOD42 EXECUTE 42 ?=
"catch-throw" . ' THROWER CATCH 99 ?=
"catch-ok" . ' GOOD42 CATCH 0 ?= DROP

\ --- Vocabularies ---
VOCABULARY TOOLS
ALSO TOOLS DEFINITIONS
: TOOLWORD 123 ;
"vocab" . TOOLWORD 123 ?=
ONLY FORTH

\ --- String allocation stress (no leak / no crash expected) ---
: STRSTRESS 0 100 0 DO "x" DROP 1 + LOOP ;
"str-stress" . STRSTRESS 100 ?=

\ --- Named heap variables ---
VARIABLE COUNTER
42 COUNTER !
"variable" . COUNTER @ 42 ?=
10 BUFFER: SCRATCH
99 SCRATCH !
"buffer" . SCRATCH @ 99 ?=
.VARS

\ --- Free-list heap allocator ---
"alloc" . 16 ALLOC DUP 1234 SWAP ! DUP @ 1234 ?= FREE
.HEAPMAP

\ --- 64x16 block editor (non-interactive words) ---
"tests/torture.blk" BLOCK-FILE
1 LIST-BLOCK
1 SAVE-BLOCK
1 LOAD-BLOCK
1 EVAL-BLOCK
"blockedit" . 1 1 ?=

\ --- Stack inspector (non-destructive) ---
"inspect" . 1 2 3 .TYPES + + 6 ?=
"rinspect" . 5 >R .RTYPES R> 5 ?=
\ WORDS alone lists everything; WORDS <prefix> consumes the next token as a filter.
WORDS
WORDS DUP
"words" . 100 100 ?=
"dump" . HERE DUP 16 DUMP DROP 1 1 ?=

\ --- Text editor buffer ---
CLEAR
"10 20 +" APPEND
"100 +" APPEND
LIST
"editor-run" . RUN 130 ?=
CLEAR
"1 +" APPEND
1 "100" INSERT-LINE
"editor-insert" . RUN 101 ?=
CLEAR
"7 7 *" APPEND
"tests/torture.tmp" SAVE-BUF
CLEAR
"tests/torture.tmp" LOAD-BUF
"save-load" . RUN 49 ?=
CLEAR
"5 DUP +" APPEND
"DUP +" "DUP *" FIND-REPLACE
"find-replace" . RUN 25 ?=

\ --- Metacompiler / cross-compiler ---
T: SQUARE DUP * T;
"mc-square" . 5 1 T' SQUARE RUN-TARGET 25 ?=
T: CUBE DUP SQUARE * T;
"mc-call" . 3 1 T' CUBE RUN-TARGET 27 ?=
T: SUMN 0 SWAP 0 TDO I + TLOOP T;
"mc-loop" . 5 1 T' SUMN RUN-TARGET 10 ?=
T: ABSV DUP 0 < TIF 0 SWAP - TTHEN T;
"mc-if-neg" . -7 1 T' ABSV RUN-TARGET 7 ?=
"mc-if-pos" . 7 1 T' ABSV RUN-TARGET 7 ?=
T: TSGN DUP 0 < TIF DROP -1 TELSE DROP 1 TTHEN T;
"mc-else-neg" . -3 1 T' TSGN RUN-TARGET -1 ?=
"mc-else-pos" . 9 1 T' TSGN RUN-TARGET 1 ?=
T: TCOUNT TBEGIN 1 - DUP 0 = TUNTIL T;
"mc-until" . 3 1 T' TCOUNT RUN-TARGET 0 ?=
T: TADD + T;
\ 99 is a bystander below the 2 args; it must survive RUN-TARGET.
"mc-args" . 99 7 3 2 T' TADD RUN-TARGET 10 ?= 99 ?=

\ Extended target primitives.
T: TROT ROT DROP DROP T;
"mc-rot" . 10 20 30 3 T' TROT RUN-TARGET 20 ?=
T: TNIP NIP T;
"mc-nip" . 5 9 2 T' TNIP RUN-TARGET 9 ?=
T: TTUCK TUCK + + T;
"mc-tuck" . 3 4 2 T' TTUCK RUN-TARGET 11 ?=
T: T2DUP 2DUP + + + T;
"mc-2dup" . 3 4 2 T' T2DUP RUN-TARGET 14 ?=
T: TNEG NEGATE T;
"mc-neg" . 5 1 T' TNEG RUN-TARGET -5 ?=
T: TINC 1+ T;
"mc-inc" . 9 1 T' TINC RUN-TARGET 10 ?=
T: TDEC 1- T;
"mc-dec" . 9 1 T' TDEC RUN-TARGET 8 ?=
T: TAND AND T;
"mc-and" . 6 3 2 T' TAND RUN-TARGET 2 ?=
T: TOR OR T;
"mc-or" . 6 3 2 T' TOR RUN-TARGET 7 ?=
T: TXOR XOR T;
"mc-xor" . 6 3 2 T' TXOR RUN-TARGET 5 ?=
\ Nested loops: J reads the outer index; sum of outer index over inner passes.
T: NLJ 0 2 0 TDO 2 0 TDO J + TLOOP TLOOP T;
"mc-j" . 0 T' NLJ RUN-TARGET 2 ?=

\ Target data memory: a variable persists across separate RUN-TARGET calls.
TVARIABLE V
T: STOREIT V ! T;
T: LOADIT V @ T;
"mc-var" . 42 1 T' STOREIT RUN-TARGET 0 T' LOADIT RUN-TARGET 42 ?=

\ Target constants.
7 TCONSTANT SEVEN
T: USESEVEN SEVEN SEVEN + T;
"mc-const" . 0 T' USESEVEN RUN-TARGET 14 ?=

\ Recursion: a target word may call itself (its header exists before its body).
T: FACT DUP 1 > TIF DUP 1 - FACT * TTHEN T;
"mc-recurse" . 5 1 T' FACT RUN-TARGET 120 ?=

\ Target strings print; EMIT prints one char. The runner checks MC-STR-OK
\ appears in the output; the EMIT test also asserts its stack effect.
T: MCGREET "MC-STR-OK" CR T;
T: MCEMIT 65 EMIT 99 T;
"mc-string" . 0 T' MCGREET RUN-TARGET 1 1 ?=
"mc-emit" . 0 T' MCEMIT RUN-TARGET 99 ?=
"mc-comma" . THERE >INT 42 T, THERE >INT SWAP - 4 ?=
TWORDS
0 64 .THEAP
"tests/torture.tgt" SAVE-TARGET
"tests/torture.tgt" LOAD-TARGET
"mc-reload" . 5 1 T' SQUARE RUN-TARGET 25 ?=
TSEE SQUARE
TSEE CUBE
"mc-see" . 1 1 ?=

\ --- Prelude words (defined in Forth, loaded at startup) ---
"pre-nip" . 5 9 NIP 9 ?=
"pre-tuck" . 3 4 TUCK + + 11 ?=
"pre-2drop" . 1 2 3 2DROP 1 ?=
"pre-2dup" . 3 4 2DUP + + + 14 ?=
"pre-rot" . 1 2 3 ROT 1 ?= 2DROP
"pre-mrot" . 1 2 3 -ROT 2 ?= 2DROP
"pre-negate" . 5 NEGATE -5 ?=
"pre-1plus" . 9 1+ 10 ?=
"pre-1minus" . 9 1- 8 ?=
"pre-0eq" . 0 0= -1 ?=
"pre-0lt" . -3 0< -1 ?=
"pre-0gt" . 3 0> -1 ?=
"pre-ne" . 4 5 <> -1 ?=
"pre-le" . 3 3 <= -1 ?=
"pre-ge" . 5 3 >= -1 ?=
"pre-qdup-0" . 0 ?DUP 0 ?=
"pre-qdup-n" . 7 ?DUP + 14 ?=

\ --- CASE and BEGIN/WHILE/REPEAT (prelude, built on IMMEDIATE/POSTPONE) ---
\ CLASSIFY maps 1->10, 2->20, anything else->99. The default keeps the
\ selector on top so ENDCASE drops it and leaves the result.
: CLASSIFY CASE 1 OF 10 ENDOF 2 OF 20 ENDOF 99 SWAP ENDCASE ;
"case-1" . 1 CLASSIFY 10 ?=
"case-2" . 2 CLASSIFY 20 ?=
"case-def" . 5 CLASSIFY 99 ?=
\ Count down to 1 with a pre-test loop, summing visited values (5+4+3+2+1=15).
: WRSUM 0 SWAP BEGIN DUP WHILE DUP >R + R> 1 - REPEAT DROP ;
"while-sum" . 5 WRSUM 15 ?=

\ --- Recursion (RECURSE) ---
\ RECURSE calls the word being defined; a name in the body still binds to any
\ earlier definition.
: RFACT DUP 2 < IF DROP 1 ELSE DUP 1 - RECURSE * THEN ;
"rec-fact" . 5 RFACT 120 ?=
"rec-fact0" . 0 RFACT 1 ?=
: RFIB DUP 2 < IF ELSE DUP 1 - RECURSE SWAP 2 - RECURSE + THEN ;
"rec-fib" . 10 RFIB 55 ?=
\ RECURSE with locals: each call gets its own frame.
: RFACTL { n } n 2 < IF 1 ELSE n n 1 - RECURSE * THEN ;
"rec-locals" . 6 RFACTL 720 ?=
\ A name in a redefinition's body refers to the previous definition, not itself.
: RX 1 ;
: RX RX 10 + ;
"rec-prevdef" . RX 11 ?=

\ --- Locals (named arguments) ---
\ Locals bind right to left from the data stack, then reference by name.
: AVG { a b } a b + 2 / ;
"loc-avg" . 10 20 AVG 15 ?=
: SUB3 { a b c } a b - c - ;
"loc-order" . 100 20 5 SUB3 75 ?=
: USEMANY { x } x x * x + ;
"loc-reuse" . 5 USEMANY 30 ?=
\ A local may shadow a dictionary word of the same name.
: SH { dup } dup dup + ;
"loc-shadow" . 5 SH 10 ?=
\ Nested frames: a locals word calling another must restore the caller's frame.
: INNER { x } x x * ;
: OUTER { a b } a INNER b INNER + ;
"loc-nested" . 3 4 OUTER 25 ?=
\ A string local is cloned on use and freed with the frame (no leak / no crash).
: GREET { name } "Hi, " name + ;
"loc-string" . "Jon" GREET "Hi, Jon" ?=

\ --- Quotations [: ... ;] (anonymous execution tokens) ---
: APPLY EXECUTE ;
"q-apply" . 5 [: 2 + ;] APPLY 7 ?=
: DOUBLE-IT [: DUP + ;] EXECUTE ;
"q-indef" . 21 DOUBLE-IT 42 ?=
\ Quotations as values chosen in each branch of an IF.
: PICKOP 0 > IF [: + ;] ELSE [: - ;] THEN ;
"q-branch-add" . 10 3 1 PICKOP EXECUTE 13 ?=
"q-branch-sub" . 10 3 0 PICKOP EXECUTE 7 ?=
\ Control flow inside a quotation (exercises the lifted branch relocation).
: ABSQ [: DUP 0 < IF 0 SWAP - THEN ;] EXECUTE ;
"q-ctl-neg" . -8 ABSQ 8 ?=
"q-ctl-pos" . 9 ABSQ 9 ?=
\ A quotation may read a local while the defining word's frame is live.
: ADDN { n } [: n + ;] EXECUTE ;
"q-local" . 100 5 ADDN 105 ?=

\ --- Records (STRUCT / FIELD / END-STRUCT) ---
\ Each FIELD is an ( addr -- addr+offset ) accessor; END-STRUCT names the size.
STRUCT FIELD PX FIELD PY END-STRUCT POINT
"rec-size" . POINT 8 ?=
: POINT-SUM POINT ALLOC { p } 3 p PX ! 4 p PY ! p PX @ p PY @ + p FREE ;
"rec-use" . POINT-SUM 7 ?=
STRUCT FIELD TA FIELD TB FIELD TC END-STRUCT TRIPLE
: TRIPLE-SUM TRIPLE ALLOC { r } 10 r TA ! 20 r TB ! 30 r TC ! r TA @ r TB @ r TC @ + + r FREE ;
"rec-triple" . TRIPLE-SUM 60 ?=

\ --- Objects (dynamic, first slice) ---
\ Fields are dispatching getter/setter methods; methods dispatch on the
\ top-of-stack receiver; the same selector resolves per type.
OBJECT TPOINT FIELD .PX FIELD .PY END-OBJECT
M: TPOINT .parea DUP .PX SWAP .PY * ;
"obj-field" . TPOINT NEW 7 OVER .PX! DUP .PX SWAP DROP 7 ?=
"obj-method" . TPOINT NEW 3 OVER .PX! 4 OVER .PY! DUP .parea SWAP DROP 12 ?=
OBJECT TBOX FIELD .BW FIELD .BH END-OBJECT
M: TBOX .parea DUP .BW SWAP .BH * ;
"obj-dispatch" . TBOX NEW 5 OVER .BW! 6 OVER .BH! DUP .parea SWAP DROP 30 ?=
OBJECT TPERSON FIELD .PNAME END-OBJECT
"obj-string" . TPERSON NEW "Ada" OVER .PNAME! DUP .PNAME SWAP DROP "Ada" ?=

\ Inheritance (EXTENDS), .init via NEW, override, and virtual dispatch.
OBJECT TSHAPE FIELD .SNAME END-OBJECT
M: TSHAPE .sarea 0 SWAP DROP ;                \ default area, consumes receiver
M: TSHAPE .scaled DUP .sarea 2 * SWAP DROP ;  \ calls .sarea (dispatches by type)
OBJECT TCIRC EXTENDS TSHAPE FIELD .CR END-OBJECT
M: TCIRC .init { r self } r self .CR! "c" self .SNAME! self ;
M: TCIRC .sarea DUP .CR SWAP .CR * ;          \ override
"obj-init" . 5 TCIRC NEW DUP .CR SWAP DROP 5 ?=
"obj-inherit-field" . 5 TCIRC NEW DUP .SNAME SWAP DROP "c" ?=
"obj-override" . 5 TCIRC NEW DUP .sarea SWAP DROP 25 ?=
"obj-virtual" . 5 TCIRC NEW DUP .scaled SWAP DROP 50 ?=

\ COPY is independent of the original; FREE reclaims a block that NEW reuses.
\ copy.PX=9, orig.PX=3 encoded as 93 proves the copy did not alias the original.
"obj-copy" . TPOINT NEW 3 OVER .PX! DUP COPY 9 OVER .PX! .PX SWAP .PX SWAP 10 * + 93 ?=
"obj-copy-str" . TPERSON NEW "Ada" OVER .PNAME! DUP COPY "Bob" OVER .PNAME! .PNAME DROP .PNAME "Ada" ?=
"obj-free" . TPOINT NEW 5 OVER .PX! FREE TPOINT NEW DUP .PX SWAP FREE 0 ?=

\ --- Metacompiler stack-effect checking ---
\ A ( in -- out ) comment turns on compile-time depth checking; the body must
\ match the declared effect and every branch/loop must stay balanced.
T: CHK ( a b -- c ) + T;
"mc-eff" . 20 22 2 T' CHK RUN-TARGET 42 ?=
T: CABS ( n -- n ) DUP 0 < TIF NEGATE TTHEN T;
"mc-eff-if" . -5 1 T' CABS RUN-TARGET 5 ?=
T: CSGN ( n -- n ) DUP 0 < TIF DROP -1 TELSE DROP 1 TTHEN T;
"mc-eff-else" . -3 1 T' CSGN RUN-TARGET -1 ?=
T: CSUM ( n -- n ) 0 SWAP 0 TDO I + TLOOP T;
"mc-eff-loop" . 5 1 T' CSUM RUN-TARGET 10 ?=
T: CDWN ( n -- n ) TBEGIN 1 - DUP 0 = TUNTIL T;
"mc-eff-begin" . 3 1 T' CDWN RUN-TARGET 0 ?=

\ --- Hand-assembled target code via exposed compile primitives ---
\ Build an ABS target word with TCREATE plus opcode emission, including a
\ hand-rolled ZBRANCH patched with T!, using no Pascal control-flow builder.
TCREATE HABS
  TOPCODE DUP T, TOPCODE LIT T, 0 T, TOPCODE < T,
  TOPCODE ZBRANCH T, THERE 0 T,
  TOPCODE LIT T, 0 T, TOPCODE SWAP T, TOPCODE - T,
  THERE SWAP T!
  TOPCODE EXIT T,
"mc-asm-neg" . -7 1 T' HABS RUN-TARGET 7 ?=
"mc-asm-pos" . 9 1 T' HABS RUN-TARGET 9 ?=
\ T@ reads back an emitted cell: the first opcode of HABS is DUP.
"mc-tfetch" . T' HABS T@ TOPCODE DUP ?=

\ --- User-defined target control flow (target macros) ---
\ MIF/MTHEN are ordinary host words that emit target code; TMACRO lets them run
\ inside a T: definition, so new control flow needs no Pascal change. MABS uses
\ them and must behave exactly like the built-in TIF/TTHEN version.
: MIF TOPCODE ZBRANCH T, THERE 0 T, ; TMACRO
: MTHEN THERE SWAP T! ; TMACRO
T: MABS DUP 0 < MIF 0 SWAP - MTHEN T;
"mc-macro-neg" . -7 1 T' MABS RUN-TARGET 7 ?=
"mc-macro-pos" . 9 1 T' MABS RUN-TARGET 9 ?=

\ --- Linear algebra module (vectors and matrices over objects) ---
"linalg.fth" INCLUDE
: LA-DOT 1.0 2.0 3.0 3 >VEC 4.0 5.0 6.0 3 >VEC .dot ;
"la-dot" . LA-DOT 32.0 ?=
: LA-VEC 1.0 2.0 3.0 3 >VEC { v } 1 v v@ v .destroy ;
"la-vec" . LA-VEC 2.0 ?=
: LA-BRK [ 7.0 8.0 ] { w } 0 w v@ 1 w v@ + w .destroy ;
"la-bracket" . LA-BRK 15.0 ?=
: LA-ID 3 IDENTITY { m } 1 1 m m@ 0 1 m m@ + m .destroy ;
"la-identity" . LA-ID 1.0 ?=
: LA-TR 10.0 20.0 30.0 TRANSLATE { t } 1 3 t m@ t .destroy ;
"la-translate" . LA-TR 20.0 ?=
: LA-APPLY 2.0 3.0 2 >VEC 2 IDENTITY .apply { r } 0 r v@ 1 r v@ + r .destroy ;
"la-apply" . LA-APPLY 5.0 ?=
: LA-MUL 2 IDENTITY 2 IDENTITY .mul { p } 0 0 p m@ 1 1 p m@ + p .destroy ;
"la-mul" . LA-MUL 2.0 ?=

\ --- Number base (radix) ---
"base-hex-parse" . HEX FF DECIMAL 255 ?=
"base-bin-parse" . BINARY 1010 DECIMAL 10 ?=
"base-oct-parse" . OCTAL 17 DECIMAL 15 ?=
"base-hex-str" . 255 HEX >STR "FF" ?= DECIMAL
"base-hex-neg" . -255 HEX >STR "-FF" ?= DECIMAL
"base-var" . HEX BASE @ DECIMAL 16 ?=
"base-store" . 16 BASE ! FF DECIMAL 255 ?=
"base-dbl-hex" . 3000000000 HEX >STR "B2D05E00" ?= DECIMAL
"base-toint-hex" . HEX "FF" >INT DECIMAL 255 ?=
"base-toint-bin" . BINARY "1010" >INT DECIMAL 10 ?=
"base-roundtrip" . 255 HEX >STR >INT DECIMAL 255 ?=
"prefix-hex" . $FF 255 ?=
"prefix-bin" . %1010 10 ?=
"prefix-dec" . #255 255 ?=
"prefix-neg" . -$10 -16 ?=
"prefix-sign-after" . $-10 -16 ?=
"prefix-override" . HEX $FF DECIMAL 255 ?=
"prefix-toint" . "$FF" >INT 255 ?=
DECIMAL

\ --- CONSTANT / VALUE / TO ---
42 CONSTANT TANSWER
"const" . TANSWER 42 ?=
"const-str" . "hi" CONSTANT TGREET TGREET "hi" ?=
0 VALUE TVAL
"value-init" . TVAL 0 ?=
7 TO TVAL
"value-to" . TVAL 7 ?=
: TBUMP TVAL 1 + TO TVAL ;
TBUMP TBUMP
"value-to-compile" . TVAL 9 ?=

\ --- Utility primitives ---
VARIABLE TPV
"plus-store" . 100 TPV ! 5 TPV +! TPV @ 105 ?=
"cells" . 3 CELLS 12 ?=
: TCELLP HERE 8 ALLOT { a } 11 a ! 22 a CELL+ ! a CELL+ @ ;
"cell-plus" . TCELLP 22 ?=
: TFILL HERE 4 ALLOT { p } p 4 65 FILL p C@ ;
"fill" . TFILL 65 ?=
: TMOVE HERE 4 ALLOT HERE 4 ALLOT { s d } 7 s ! s d 4 MOVE d @ ;
"move" . TMOVE 7 ?=
: TCMOVE HERE 8 ALLOT HERE 8 ALLOT { s d } s 8 90 FILL s d 8 CMOVE d CELL+ C@ ;
"cmove" . TCMOVE 90 ?=
: TADDROFF HERE 8 ALLOT { b } 65 b 3 + C! b 3 + C@ ;
"addr-plus" . TADDROFF 65 ?=
: TADDRDIFF HERE 8 ALLOT { b } b 5 + b - ;
"addr-diff" . TADDRDIFF 5 ?=
: TADDRBACK HERE 8 ALLOT { b } b 4 + 1 - b - ;
"addr-minus" . TADDRBACK 3 ?=

\ --- DEFER / IS ---
: THELLO 111 ;
: TWORLD 222 ;
DEFER TGREET
' THELLO IS TGREET
"defer-is" . TGREET 111 ?=
' TWORLD IS TGREET
"defer-rebind" . TGREET 222 ?=
: TCALLGREET TGREET 1 + ;
' THELLO IS TGREET
"defer-compiled" . TCALLGREET 112 ?=
: TINSTALL IS TGREET ;
' TWORLD TINSTALL
"defer-is-compile" . TGREET 222 ?=
"defer-quotation" . [: 777 ;] IS TGREET TGREET 777 ?=
: TUSEHELLO ['] THELLO IS TGREET ;
TUSEHELLO
"bracket-tick" . TGREET 111 ?=

\ --- CREATE / DOES> and comma ---
CREATE TBUF 8 ALLOT
"create-buf" . 42 TBUF ! TBUF @ 42 ?=
: TCONST CREATE , DOES> @ ;
99 TCONST TANS
"does-const" . TANS 99 ?=
: TARRAY CREATE CELLS ALLOT DOES> SWAP CELLS + ;
4 TARRAY TARR
"does-array" . 77 2 TARR ! 2 TARR @ 77 ?=
CREATE TTBL 2 , 3 , 5 , 7 ,
"comma-table" . TTBL 3 CELLS + @ 7 ?=

\ --- arithmetic helpers ---
"abs-neg" . -7 ABS 7 ?=
"abs-pos" . 7 ABS 7 ?=
"min" . 3 9 MIN 3 ?=
"max" . 3 9 MAX 9 ?=
"two-star" . 21 2* 42 ?=
"two-slash" . 21 2/ 10 ?=

\ --- pictured numeric output ---
"pic-unsigned" . 255 <# #S #> "255" ?=
"pic-zero" . 0 <# #S #> "0" ?=
"pic-hex" . 255 HEX <# #S #> "FF" ?= DECIMAL
"pic-sign-neg" . -42 DUP ABS <# #S SWAP SIGN #> "-42" ?=
"pic-sign-pos" . 42 DUP ABS <# #S SWAP SIGN #> "42" ?=
"pic-hold" . 12345 <# # # 46 HOLD #S #> "123.45" ?=

\ --- object identity and deep copy ---
OBJECT ONODE FIELD .V FIELD .LINK END-OBJECT
ONODE NEW VALUE OA
3 OA .V!
"obj-identity" . OA OA = -1 ?=
"obj-distinct" . OA COPY OA = 0 ?=
ONODE NEW VALUE OB
OA OB .LINK!
"shallow-shares" . OB COPY .LINK OA = -1 ?=
"deep-independent" . OB DEEP-COPY .LINK OA = 0 ?=
ONODE NEW VALUE OC
OC OC .LINK!
"deep-cycle" . OC DEEP-COPY DUP .LINK = -1 ?=

"TORTURE-COMPLETE" .
.S
BYE
