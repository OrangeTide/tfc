program tctest;

(* Test driver for the tfc v2 type unifier (tfctypes), step 1. It feeds token
   streams to CheckProgram and checks the composed effect or the located error,
   the way tests/run.sh checks the v1 engine. Prints a PASS/FAIL line per case
   and a final summary; exits non-zero if any case fails. *)

{$MODE OBJFPC}
{$H+}

uses SysUtils, tfctypes;

var
  Failures: Integer = 0;

(* Expect a program to type-check and produce exactly the given effect. *)
procedure Ok(const label_, src, want: AnsiString);
var eff, err: AnsiString;
begin
  if not CheckProgram(src, eff, err) then
  begin
    WriteLn(label_, ' FAIL (unexpected error: ', err, ')');
    Inc(Failures);
  end
  else if eff <> want then
  begin
    WriteLn(label_, ' FAIL (got ', eff, ' want ', want, ')');
    Inc(Failures);
  end
  else
    WriteLn(label_, ' PASS');
end;

(* Expect a program to be rejected. *)
procedure Bad(const label_, src: AnsiString);
var eff, err: AnsiString;
begin
  if CheckProgram(src, eff, err) then
  begin
    WriteLn(label_, ' FAIL (expected error, got ', eff, ')');
    Inc(Failures);
  end
  else
    WriteLn(label_, ' PASS (', err, ')');
end;

