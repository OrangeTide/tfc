\ Negative test for the metacompiler stack-effect checker.
\ BAD declares one output but its body leaves two items, so T; must reject it
\ at compile time. The runner checks that the error is reported and that the
\ interpreter recovers and keeps running (reaching the marker below).
T: BAD ( n -- n ) DUP T;
"BADEFFECT-SURVIVED" .
BYE
