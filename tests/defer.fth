\ Negative test for DEFER: executing a deferred word before IS has set it must
\ be rejected, and the interpreter must recover and keep running.
DEFER DUNSET
DUNSET
"DEFER-SURVIVED" .
BYE