begin
  (* identity *)
  Ok('empty',     '',          '( R -- R )');

  (* single shuffles *)
  Ok('dup',       'DUP',       '( R a -- R a a )');
  Ok('drop',      'DROP',      '( R a -- R )');
  Ok('swap',      'SWAP',      '( R a b -- R b a )');
  Ok('over',      'OVER',      '( R a b -- R a b a )');
  Ok('rot',       'ROT',       '( R a b c -- R b c a )');
  Ok('mrot',      '-ROT',      '( R a b c -- R c a b )');
  Ok('nip',       'NIP',       '( R a b -- R b )');
  Ok('tuck',      'TUCK',      '( R a b -- R b a b )');
  Ok('2dup',      '2DUP',      '( R a b -- R a b a b )');
  Ok('2drop',     '2DROP',     '( R a b -- R )');

  (* compositions *)
  Ok('dup-dup',   'DUP DUP',   '( R a -- R a a a )');
  Ok('swap-swap', 'SWAP SWAP', '( R a b -- R a b )');
  Ok('over-over', 'OVER OVER', '( R a b -- R a b a b )');
  Ok('rot-rot-rot','ROT ROT ROT','( R a b c -- R a b c )');
  Ok('drop-drop', 'DROP DROP', '( R a b -- R )');

  (* compile-time-constant PICK and ROLL: the index is a literal, so the depth
     is known and the effect is exact (0 PICK is DUP, 1 PICK is OVER; 1 ROLL is
     SWAP, 2 ROLL is ROT). A non-literal index is not in the typed core. *)
  Ok('pick0',     '0 PICK',    '( R a -- R a a )');
  Ok('pick1',     '1 PICK',    '( R a b -- R a b a )');
  Ok('pick2',     '2 PICK',    '( R a b c -- R a b c a )');
  Ok('roll0',     '0 ROLL',    '( R a -- R a )');
  Ok('roll1',     '1 ROLL',    '( R a b -- R b a )');
  Ok('roll2',     '2 ROLL',    '( R a b c -- R b c a )');
  Bad('pick-nolit',  'PICK');            (* no index literal before it *)
  Bad('pick-dynidx', 'DUP PICK');        (* runtime index is not in the core *)
  Bad('roll-realidx','1.5 ROLL');        (* index must be an integer literal *)

  (* literals and monomorphic arithmetic *)
  Ok('lit',       '5',         '( R -- R Int )');
  Ok('neglit',    '-7',        '( R -- R Int )');
  (* Int is 32-bit; the boundary values are fine, a wider literal is rejected *)
  Ok('int-max',   '2147483647', '( R -- R Int )');
  Ok('int-min',   '-2147483648','( R -- R Int )');
  Bad('int-over', '9999999999');
  Bad('int-under','-9999999999');
  Ok('add',       '+',         '( R Int Int -- R Int )');
  Ok('two-add',   '2 3 +',     '( R -- R Int )');
  Ok('dup-mul',   '2 DUP *',   '( R -- R Int )');
  Ok('cmp',       '<',         '( R Int Int -- R Bool )');
  Ok('lit-cmp',   '1 2 <',     '( R -- R Bool )');
  Ok('add-needs-two','+ +',    '( R Int Int Int -- R Int )');

  (* negative: type clashes and unknown words *)
  Bad('clash-add-bool', '1 2 < +');      (* + needs Int, finds a Bool on top *)
  Bad('clash-mid',      '1 2 < 3 +');    (* top two are Int, Bool: second clashes *)
  Bad('clash-swap-add', 'DUP < +');      (* < leaves Bool, + wants Int Int *)
  Bad('unknown-word',   'FOO');

  (* --- step 2: colon definitions, inference, annotations, recursion --- *)

  (* inference: SQ infers ( R Int -- R Int ) from DUP * , used at top level *)
  Ok('def-infer',   ': SQ DUP * ;  5 SQ',       '( R -- R Int )');
  Ok('def-poly',    ': DUP2 DUP ;  DUP2',       '( R a -- R a a )');
  Ok('def-chain',   ': SQ DUP * ; : QUAD SQ SQ ;  3 QUAD', '( R -- R Int )');
  Ok('def-only',    ': NOOP ;',                  '( R -- R )');

  (* annotation checked against the body, then usable *)
  Ok('annot-ok',    ': ADD1 ( Int -- Int ) 1 + ;  7 ADD1', '( R -- R Int )');
  Ok('annot-poly',  ': MYSWAP ( a b -- b a ) SWAP ;  MYSWAP', '( R a b -- R b a )');
  Bad('annot-bad',  ': BAD ( Int -- Bool ) 1 + ;');   (* body yields Int, not Bool *)
  (* an annotation more general than the body is narrowed to the principal type:
     the body forces the variable to a concrete type, so the stored signature is
     that concrete type, not the polymorphic claim *)
  Ok('annot-narrow',    ': W ( a -- a ) 5 + ;  3 W', '( R -- R Int )');
  Bad('annot-narrow-bad',   ': W ( a -- a ) 5 + ;  "hi" W');    (* W is ( Int -- Int ) *)
  Bad('annot-narrow-out',   ': W ( -- a ) 5 ;  W STRLEN');      (* W is ( -- Int ) *)
  Bad('annot-narrow-merge', ': W ( a b -- a ) + ;  "x" "y" W'); (* W is ( Int Int -- Int ) *)
  (* a genuinely polymorphic body keeps its annotation *)
  Ok('annot-genpoly', ': FIRST ( a b -- a ) DROP ;  FIRST', '( R a b -- R a )');

  (* recursion: requires an annotation; the annotated form checks (control flow
     is step 3, so this recurses unconditionally, which the checker types fine) *)
  Ok('rec-annot',   ': CD ( Int -- Int ) 1 - CD ; CD', '( R Int -- R Int )');
  Bad('rec-noannot',': LOOP1 DUP LOOP1 ;');   (* self-call without annotation *)
  (* RECURSE keyword is a self-call; it needs the annotation the same way *)
  Ok('recurse-kw',  ': FAC ( Int -- Int ) DUP 1 > IF DUP 1 - RECURSE * THEN ; 5 FAC',
                    '( R -- R Int )');
  Bad('recurse-noannot',': R1 DUP RECURSE ;');

  (* a later definition shadows; unknown still caught inside a body *)
  Bad('body-unknown',': BADBODY NOPE ;');

  (* --- step 3: typed control flow --- *)

  (* IF/ELSE/THEN: both arms same effect; here both leave one Int *)
  Ok('if-else',     ': ABS1 ( Int -- Int ) DUP 0 < IF 0 SWAP - ELSE THEN ;  5 ABS1',
                    '( R -- R Int )');
  Ok('if-both-push','1 2 < IF 10 ELSE 20 THEN', '( R -- R Int )');
  (* single-armed IF requires a neutral then-arm *)
  Ok('if-neutral',  ': BUMP? ( Int Bool -- Int ) IF 1 + THEN ;', '( R -- R )');
  Bad('if-arms-diff','1 2 < IF 10 ELSE THEN');   (* then leaves Int, else leaves nothing *)
  Bad('if-needs-bool','5 IF 1 ELSE 2 THEN');     (* IF wants Bool, gets Int *)
  Bad('if-single-nonneutral','1 2 < IF 5 THEN'); (* single-armed arm not neutral *)

  (* counted loop: body must be stack-neutral; consumes limit and index *)
  Ok('do-loop',     ': SUMLOOP ( Int Int -- ) DO LOOP ;', '( R -- R )');
  Ok('do-i',        ': USEI ( Int Int -- ) DO I DROP LOOP ;', '( R -- R )');
  Bad('do-nonneutral','3 0 DO 1 LOOP');          (* body pushes without dropping *)

  (* pre-test and post-test loops *)
  Ok('begin-until', ': CDOWN ( Int -- ) BEGIN 1 - DUP 0 = UNTIL DROP ;', '( R -- R )');
  Ok('begin-while', ': CW ( Int -- ) BEGIN DUP 0 > WHILE 1 - REPEAT DROP ;', '( R -- R )');
  Bad('until-nobool','BEGIN 1 UNTIL');           (* UNTIL body leaves Int, not Bool *)

  (* --- step 4: quotations and EXECUTE --- *)

  (* a quotation literal pushes a value of quotation type *)
  Ok('quot-lit',    '[: 2 + ;]', '( R -- R ( S Int -- S Int ) )');
  (* EXECUTE runs it: its input row matches the current stack *)
  Ok('quot-exec',   '5 [: 2 + ;] EXECUTE', '( R -- R Int )');
  (* APPLY is the polymorphic higher-order word, inferred (a quotation type in
     an annotation is not parsed yet, so this relies on inference) *)
  Ok('apply-use',   ': APPLY EXECUTE ; 5 [: 1 + ;] APPLY', '( R -- R Int )');
  (* a quotation that just dups: executing it over an Int leaves two *)
  Ok('quot-dup',    '7 [: DUP ;] EXECUTE', '( R -- R Int Int )');
  (* EXECUTE on a non-quotation is rejected *)
  Bad('exec-nonquot','5 EXECUTE');

  (* --- step 5: numeric overloading and conversions --- *)

  (* integer arithmetic still defaults to Int, both bare and with literals *)
  Ok('ov-add',      '+',         '( R Int Int -- R Int )');
  Ok('ov-int-add',  '2 3 +',     '( R -- R Int )');
  Ok('ov-cmp',      '<',         '( R Int Int -- R Bool )');
  (* real literals are recognized and drive the overload to Real *)
  Ok('real-lit',    '2.5',       '( R -- R Real )');
  Ok('real-add',    '2.0 3.0 +', '( R -- R Real )');
  Ok('real-mul',    '1.5 DUP *', '( R -- R Real )');
  Ok('real-cmp',    '2.0 3.0 <', '( R -- R Bool )');
  (* a free operand takes the type of its partner *)
  Ok('one-real',    '2.0 +',     '( R Real -- R Real )');
  Ok('one-int',     '2 +',       '( R Int -- R Int )');
  (* conversions *)
  Ok('to-real',     '5 >REAL',   '( R -- R Real )');
  Ok('to-int',      '2.0 >INT',  '( R -- R Int )');
  Ok('to-str',      '5 >STR',    '( R -- R String )');
  Ok('round-trip',  '5 >REAL >INT', '( R -- R Int )');
  (* an annotated Real definition infers a Real multiply from the input type *)
  Ok('real-def',    ': RSQ ( Real -- Real ) DUP * ;  2.0 RSQ', '( R -- R Real )');
  Ok('int-def',     ': ISQ ( Int -- Int ) DUP * ;  3 ISQ', '( R -- R Int )');
  (* mixing Int and Real without an explicit conversion is rejected *)
  Bad('mix-add',    '2 3.0 +');
  Bad('mix-def',    ': BAD ( Real -- Int ) 1 + ;');   (* Real arg + Int literal: mixed *)
  Bad('to-int-bad', '5 >INT');                        (* >INT wants a Real *)

  (* --- records and objects (FIELD .sel ( Type ); receiver on stack; no SELF) --- *)

  (* NEW makes an instance; the type prints by name *)
  Ok('obj-new',   'OBJECT POINT FIELD .X ( Int ) FIELD .Y ( Int ) END-OBJECT  POINT NEW',
                  '( R -- R POINT )');
  (* a field getter consumes the receiver and yields the field type *)
  Ok('obj-get',   'OBJECT POINT FIELD .X ( Int ) FIELD .Y ( Int ) END-OBJECT  POINT NEW .X',
                  '( R -- R Int )');
  (* a field setter consumes a value and the receiver *)
  Ok('obj-set',   'OBJECT POINT FIELD .X ( Int ) END-OBJECT  POINT NEW 5 SWAP .X!',
                  '( R -- R )');
  (* a method names the receiver with a local and reads two fields *)
  Ok('obj-method','OBJECT POINT FIELD .X ( Int ) FIELD .Y ( Int ) END-OBJECT  '
                + 'M: POINT .area { self } self .X self .Y * ;  POINT NEW .area',
                  '( R -- R Int )');
  (* stack-style method body (DUP) also works *)
  Ok('obj-method2','OBJECT POINT FIELD .X ( Int ) FIELD .Y ( Int ) END-OBJECT  '
                + 'M: POINT .area DUP .X SWAP .Y * ;  POINT NEW .area',
                  '( R -- R Int )');
  (* a field may hold an object type *)
  Ok('obj-objfield','OBJECT PT FIELD .X ( Int ) END-OBJECT  '
                + 'OBJECT SEG FIELD .A ( PT ) END-OBJECT  SEG NEW .A',
                  '( R -- R PT )');
  (* NEW runs .init, consuming its args; here one Int arg *)
  Ok('obj-init',  'OBJECT CIRCLE FIELD .R ( Int ) END-OBJECT  '
                + 'M: CIRCLE .init { r self } r self .R! self ;  5 CIRCLE NEW',
                  '( R -- R CIRCLE )');
  (* an object type is usable in an annotation *)
  Ok('obj-annot', 'OBJECT POINT FIELD .X ( Int ) END-OBJECT  '
                + ': ORIGINX? ( POINT -- Bool ) .X 0 = ;  POINT NEW ORIGINX?',
                  '( R -- R Bool )');
  (* inherited getter and inherited method, receiver re-typed to the child *)
  Ok('obj-inherit','OBJECT POINT FIELD .X ( Int ) FIELD .Y ( Int ) END-OBJECT  '
                + 'M: POINT .area { self } self .X self .Y * ;  '
                + 'OBJECT POINT3 EXTENDS POINT FIELD .Z ( Int ) END-OBJECT  '
                + 'POINT3 NEW .area',
                  '( R -- R Int )');
  Ok('obj-child-field','OBJECT POINT FIELD .X ( Int ) END-OBJECT  '
                + 'OBJECT POINT3 EXTENDS POINT FIELD .Z ( Int ) END-OBJECT  '
                + 'POINT3 NEW .Z',
                  '( R -- R Int )');
  (* the same selector name resolves per receiver type *)
  Ok('obj-selcoexist','OBJECT A FIELD .V ( Int ) END-OBJECT  '
                + 'OBJECT B FIELD .V ( Real ) END-OBJECT  A NEW .V B NEW .V',
                  '( R -- R Int Real )');
  (* a method that returns its receiver reports the type it was called on *)
  Ok('obj-self-return','OBJECT POINT FIELD .X ( Int ) END-OBJECT  '
                + 'M: POINT .setx { v self } v self .X! self ;  '
                + 'POINT NEW 3 SWAP .setx .X',
                  '( R -- R Int )');
  (* an inherited Self-returning .init yields the child, so child fields work *)
  Ok('obj-init-child','OBJECT BASE FIELD .A ( Int ) END-OBJECT  '
                + 'M: BASE .init { v self } v self .A! self ;  '
                + 'OBJECT SUB EXTENDS BASE FIELD .B ( Int ) END-OBJECT  '
                + '5 SUB NEW .B',
                  '( R -- R Int )');
  (* SUPER .sel calls the parent method on self, bypassing the override *)
  Ok('obj-super','OBJECT BASE FIELD .A ( Int ) END-OBJECT  '
                + 'M: BASE .init { v self } v self .A! self ;  '
                + 'OBJECT SUB EXTENDS BASE FIELD .B ( Int ) END-OBJECT  '
                + 'M: SUB .init { v self } v self SUPER .init 7 SWAP .B! self ;  '
                + '5 SUB NEW .A',
                  '( R -- R Int )');
  (* an override with a conforming effect (same Int result) is accepted *)
  Ok('obj-override-ok','OBJECT A FIELD .X ( Int ) END-OBJECT  '
                + 'M: A .get { self } self .X ;  '
                + 'OBJECT B EXTENDS A FIELD .Y ( Int ) END-OBJECT  '
                + 'M: B .get { self } self .X 1 + ;  B NEW .get',
                  '( R -- R Int )');
  (* an override that is equally polymorphic conforms: parent .echo returns its
     argument unchanged ( a -- a ), and the child does the same *)
  Ok('obj-override-general','OBJECT A FIELD .X ( Int ) END-OBJECT  '
                + 'M: A .echo { x self } x ;  '
                + 'OBJECT B EXTENDS A FIELD .Y ( Int ) END-OBJECT  '
                + 'M: B .echo { x self } x ;  5 B NEW .echo',
                  '( R -- R Int )');

  (* negatives *)
  Bad('obj-nonobj',  '5 .X');                           (* receiver not an object *)
  Bad('obj-notype',  'OBJECT POINT FIELD .X END-OBJECT'); (* field needs a ( Type ) *)
  Bad('obj-nomethod','OBJECT POINT FIELD .X ( Int ) END-OBJECT  POINT NEW .Q');
  Bad('obj-setclash','OBJECT POINT FIELD .X ( Int ) END-OBJECT  POINT NEW 1.5 SWAP .X!');
  Bad('obj-sealed',  'OBJECT POINT FIELD .X ( Int ) END-OBJECT  SEALED POINT  '
                + 'M: POINT .area { self } self .X ;');
  Bad('obj-redef',   'OBJECT POINT FIELD .X ( Int ) END-OBJECT  OBJECT POINT FIELD .Y ( Int ) END-OBJECT');
  Bad('obj-barenew', 'OBJECT POINT FIELD .X ( Int ) END-OBJECT  POINT DUP');
  (* a method returning a fresh parent (not self) is concrete, never re-typed:
     an inherited such method still yields the parent, so a child field is rejected *)
  Bad('obj-self-concrete','OBJECT BASE FIELD .A ( Int ) END-OBJECT  '
                + 'M: BASE .fresh { self } BASE NEW ;  '
                + 'OBJECT SUB EXTENDS BASE FIELD .B ( Int ) END-OBJECT  '
                + 'SUB NEW .fresh .B');
  Bad('obj-super-noparent','OBJECT BASE FIELD .A ( Int ) END-OBJECT  '
                + 'M: BASE .foo { self } self SUPER .bar ;');
  Bad('obj-super-toplevel','SUPER .foo');
  (* a non-conformant override: the child returns a String where the inherited
     method returns Int. Dispatch is dynamic, so a call typed against the parent
     would run it unsoundly; the override is rejected at M: *)
  Bad('obj-override-clash','OBJECT A FIELD .X ( Int ) END-OBJECT  '
                + 'M: A .get { self } self .X ;  '
                + 'OBJECT B EXTENDS A FIELD .Y ( Int ) END-OBJECT  '
                + 'M: B .get { self } "oops" ;');
  (* a specializing override is now rejected: parent .echo is polymorphic
     ( a -- a ), and the child pins it to Int ( Int -- Int ). A call typed at the
     parent could pass a non-Int and dispatch to the Int override. *)
  Bad('obj-override-specialize','OBJECT A FIELD .X ( Int ) END-OBJECT  '
                + 'M: A .echo { x self } x ;  '
                + 'OBJECT B EXTENDS A FIELD .Y ( Int ) END-OBJECT  '
                + 'M: B .echo { x self } x 1 + ;');

  (* --- object subtype polymorphism: a child is accepted where a parent input
     is expected (input-only, concrete object types; widening fixes the result
     at the declared parent type) --- *)
  Ok('sub-arg',     'OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + ': NAME-OF ( SHAPE -- Int ) .N ;  BOX NEW NAME-OF',
                  '( R -- R Int )');
  Ok('sub-grandchild','OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + 'OBJECT CUBE EXTENDS BOX FIELD .D ( Int ) END-OBJECT  '
                + ': NAME-OF ( SHAPE -- Int ) .N ;  CUBE NEW NAME-OF',
                  '( R -- R Int )');
  (* parent where a child is required: narrowing, rejected *)
  Bad('sub-narrow', 'OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + ': WIDTH-OF ( BOX -- Int ) .W ;  SHAPE NEW WIDTH-OF');
  (* a sibling is not a subtype *)
  Bad('sub-sibling','OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + 'OBJECT BALL EXTENDS SHAPE FIELD .R ( Int ) END-OBJECT  '
                + ': WIDTH-OF ( BOX -- Int ) .W ;  BALL NEW WIDTH-OF');
  (* widening fixes the result at the parent type, so a child field on the
     result is rejected (no narrowing through) *)
  Bad('sub-nowiden','OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + ': ID ( SHAPE -- SHAPE ) ;  BOX NEW ID .W');
  (* IF arms join to their common ancestor: a BOX arm and a SHAPE arm leave a
     SHAPE, so a SHAPE field reads from the result *)
  Ok('sub-branch', 'OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + ': PICK1 ( Bool -- SHAPE ) IF BOX NEW ELSE SHAPE NEW THEN ;  '
                + '1 2 < PICK1 .N',
                  '( R -- R Int )');
  (* two siblings join to their shared parent *)
  Ok('sub-branch-sib','OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + 'OBJECT ORB EXTENDS SHAPE FIELD .R ( Int ) END-OBJECT  '
                + ': PICK2 ( Bool -- SHAPE ) IF BOX NEW ELSE ORB NEW THEN ;  '
                + '1 2 < PICK2 .N',
                  '( R -- R Int )');
  (* the join widens to the ancestor, so a child-only field on the result is
     rejected (no narrowing through) *)
  Bad('sub-branch-child','OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT BOX EXTENDS SHAPE FIELD .W ( Int ) END-OBJECT  '
                + ': P2 ( Bool -- Int ) IF BOX NEW ELSE SHAPE NEW THEN .W ;');
  (* unrelated object types have no common ancestor, so the arms do not join *)
  Bad('sub-branch-unrel','OBJECT SHAPE FIELD .N ( Int ) END-OBJECT  '
                + 'OBJECT OTHER FIELD .Z ( Int ) END-OBJECT  '
                + ': P3 ( Bool -- SHAPE ) IF SHAPE NEW ELSE OTHER NEW THEN ;');

  (* --- generic (parametric) object types --- *)
  (* NEW on a generic reports the applied type over fresh argument variables *)
  Ok('gen-new',   'OBJECT ( Pair a b ) FIELD .fst ( a ) FIELD .snd ( b ) END-OBJECT  '
                + 'Pair NEW',
                  '( R -- R (Pair a b) )');
  (* a generic .init binds the arguments, so NEW reports the concrete instance *)
  Ok('gen-init',  'OBJECT ( Pair a b ) FIELD .fst ( a ) FIELD .snd ( b ) END-OBJECT  '
                + 'M: Pair .init { f s self } f self .fst! s self .snd! self ;  '
                + '42 "hi" Pair NEW',
                  '( R -- R (Pair Int String) )');
  (* field getters resolve their type from the instance arguments *)
  Ok('gen-get',   'OBJECT ( Pair a b ) FIELD .fst ( a ) FIELD .snd ( b ) END-OBJECT  '
                + 'M: Pair .init { f s self } f self .fst! s self .snd! self ;  '
                + '42 "hi" Pair NEW DUP .fst SWAP .snd',
                  '( R -- R Int String )');
  (* a one-parameter generic, used through a definition *)
  Ok('gen-box',   'OBJECT ( Box a ) FIELD .it ( a ) END-OBJECT  '
                + 'M: Box .init { v self } v self .it! self ;  '
                + ': boxed ( -- Int ) 7 Box NEW .it ;  boxed',
                  '( R -- R Int )');
  (* an applied-constructor annotation type parses and threads a value through *)
  Ok('gen-annot', 'OBJECT ( Pair a b ) FIELD .fst ( a ) FIELD .snd ( b ) END-OBJECT  '
                + ': idpair ( ( Pair a b ) -- ( Pair a b ) ) ;  '
                + 'M: Pair .init { f s self } f self .fst! s self .snd! self ;  '
                + '1 2 Pair NEW idpair .fst',
                  '( R -- R Int )');
  (* two instances at different arguments are distinct types *)
  Bad('gen-mismatch','OBJECT ( Box a ) FIELD .it ( a ) END-OBJECT  '
                + 'M: Box .init { v self } v self .it! self ;  '
                + '1 Box NEW "s" Box NEW = ');
  (* an applied-constructor annotation with the wrong argument count is rejected *)
  Bad('gen-arity','OBJECT ( Pair a b ) FIELD .fst ( a ) END-OBJECT  '
                + ': bad ( ( Pair a ) -- ) DROP ;');
  (* a generic head needs at least one parameter *)
  Bad('gen-noparam','OBJECT ( Pair ) FIELD .fst ( Int ) END-OBJECT');

  (* a field selector that shares a name with a core word (.r vs .R) is not
     shadowed: the receiver decides. Here .r reads the field, then core .R
     formats two Ints, so both resolve in one phrase. *)
  Ok('sel-corename','OBJECT T FIELD .r ( Int ) END-OBJECT  '
                + 'T NEW 7 OVER .r! .r  5 3 .R',
                  '( R -- R Int )');
  (* a type name that shares a name with a core word (a type BASE vs the core
     BASE variable) is a constructor only before NEW; used otherwise it reaches
     the shadowed core word. Here BASE NEW builds, then BASE @ reads the core. *)
  Ok('type-corename','OBJECT BASE FIELD .v ( Int ) END-OBJECT  '
                + 'BASE NEW 7 OVER .v! .v  BASE @ +',
                  '( R -- R Int )');

  (* --- step 7: typed error handling (RECOVER) --- *)

  (* protected and handler share one effect; both leave an Int *)
  Ok('rec-ok',      '5 [: 2 + ;] [: DROP 0 ;] RECOVER', '( R -- R Int )');
  (* the common input is inferred from the shared quotation effect *)
  Ok('rec-infer',   '[: 2 + ;] [: DROP 0 ;] RECOVER',   '( R Int -- R Int )');
  (* arms with different outputs are rejected (Int vs Bool) *)
  Bad('rec-clash',  '5 [: 2 + ;] [: DROP 1 2 < ;] RECOVER');
  (* the protected position must be a quotation, not a value *)
  Bad('rec-nonquot','5 6 [: 2 + ;] RECOVER');

  (* ABORT diverges: callable on any stack, its fresh output unifies with the
     fall-through arm of an IF, and code after it types against the declaration. *)
  Ok('abort-guard', ': G ( Int -- Int ) DUP 0 < IF ABORT THEN 1 + ;  5 G',
                    '( R -- R Int )');
  Ok('abort-else',  ': PICK1 ( flag -- Int ) IF 5 ELSE ABORT THEN ;  0 1 > PICK1',
                    '( R -- R Int )');
  Ok('abort-recover',
     '5 [: DUP 0 = IF ABORT THEN 1 + ;] [: DROP -1 ;] RECOVER',
     '( R -- R Int )');
  (* ?ABORT is a conditional abort carrying a string message; TYPE prints a
     string exactly. The message can be computed, not just a literal. *)
  Ok('qabort-recover',
     '5 [: DUP 0 = "zero" ?ABORT 1 + ;] [: DROP -1 ;] RECOVER',
     '( R -- R Int )');
  Ok('qabort-guard',
     ': CHK ( Int -- Int ) DUP 0 < "neg" ?ABORT ;  7 CHK',
     '( R -- R Int )');
  Ok('type-print', '"hi" TYPE', '( R -- R )');
  Bad('qabort-flagtype', '5 "x" ?ABORT');    (* flag must be Bool, not Int *)
  Bad('qabort-flagonly', '1 1 = ?ABORT');     (* needs a string message too *)

  (* RECOVER-WHY passes the error message to the handler: the handler takes the
     protected inputs plus a String, and leaves the same output. *)
  Ok('recwhy-ok',
     '10 0 [: DUP 0 = "z" ?ABORT / ;] [: TYPE CR 2DROP -1 ;] RECOVER-WHY',
     '( R -- R Int )');
  Bad('recwhy-nomsg',
      '10 0 [: / ;] [: 2DROP -1 ;] RECOVER-WHY');   (* handler must take the message *)
  Bad('recwhy-outclash',
      '10 0 [: / ;] [: 2DROP DROP 1 2 < ;] RECOVER-WHY'); (* arms leave Int vs Bool *)
  Bad('type-nonstr', '5 TYPE');            (* TYPE needs a string *)

  (* --- typed-core words (for the engine gate) --- *)

  Ok('tc-strlit',  '"hello"',        '( R -- R String )');
  Ok('tc-strlit-sp','"a b c"',       '( R -- R String )');
  Ok('tc-strlen',  '"hi" STRLEN',    '( R -- R Int )');
  Ok('tc-concat',  '"a" "b" CONCAT', '( R -- R String )');
  Ok('tc-substr',  '"abcd" 1 2 SUBSTR', '( R -- R String )');
  Ok('tc-dot',     '5 .',            '( R -- R )');
  Ok('tc-cr',      'CR',             '( R -- R )');
  Ok('tc-abs',     '-3 ABS',         '( R -- R Int )');
  Ok('tc-minmax',  '3 9 MIN 2 MAX',  '( R -- R Int )');
  (* equality is polymorphic over a shared type; ordering stays numeric *)
  Ok('tc-eq-int',  '5 5 =',          '( R -- R Bool )');
  Ok('tc-eq-str',  '"a" "a" =',      '( R -- R Bool )');
  Ok('tc-neq',     '"a" "b" <>',     '( R -- R Bool )');
  Bad('tc-eq-clash','5 "a" =');      (* different types cannot be compared *)
  Bad('tc-ord-str', '"a" "b" <');    (* ordering needs numbers *)
  Bad('tc-concat-int','1 2 CONCAT'); (* CONCAT needs strings *)

  (* --- memory and defining words --- *)

  Ok('mem-var',    'VARIABLE V  V',        '( R -- R (Addr Int) )');
  Ok('mem-fetch',  'VARIABLE V  V @',      '( R -- R Int )');
  Ok('mem-store',  'VARIABLE V  42 V !',   '( R -- R )');
  Ok('mem-roundtrip','VARIABLE V  7 V !  V @', '( R -- R Int )');
  Ok('mem-plusstore','VARIABLE V  1 V +!','( R -- R )');
  Ok('mem-cells',  '3 CELLS',              '( R -- R Int )');
  Ok('mem-celladd','VARIABLE V  V 1 CELLS +', '( R -- R (Addr Int) )');
  Ok('mem-cellplus','VARIABLE V  V CELL+', '( R -- R (Addr Int) )');
  Ok('mem-diff',   'VARIABLE V  V V -',    '( R -- R Int )');
  Ok('mem-buffer', '16 BUFFER: B  B',      '( R -- R (Addr Int) )');
  Ok('mem-const',  '42 CONSTANT ANSWER  ANSWER', '( R -- R Int )');
  Ok('mem-const-str','"hi" CONSTANT G  G STRLEN', '( R -- R Int )');
  Ok('mem-value',  '0 VALUE CT  5 TO CT  CT', '( R -- R Int )');
  Ok('mem-value-use','0 VALUE CT  CT 1 + TO CT', '( R -- R )');

  (* introspection words: stack-neutral, SEE and WORDS parse a following name *)
  Ok('intro-words', 'WORDS',                '( R -- R )');
  Ok('intro-words-pfx','WORDS DUP',         '( R -- R )');
  Ok('intro-see',  ': F DUP ;  SEE F',      '( R -- R )');
  Ok('intro-dump', 'VARIABLE V  V 4 DUMP',  '( R -- R )');
  Bad('intro-see-noname', 'SEE');
  Bad('intro-dump-badaddr', '1 2 DUMP');

  (* compound-type annotations (Stage 0): a signature can name ( Addr T ), so an
     address-passing word can be annotated, concretely or polymorphically *)
  Ok('ann-addr-conc',': FETCH ( ( Addr Int ) -- Int ) @ ;  VARIABLE V  7 V !  V FETCH',
                     '( R -- R Int )');
  Ok('ann-addr-poly',': GET ( ( Addr a ) -- a ) @ ;  VARIABLE V  9 V !  V GET',
                     '( R -- R Int )');
  Ok('ann-addr-store',': PUT ( Int ( Addr Int ) -- ) ! ;  VARIABLE V  3 V PUT  V @',
                     '( R -- R Int )');
  Ok('ann-addr-nest',': GG ( ( Addr ( Addr a ) ) -- ( Addr a ) ) @ ;',
                     '( R -- R )');
  (* a byte-heap cell holds an Int, so ! and @ reject a wider element type (a
     Real cell must use F!/F@); storing an address into a cell stays sound *)
  Bad('cell-store-real',': SR ( Real ( Addr Real ) -- ) ! ;');
  Bad('cell-fetch-real',': FR ( ( Addr Real ) -- Real ) @ ;');
  Ok('cell-store-addr',': SA ( ( Addr Int ) ( Addr ( Addr Int ) ) -- ) ! ;',
                     '( R -- R )');

  (* --- number base and formatted/pictured output --- *)
  Ok('base-var',    'BASE',       '( R -- R (Addr Int) )');
  Ok('base-fetch',  'BASE @',     '( R -- R Int )');
  Ok('hex-neutral', 'HEX',        '( R -- R )');
  Ok('decimal-neutral','DECIMAL', '( R -- R )');
  Ok('dotr',        '.R',         '( R Int Int -- R )');
  Ok('udotr',       'U.R',        '( R Int Int -- R )');
  (* base-explicit prefix literals are Int; a bare non-decimal literal is not *)
  Ok('lit-hex',     '$FF',        '( R -- R Int )');
  Ok('lit-bin',     '%1010',      '( R -- R Int )');
  Ok('lit-dec-pfx', '#99',        '( R -- R Int )');
  Ok('lit-hex-neg', '$-1A',       '( R -- R Int )');
  Bad('lit-hex-over','$FFFFFFFFF');          (* exceeds 32-bit *)
  Bad('lit-bare-hex','FF');                  (* bare hex depends on runtime BASE *)
  (* pictured output idiom: value threads across <# # #S; HOLD/SIGN take a top
     operand; #> ends with the String *)
  Ok('pic-digits',  '255 <# #S #>', '( R -- R String )');
  Ok('pic-one',     '255 <# # #>',  '( R -- R String )');
  Ok('pic-hold',    '5 <# #S 46 HOLD #>', '( R -- R String )');
  Ok('pic-signed',  '-42 DUP ABS <# #S SWAP SIGN #>', '( R -- R String )');
  Bad('pic-result-str','255 <# #S #> 1 +');  (* #> yields a String, not an Int *)

  (* --- execution tokens: ' ['] EXECUTE DEFER IS >BODY --- *)
  (* ' name pushes a quotation carrying the word's effect; EXECUTE runs it *)
  Ok('tick-exec',   '5 '' DUP EXECUTE', '( R -- R Int Int )');
  Ok('tick-poly',   '1 2 '' SWAP EXECUTE', '( R -- R Int Int )');
  Ok('bracket-exec','5 ['']  DUP EXECUTE', '( R -- R Int Int )');
  (* DEFER declares an effect; IS checks the assigned token; the call uses it *)
  Ok('defer-is',
     'DEFER G ( Int -- Int )  : I1 ( Int -- Int ) 1 + ;  '' I1 IS G  5 G',
     '( R -- R Int )');
  Bad('defer-noann', 'DEFER H');             (* required effect annotation missing *)
  Bad('is-mismatch',
      'DEFER G2 ( Int -- Int )  : S2 ( String -- Int ) STRLEN ;  '' S2 IS G2');
  Bad('tick-literal', ''' 5');               (* ' needs a word name, not a literal *)
  Bad('tick-unknown', ''' NOSUCH');          (* unknown word *)
  (* >BODY takes an execution token and yields the (Addr Int) data field *)
  Ok('tobody',      'VARIABLE V  '' V >BODY', '( R -- R (Addr Int) )');
  Ok('tobody-fetch','VARIABLE V  '' V >BODY @', '( R -- R Int )');
  (* quotation types in annotations: a nested effect, element names shared with
     the enclosing annotation, each quotation on its own row. The effect checked
     is the whole program's, so each case uses the annotated word. *)
  Ok('ann-quot-apply',
     ': APPLY1 ( a ( a -- b ) -- b ) EXECUTE ;  5 [: 1 + ;] APPLY1',
     '( R -- R Int )');
  Ok('ann-quot-str',
     ': APPLY1 ( a ( a -- b ) -- b ) EXECUTE ;  5 [: >STR ;] APPLY1',
     '( R -- R String )');
  Ok('ann-quot-neutral',
     ': RUN0 ( ( -- ) -- ) EXECUTE ;  [: ;] RUN0',
     '( R -- R )');
  Ok('ann-quot-veceach',
     ': WALK ( ( Vector a ) ( a -- ) -- ) VEC-EACH ;'
     + '  VEC-NEW 5 OVER VEC-PUSH [: DROP ;] WALK',
     '( R -- R )');
  Bad('ann-quot-mismatch',
      ': APPLYR ( ( Real -- Real ) -- ) 1 SWAP EXECUTE DROP ;'); (* feeds Int to a Real quot *)
  Bad('ann-quot-badout',
      ': BADQ ( ( -- Int ) -- String ) EXECUTE ;'); (* body yields Int, ann String *)

  (* negatives *)
  Bad('mem-store-clash','VARIABLE V  "x" V !');  (* store String into Addr Int *)
  Bad('mem-fetch-int',  '5 @');                  (* @ needs an address *)
  Bad('mem-to-clash',   '0 VALUE CT  "x" TO CT');(* TO type mismatch *)
  Bad('ann-addr-out',   ': BAD ( ( Addr Int ) -- Real ) @ ;'); (* body Int, ann Real *)
  Bad('ann-addr-bad',   ': BAD ( ( Addr ) -- Int ) @ ;');      (* Addr needs an element *)
  Bad('ann-ctor-unknown',': BAD ( ( List a ) -- a ) DROP 0 ;'); (* no such constructor *)

  (* generic vector (Stage 1): one parametric container, element type erased at
     run time *)
  Ok('vec-new',   'VEC-NEW',                  '( R -- R (Vector a) )');
  Ok('vec-len',   'VEC-NEW VEC-LEN',          '( R -- R Int )');
  Ok('vec-push',  'VEC-NEW 5 OVER VEC-PUSH',  '( R -- R (Vector Int) )');
  Ok('vec-at',    'VEC-NEW 5 OVER VEC-PUSH 0 VEC-AT', '( R -- R Int )');
  Ok('vec-str',   'VEC-NEW "x" OVER VEC-PUSH 0 VEC-AT', '( R -- R String )');
  Ok('vec-poly',  ': FIRST ( ( Vector a ) -- a ) 0 VEC-AT ;  VEC-NEW 3 OVER VEC-PUSH FIRST',
                  '( R -- R Int )');
  Ok('vec-pop',   'VEC-NEW 5 OVER VEC-PUSH VEC-POP', '( R -- R Int )');
  Ok('vec-each',  'VEC-NEW 5 OVER VEC-PUSH [: DROP ;] VEC-EACH', '( R -- R )');
  Bad('vec-mix',  'VEC-NEW 5 OVER VEC-PUSH "x" OVER VEC-PUSH'); (* one vector, two types *)
  Bad('vec-each-noneutral', 'VEC-NEW 5 OVER VEC-PUSH [: 1 + ;] VEC-EACH'); (* callback not element-neutral *)
  Bad('vec-elem-addr','VEC-NEW @');            (* a vector is not an address *)
  Bad('vec-const-poly','VEC-NEW CONSTANT V');  (* value restriction: undetermined element *)
  Bad('mem-to-notvalue','VARIABLE V  5 TO V');   (* V is not a VALUE *)
  Bad('mem-const-noname','42 CONSTANT');         (* missing name *)

  (* --- CREATE / DOES> and data-space commas --- *)

  (* a plain CREATE makes a word that pushes its data address *)
  Ok('cr-plain',   'CREATE TBL  TBL',        '( R -- R (Addr Int) )');
  Ok('cr-comma',   'CREATE TBL 2 , 3 ,  TBL @', '( R -- R Int )');
  Ok('cr-index',   'CREATE TBL 2 , 3 ,  TBL 1 CELLS + @', '( R -- R Int )');
  Ok('cr-allot',   'CREATE BUF 100 ALLOT  BUF', '( R -- R (Addr Int) )');
  (* a defining word with DOES>: MYCONST builds a word that fetches its cell *)
  Ok('does-const', ': MYCONST CREATE , DOES> @ ;  42 MYCONST ANSWER  ANSWER',
                   '( R -- R Int )');
  (* the defining word consumes its initializer *)
  Ok('does-consume',': MYCONST CREATE , DOES> @ ;  42 MYCONST ANSWER',
                   '( R -- R )');
  (* a DOES> word that takes a runtime argument below the data address *)
  Ok('does-array', ': ARR CREATE CELLS ALLOT DOES> SWAP CELLS + ;  '
                 + '5 ARR SCORES  2 SCORES @',
                   '( R -- R Int )');
  Ok('does-array-store',': ARR CREATE CELLS ALLOT DOES> SWAP CELLS + ;  '
                 + '5 ARR SCORES  99 0 SCORES !',
                   '( R -- R )');
  (* a defining word with no DOES> gives the created word CREATE''s own effect *)
  Ok('def-nodoes', ': MAKEBUF CREATE 100 ALLOT ;  MAKEBUF B  B',
                   '( R -- R (Addr Int) )');

  (* negatives *)
  Bad('cr-noname',  'CREATE');                    (* missing name *)
  Bad('does-bare',  'DOES> @');                    (* DOES> outside a defining word *)
  Bad('does-arg-clash',': MYCONST CREATE , DOES> @ ;  "x" MYCONST BADC');
  Bad('comma-str',  'CREATE TBL "x" ,');           (* , needs an Int *)

  (* --- typed return stack: >R R> R@ --- *)

  (* stash the top, operate below it, restore it with its type intact *)
  Ok('rs-nipmid',  ': NIPMID ( a b c -- a c ) >R DROP R> ;  1 2 3 NIPMID',
                   '( R -- R Int Int )');
  (* R@ peeks the saved type without consuming it: a DUP via the return stack *)
  Ok('rs-rat',     ': RDUP ( n -- n n ) >R R@ R> ;  5 RDUP',
                   '( R -- R Int Int )');
  (* the moved type is tracked: a String round-trips as a String *)
  Ok('rs-type',    ': RID ( s -- s ) >R R> ;  "hi" RID STRLEN',
                   '( R -- R Int )');
  (* nested stash is LIFO and type-correct *)
  Ok('rs-nested',  '1 2 >R >R R> R>',           '( R -- R Int Int )');
  (* the return stack may be non-empty across a control structure: the value is
     stashed, an IF runs on a separate flag, then the value is restored *)
  Ok('rs-across-if',': F ( Bool n -- n ) >R IF THEN R> ;  3 2 < 5 F',
                   '( R -- R Int )');
  (* and across a loop, as long as the body is neutral *)
  Ok('rs-across-do',': G ( n -- n ) >R 3 0 DO LOOP R> ;  7 G',
                   '( R -- R Int )');
  (* the loop index is on its own control stack, not the return stack, so I may
     be read even while a >R item is stashed in the body (no aliasing) *)
  Ok('rs-i-stash', ': H ( n -- ) 0 DO 9 >R I DROP R> DROP LOOP ;  5 H',
                   '( R -- R )');

  (* negatives *)
  Bad('rs-leak',    ': BADR 5 >R ;');               (* unbalanced at ; *)
  Bad('rs-empty',   ': BADR R> ;');                 (* R> with empty return stack *)
  Bad('rs-rat-empty',': BADR R@ ;');                (* R@ with empty return stack *)
  Bad('rs-if-leak', ': BADR ( f -- ) IF 5 >R THEN ;'); (* then arm leaks a stash *)
  Bad('rs-if-type', ': BADR ( f -- ) IF 1 >R ELSE "x" >R THEN R> DROP ;'); (* arms differ *)
  Bad('rs-do-leak', ': BADR ( n -- ) 0 DO 5 >R LOOP ;');  (* body not RS-neutral *)
  Bad('rs-quot-leak','[: 5 >R ;]');                 (* quotation leaks a stash *)
  Bad('rs-top-leak','5 >R');                        (* top-level unbalanced *)

  (* --- named locals { ... } --- *)

  (* the classic: bind two args by name, right to left *)
  Ok('loc-avg',    ': AVG { a b } a b + 2 / ;  10 20 AVG',  '( R -- R Int )');
  (* a local reads its bound type; inference flows back to the binding site *)
  Ok('loc-infer',  ': F { a } a a + ;  5 F',               '( R -- R Int )');
  (* locals bind polymorphically when the body does not constrain them *)
  Ok('loc-poly',   ': SWAP2 { a b } b a ;  1 2 SWAP2',      '( R -- R Int Int )');
  (* a local keeps its declared type under an annotation *)
  Ok('loc-annot',  ': G ( Int Int -- Int ) { a b } a b - ;  7 3 G', '( R -- R Int )');
  (* a local carries a String type *)
  Ok('loc-str',    ': H { s } s STRLEN ;  "hello" H',      '( R -- R Int )');
  (* a quotation may read an enclosing local *)
  Ok('loc-quot',   ': K { n } [: n + ;] ;  5 K',
                   '( R -- R ( S Int -- S Int ) )');
  (* locals are frame-scoped: the name is unknown outside its definition *)
  Bad('loc-scope', ': P { a } a ;  a');                    (* a not visible here *)
  (* locals are read-only: TO rejects a local (it is not a VALUE) *)
  Bad('loc-noto',  ': Q { a } 5 TO a ;');
  Bad('loc-nobrace',': R2 { a b a ;');                     (* missing } *)

  WriteLn;
  if Failures = 0 then
  begin
    WriteLn('TC-CHECK PASSED');
    Halt(0);
  end
  else
  begin
    WriteLn('TC-CHECK FAILED (', Failures, ' failures)');
    Halt(1);
  end;
end.
