\ linalg.fth -- vectors and matrices for tfc.
\
\ A vector or matrix is an object header that owns a byte-heap block of reals
\ (8 bytes each), with the dimensions in fields. The object gives type identity
\ and method dispatch; the block gives contiguous indexed storage. Requires the
\ host primitives F! F@ DEPTH and the object system.
\
\ Storage note: .data holds the DataAddr returned by ALLOC. Address arithmetic
\ goes through >INT (the byte heap's + is integer), and F!/F@ take that address.

OBJECT VEC  FIELD .n     FIELD .data  END-OBJECT
OBJECT MAT  FIELD .rows  FIELD .cols  FIELD .data  END-OBJECT

\ --- Element access ---
: v@ ( i vec -- r )    { i self }  self .data >INT  i 8 * +  F@ ;
: v! ( r i vec -- )    { i self }  self .data >INT  i 8 * +  F! ;
: m@ ( i j mat -- r )  { i j self }  self .data >INT  i self .cols *  j +  8 * +  F@ ;
: m! ( r i j mat -- )  { i j self }  self .data >INT  i self .cols *  j +  8 * +  F! ;

\ --- Constructors from scalars ---
\ >VEC builds a vector from n scalars already on the stack (first is element 0).
: >VEC ( x1..xn n -- vec )
  VEC NEW { cnt self }
  cnt self .n!
  cnt 8 * ALLOC self .data!
  cnt 0 DO  cnt 1- I -  self v!  LOOP   \ consume scalars top-down into high indices
  self ;

\ >MAT builds a rows x cols matrix from rows*cols scalars (row-major order).
: >MAT ( x1..xk rows cols -- mat )
  MAT NEW { r c self }
  r self .rows!  c self .cols!
  r c * 8 * ALLOC self .data!
  r c *  0 DO  r c *  1-  I -  self .data >INT  swap 8 * +  F!  LOOP
  self ;

\ --- A written vector literal:  [ 1.0 2.0 3.0 ]  ---
\ [ marks the stack depth; ] builds a vector from everything pushed since.
\ Flat only (no nesting); use >MAT for matrices.
VARIABLE _vmark
: [  DEPTH _vmark ! ;
: ]  DEPTH _vmark @ -  >VEC ;

\ --- Zero and identity matrices ---
: ZEROS ( rows cols -- mat )
  MAT NEW { r c self }
  r self .rows!  c self .cols!
  r c * 8 * ALLOC self .data!
  r c *  0 DO  0.0 self .data >INT I 8 * +  F!  LOOP
  self ;

: IDENTITY ( n -- mat )  { n }
  n n ZEROS
  n 0 DO  1.0 I I 3 PICK m!  LOOP ;   \ keep the matrix on the stack, PICK it

\ --- 4x4 transform matrices ---
: TRANSLATE ( dx dy dz -- mat )  { dx dy dz }
  4 IDENTITY
  dx 0 3 3 PICK m!
  dy 1 3 3 PICK m!
  dz 2 3 3 PICK m! ;

: SCALE ( sx sy sz -- mat )  { sx sy sz }
  4 IDENTITY
  sx 0 0 3 PICK m!
  sy 1 1 3 PICK m!
  sz 2 2 3 PICK m! ;

: VZEROS ( n -- vec )
  VEC NEW { n self }
  n self .n!
  n 8 * ALLOC self .data!
  n 0 DO  0.0 self .data >INT I 8 * +  F!  LOOP
  self ;

\ --- Operations as methods (dispatch on the receiver) ---
M: VEC .dot ( other self -- r )  { other self }
  0.0
  self .n 0 DO  I self v@  I other v@  *  +  LOOP ;

\ Apply a matrix to a vector: ( vec mat -- vec' ), vec' [i] = sum_k mat[i][k]*vec[k].
M: MAT .apply ( vec mat -- result )  { vec self }
  self .rows VZEROS
  self .rows 0 DO
    0.0
    self .cols 0 DO  J I self m@  I vec v@  *  +  LOOP
    I 2 PICK v!
  LOOP ;

\ Matrix product: ( other self -- product ), product = other * self.
VARIABLE _mi
M: MAT .mul ( other self -- product )  { other self }
  other .rows self .cols ZEROS
  other .rows 0 DO
    I _mi !
    self .cols 0 DO
      0.0
      self .rows 0 DO  _mi @ I other m@   I J self m@   *  +  LOOP
      _mi @ I 3 PICK m!
    LOOP
  LOOP ;

\ --- Lifetime: free the data block then the handle (object FREE is one level) ---
M: VEC .destroy ( self -- )  { self }  self .data FREE  self FREE ;
M: MAT .destroy ( self -- )  { self }  self .data FREE  self FREE ;
