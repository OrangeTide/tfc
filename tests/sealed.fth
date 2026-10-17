\ Negative test for SEALED: attaching a method to a sealed type must be rejected
\ at definition time, and the interpreter must recover and keep running.
OBJECT SF FIELD .A END-OBJECT
SEALED SF
M: SF .bad .A ;
"SEALED-SURVIVED" .
BYE
