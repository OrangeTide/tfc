\ Negative test: using or re-freeing a freed object must be rejected as a
\ use-after-free, and the interpreter must recover and keep running.
OBJECT CELL FIELD .V END-OBJECT
CELL NEW VALUE Z
7 Z .V!
Z FREE
Z .V          \ use after free: reading a field of a freed object
Z FREE        \ double free
\ A new object reuses the slot; the stale handle must not alias it.
CELL NEW VALUE Y
42 Y .V!
Z .V          \ stale handle after reuse
Y .V .        \ the live object is intact
"OBJFREE-SURVIVED" .
