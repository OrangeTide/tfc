\ v2 engine smoke test. Exercises the core word set the typed v2 keeps, so it
\ survives the word-stripping step. Each check prints "ok " on success and
\ "BAD " on failure; run2.sh fails the build if any BAD, ERROR, or unknown word
\ appears. This runs against the live (evolving) tfc, not the frozen tfc1.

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

\ comparisons produce flags
5 5 = T?
2 3 < T?
9 4 > T?
5 5 <= T?
5 5 >= T?
5 6 <> T?

\ stack shuffles
1 2 SWAP 1 = T?          \ top is 1 after swap of (1 2)
1 2 DROP 1 = T?
7 DUP = T?
1 2 OVER 1 = T?          \ over copies the 1 to top
1 2 3 ROT 1 = T?         \ rot brings deepest (1) to top
1 2 NIP 2 = T?

\ control flow (IF is compile-mode only, so exercise it inside a word)
: CHOOSE ( flag -- n ) IF 11 ELSE 22 THEN ;
5 3 > CHOOSE 11 = T?
5 2 < CHOOSE 22 = T?

\ colon definitions, loops, recursion
: SQ ( n -- n ) DUP * ;
6 SQ 36 = T?
: WSUM ( n -- s ) 0 SWAP BEGIN DUP WHILE DUP >R + R> 1 - REPEAT DROP ;
5 WSUM 15 = T?
: DSUM ( n -- s ) 0 SWAP 0 DO I + LOOP ;
5 DSUM 10 = T?
: FAC ( n -- n ) DUP 1 > IF DUP 1 - RECURSE * THEN ;
5 FAC 120 = T?

\ strings and conversions
"abc" STRLEN 3 = T?
"ab" "cd" + "abcd" = T?
5 >STR "5" = T?
"42" >INT 42 = T?
4 >REAL 2.0 2.0 * = T?

\ return stack transfer
10 >R R@ R> + 20 = T?

CR
"V2-SMOKE-DONE" . CR
