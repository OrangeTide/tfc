\ Reload the image saved by image-save.fth and verify every kind of
\ definition came back intact.  Prints IMAGE-OK only if all checks pass.
LOAD-IMAGE tests/image.tfi
VARIABLE BAD
0 BAD !
: CK ( got want -- ) <> IF 1 BAD +! THEN ;
7 SQUARE 49 CK
10 FIB 89 CK
5 SUM-TO 10 CK
ANSWER 42 CK
COUNTER 10 CK
BUMP COUNTER 15 CK
V @ 99 CK
6 GREET 36 CK
TBL @ 11 CK
TBL 4 + @ 22 CK
TBL 8 + @ 33 CK
: REPORT BAD @ 0= IF "IMAGE-OK" . ELSE "IMAGE-BAD" . THEN CR ;
REPORT
