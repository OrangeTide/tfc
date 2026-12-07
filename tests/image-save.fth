\ Define a spread of word kinds, then save a binary image.  Paired with
\ image-load.fth, which reloads it in a fresh interpreter and checks the
\ values survived the round trip.
: SQUARE DUP * ;
: FIB DUP 2 < IF DROP 1 ELSE DUP 1 - RECURSE SWAP 2 - RECURSE + THEN ;
: SUM-TO ( n -- sum ) 0 SWAP 0 DO I + LOOP ;
42 CONSTANT ANSWER
10 VALUE COUNTER
: BUMP COUNTER 5 + TO COUNTER ;
VARIABLE V
99 V !
DEFER GREET
' SQUARE IS GREET
CREATE TBL 11 , 22 , 33 ,
SAVE-IMAGE tests/image.tfi
