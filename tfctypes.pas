unit tfctypes;

(* tfc v2 static type system, step 1: the stack-effect algebra and unifier.

   This unit is standalone and has no dependency on the v1 engine. It represents
   row-polymorphic stack effects, unifies them, and composes a sequence of word
   signatures over a token stream into one effect (or a located error). It is the
   critical-path piece of the v2 plan (see V2-SPEC.md), built and tested in
   isolation before any engine fork.

   An effect is written ( inputs -- outputs ). Lowercase a b c are element type
   variables (one stack slot); uppercase R S T are row variables (the untouched
   rest of the stack). Elements are stored bottom-to-top: index 0 is the deepest
   explicit slot, the high index is the top of stack. *)

{$MODE OBJFPC}
{$H+}

interface

type
  TBaseType = (btInt, btReal, btBool, btString);
  TTermKind = (tkBase, tkElemVar, tkQuot, tkObj, tkAddr, tkSelf, tkVec);

  PTerm = ^TTerm;
  PEffect = ^TEffect;

  (* A stack: explicit element terms (bottom-to-top) over a row variable that
     stands for the deeper, untouched rest. *)
  TStackType = record
    Elems: array of PTerm;
    Row: Integer;          (* row variable id *)
  end;

  TTerm = record
    Kind: TTermKind;
    Base: TBaseType;       (* tkBase *)
    VarId: Integer;        (* tkElemVar *)
    QEff: PEffect;         (* tkQuot *)
    ObjId: Integer;        (* tkObj: index into the type table *)
    Elem: PTerm;           (* tkAddr: pointed-at element; tkVec: element type *)
    Args: array of PTerm;  (* tkObj: type arguments of a generic type, else empty *)
  end;

  TEffect = record
    Inp: TStackType;
    Outp: TStackType;
  end;

(* Run the checker over a space-separated token stream. On success returns True
   and sets EffStr to the composed effect, canonically printed. On failure
   returns False and sets ErrMsg to a located message naming the offending
   token. Integer-literal tokens push Int; every other token must be in the core
   signature table. *)
function CheckProgram(const Src: AnsiString; out EffStr: AnsiString;
  out ErrMsg: AnsiString): Boolean;

(* Free all type terms allocated so far and reset the fresh-variable counters.
   CheckProgram calls this at entry; exposed for a test driver that wants to
   reclaim between runs. *)
procedure ResetTypes;

(* Incremental gate interface. Instead of re-checking all accepted source on each
   unit (quadratic), the gate checks one unit against a persistent context carried
   forward between units. CheckUnit type-checks a single unit (a definition, an
   object, or a top-level phrase) against the persistent context and the running
   top-level stack, leaving its new declarations staged but not yet committed. If
   the unit then runs without faulting, the caller invokes CommitUnit to fold its
   declarations and resulting stack into the persistent context; otherwise it is
   simply dropped and the context is unchanged. See the design note in V2-SPEC.md. *)
function CheckUnit(const UnitSrc: AnsiString; out EffStr: AnsiString;
  out ErrMsg: AnsiString): Boolean;
procedure CommitUnit;

(* Start a fresh persistent context (empty), for engine init or shutdown. *)
procedure InitUnitContext;
(* Capture the current persistent context as the reset base, called once after
   the prelude and baked library have loaded through the gate. *)
procedure CaptureUnitBase;
(* Drop user declarations back to the captured base (for ResetEngine). *)
procedure ResetUnitContext;

implementation

uses SysUtils;

var
  (* Arena of every allocated term and effect, freed wholesale by ResetTypes. *)
  TermArena: array of PTerm;
  EffArena: array of PEffect;

  (* Element-variable bindings: ElemBind[id] is the bound term, or nil. *)
  ElemBind: array of PTerm;
  (* Row-variable bindings: a bound row expands to a whole stack (elems + row). *)
  RowBound: array of Boolean;
  RowVal: array of TStackType;

type
  (* A method or field accessor: a selector and its external effect template.
     The receiver is the top input element, a concrete object type. *)
  TMethodDef = record
    Sel: ShortString;
    Eff: PEffect;
  end;

  (* A nominal object (record) type: a name, an optional single parent, a sealed
     flag, and a method table that already includes inherited entries re-typed to
     this type. Field access is desugared into getter/setter methods, so fields
     need no separate table here. *)
  TTypeDesc = record
    Name: ShortString;
    Parent: Integer;           (* -1 for none *)
    Sealed: Boolean;
    Methods: array of TMethodDef;
    (* Element-variable ids of a generic type's parameters, in order, empty for a
       plain type. A generic type's receiver is the applied form (Name p0 p1 ...)
       with these ids, so field and method effects are templates over them and a
       call site binds them from the actual arguments. *)
    Params: array of Integer;
  end;

var
  (* The object types declared by the program, persistent across its definitions
     and reset per run. Method effect pointers live in EffArena, freed there. *)
  TypeTable: array of TTypeDesc;

  (* The type whose method body is being checked, or -1 at the top level. A
     Self term unifies with this concrete type (so field accessors, which have
     concrete receivers, compose against `self`), and SUPER reads its parent. *)
  CurSelfType: Integer = -1;

  (* Set only while matching a word's declared input against the running stack
     (in ComposeEffect), so a child object is accepted where a parent is
     expected. It is off everywhere else, so branch, loop, and annotation
     agreement stay exact, and it is cleared when recursing into a quotation or
     Addr element, which keep those invariant. *)
  SubtypeInputs: Boolean = False;

procedure ResetTypes;
var i: Integer;
begin
  for i := 0 to High(TermArena) do Dispose(TermArena[i]);
  for i := 0 to High(EffArena) do Dispose(EffArena[i]);
  SetLength(TermArena, 0);
  SetLength(EffArena, 0);
  SetLength(ElemBind, 0);
  SetLength(RowBound, 0);
  SetLength(RowVal, 0);
  SetLength(TypeTable, 0);
  CurSelfType := -1;
end;

(* --- allocation and fresh variables --- *)

function NewTerm: PTerm;
begin
  New(Result);
  SetLength(TermArena, Length(TermArena) + 1);
  TermArena[High(TermArena)] := Result;
end;

function MkBase(b: TBaseType): PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkBase;
  Result^.Base := b;
end;

function MkObj(id: Integer): PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkObj;
  Result^.ObjId := id;
  SetLength(Result^.Args, 0);
end;

(* A generic object type applied to type arguments, e.g. (Pair Int String). *)
function MkObjA(id: Integer; const args: array of PTerm): PTerm;
var k: Integer;
begin
  Result := NewTerm;
  Result^.Kind := tkObj;
  Result^.ObjId := id;
  SetLength(Result^.Args, Length(args));
  for k := 0 to High(args) do Result^.Args[k] := args[k];
end;

(* The receiver type inside a method body: the "Self type". It stands for the
   static receiver type at each call site (substituted there), so a method that
   returns its receiver reports the exact type it was called on, including a
   child when the method was inherited from a parent. *)
function MkSelf: PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkSelf;
end;

function MkAddr(elem: PTerm): PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkAddr;
  Result^.Elem := elem;
end;

function MkVec(elem: PTerm): PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkVec;
  Result^.Elem := elem;
end;

function FreshElem: PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkElemVar;
  Result^.VarId := Length(ElemBind);
  SetLength(ElemBind, Length(ElemBind) + 1);
  ElemBind[High(ElemBind)] := nil;
end;

(* An element-variable term for an existing variable id (one FreshElem already
   allocated), used to refer to a generic type's parameter. *)
function MkElem(id: Integer): PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkElemVar;
  Result^.VarId := id;
end;

function FreshRow: Integer;
begin
  Result := Length(RowBound);
  SetLength(RowBound, Result + 1);
  SetLength(RowVal, Result + 1);
  RowBound[Result] := False;
end;

function MkQuot(e: PEffect): PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkQuot;
  Result^.QEff := e;
end;

function NewEffect(const inp, outp: TStackType): PEffect;
begin
  New(Result);
  SetLength(EffArena, Length(EffArena) + 1);
  EffArena[High(EffArena)] := Result;
  Result^.Inp := inp;
  Result^.Outp := outp;
end;

(* Build a stack from a row id and a bottom-to-top list of element terms. *)
function Stk(row: Integer; const elems: array of PTerm): TStackType;
var i: Integer;
begin
  Result.Row := row;
  SetLength(Result.Elems, Length(elems));
  for i := 0 to High(elems) do Result.Elems[i] := elems[i];
end;

(* --- resolution and normalization --- *)

(* Follow element-variable bindings to the term's current form. *)
function Resolve(t: PTerm): PTerm;
begin
  Result := t;
  while (Result^.Kind = tkElemVar) and (ElemBind[Result^.VarId] <> nil) do
    Result := ElemBind[Result^.VarId];
end;

(* Expand any bound row at the tail, so the result's Row is a free row variable
   and all currently-known elements are explicit (bound-row elements sit deeper,
   at the front). *)
function NormStack(const s: TStackType): TStackType;
var
  tail: TStackType;
  i, nt: Integer;
begin
  Result.Row := s.Row;
  SetLength(Result.Elems, 0);
  if (s.Row >= 0) and RowBound[s.Row] then
  begin
    tail := NormStack(RowVal[s.Row]);
    nt := Length(tail.Elems);
    SetLength(Result.Elems, nt + Length(s.Elems));
    for i := 0 to nt - 1 do Result.Elems[i] := tail.Elems[i];
    for i := 0 to High(s.Elems) do Result.Elems[nt + i] := s.Elems[i];
    Result.Row := tail.Row;
  end
  else
    Result := s;
end;

(* --- occurs checks --- *)

function OccursElem(v: Integer; t: PTerm): Boolean; forward;

function OccursElemStack(v: Integer; const s: TStackType): Boolean;
var i: Integer;
begin
  for i := 0 to High(s.Elems) do
    if OccursElem(v, s.Elems[i]) then Exit(True);
  Result := False;
end;

function OccursElem(v: Integer; t: PTerm): Boolean;
var i: Integer;
begin
  t := Resolve(t);
  case t^.Kind of
    tkBase: Result := False;
    tkElemVar: Result := (t^.VarId = v);
    tkQuot: Result := OccursElemStack(v, t^.QEff^.Inp) or
                      OccursElemStack(v, t^.QEff^.Outp);
    tkAddr, tkVec: Result := OccursElem(v, t^.Elem);
    tkObj: begin
      Result := False;
      for i := 0 to High(t^.Args) do
        if OccursElem(v, t^.Args[i]) then Exit(True);
    end;
  else
    Result := False;
  end;
end;

(* Does row variable r appear as a stack tail anywhere in term t? *)
function OccursRowTerm(r: Integer; t: PTerm): Boolean; forward;

function OccursRowStack(r: Integer; const s0: TStackType): Boolean;
var s: TStackType; i: Integer;
begin
  s := NormStack(s0);
  if s.Row = r then Exit(True);
  for i := 0 to High(s.Elems) do
    if OccursRowTerm(r, s.Elems[i]) then Exit(True);
  Result := False;
end;

function OccursRowTerm(r: Integer; t: PTerm): Boolean;
var i: Integer;
begin
  t := Resolve(t);
  if t^.Kind = tkQuot then
    Result := OccursRowStack(r, t^.QEff^.Inp) or OccursRowStack(r, t^.QEff^.Outp)
  else if (t^.Kind = tkAddr) or (t^.Kind = tkVec) then
    Result := OccursRowTerm(r, t^.Elem)
  else if t^.Kind = tkObj then
  begin
    Result := False;
    for i := 0 to High(t^.Args) do
      if OccursRowTerm(r, t^.Args[i]) then Exit(True);
  end
  else
    Result := False;
end;

(* Does a free (unbound) element variable appear anywhere in t? *)
function HasFreeElem(t: PTerm): Boolean; forward;

function HasFreeElemStack(const s0: TStackType): Boolean;
var s: TStackType; i: Integer;
begin
  s := NormStack(s0);
  for i := 0 to High(s.Elems) do
    if HasFreeElem(s.Elems[i]) then Exit(True);
  Result := False;
end;

function HasFreeElem(t: PTerm): Boolean;
var i: Integer;
begin
  t := Resolve(t);
  case t^.Kind of
    tkElemVar: Result := True;
    tkAddr, tkVec: Result := HasFreeElem(t^.Elem);
    tkQuot: Result := HasFreeElemStack(t^.QEff^.Inp) or HasFreeElemStack(t^.QEff^.Outp);
    tkObj: begin
      Result := False;
      for i := 0 to High(t^.Args) do
        if HasFreeElem(t^.Args[i]) then Exit(True);
    end;
  else
    Result := False;
  end;
end;

(* True if t is a mutable container (Vector or Addr) whose element type still has
   a free element variable. The value restriction: such a value must not be
   captured by a CONSTANT or VALUE, because that binding aliases one container
   while its element type would be generalized and instantiated fresh per use, so
   the same container could be written and read at different element types. A
   word that allocates a fresh container per call is unaffected. *)
function ContainerFreeElem(t: PTerm): Boolean;
begin
  t := Resolve(t);
  if (t^.Kind = tkVec) or (t^.Kind = tkAddr) then
    Result := HasFreeElem(t^.Elem)
  else
    Result := False;
end;

(* --- unification --- *)

var
  UnifyErr: AnsiString;

(* Is type c the same as p or a descendant of it? Walks the single-parent chain,
   which the type table already records. Used to accept a child object where a
   parent is expected, at word-input positions only (see SubtypeInputs). *)
function IsSubtype(c, p: Integer): Boolean;
begin
  while c >= 0 do
  begin
    if c = p then Exit(True);
    c := TypeTable[c].Parent;
  end;
  Result := False;
end;

(* Nearest common ancestor of two object types, or -1 if they share none. Walk
   x upward and return the first type that is an ancestor of, or equal to, y.
   Used to join the arms of an IF to their least common supertype. *)
function CommonAncestor(x, y: Integer): Integer;
begin
  while x >= 0 do
  begin
    if IsSubtype(y, x) then Exit(x);
    x := TypeTable[x].Parent;
  end;
  Result := -1;
end;

function TermStr(t: PTerm): AnsiString; forward;

function UnifyTerm(a, b: PTerm): Boolean; forward;
function UnifyStack(const a, b: TStackType): Boolean; forward;

function UnifyEffect(a, b: PEffect): Boolean;
begin
  Result := UnifyStack(a^.Inp, b^.Inp) and UnifyStack(a^.Outp, b^.Outp);
end;

(* Match two effects (a quotation's) or two Addr elements with object subtyping
   turned off, so they stay invariant: a quotation argument and a reference cell
   must match exactly, never by widening. *)
function UnifyEffectInvariant(a, b: PEffect): Boolean;
var saved: Boolean;
begin
  saved := SubtypeInputs;
  SubtypeInputs := False;
  Result := UnifyEffect(a, b);
  SubtypeInputs := saved;
end;

function UnifyTermInvariant(a, b: PTerm): Boolean;
var saved: Boolean;
begin
  saved := SubtypeInputs;
  SubtypeInputs := False;
  Result := UnifyTerm(a, b);
  SubtypeInputs := saved;
end;

function BindElem(v: Integer; t: PTerm): Boolean;
begin
  if OccursElem(v, t) then
  begin
    UnifyErr := 'recursive type (occurs check)';
    Exit(False);
  end;
  ElemBind[v] := t;
  Result := True;
end;

function UnifyTerm(a, b: PTerm): Boolean;
var argi: Integer;
begin
  a := Resolve(a);
  b := Resolve(b);
  if (a^.Kind = tkElemVar) and (b^.Kind = tkElemVar) and (a^.VarId = b^.VarId) then
    Exit(True);
  if a^.Kind = tkElemVar then Exit(BindElem(a^.VarId, b));
  if b^.Kind = tkElemVar then Exit(BindElem(b^.VarId, a));
  if (a^.Kind = tkBase) and (b^.Kind = tkBase) then
  begin
    if a^.Base = b^.Base then Exit(True);
    UnifyErr := 'cannot unify ' + TermStr(a) + ' with ' + TermStr(b);
    Exit(False);
  end;
  if (a^.Kind = tkQuot) and (b^.Kind = tkQuot) then
    Exit(UnifyEffectInvariant(a^.QEff, b^.QEff));
  if (a^.Kind = tkObj) and (b^.Kind = tkObj) then
  begin
    (* Nominal. Exact by default; at a word-input position (SubtypeInputs) a
       provided child (a) is accepted where a parent (b) is expected. The result
       of the match carries the declared parent type, since composition takes the
       word's own output, so a child is never silently narrowed. A generic type's
       arguments are invariant and unify pairwise; generics carry no inheritance,
       so only the same-id branch applies to an applied constructor. *)
    if a^.ObjId = b^.ObjId then
    begin
      if Length(a^.Args) <> Length(b^.Args) then
      begin
        UnifyErr := 'cannot unify ' + TermStr(a) + ' with ' + TermStr(b);
        Exit(False);
      end;
      for argi := 0 to High(a^.Args) do
        if not UnifyTermInvariant(a^.Args[argi], b^.Args[argi]) then Exit(False);
      Exit(True);
    end;
    if SubtypeInputs and IsSubtype(a^.ObjId, b^.ObjId) then Exit(True);
    UnifyErr := 'cannot unify ' + TermStr(a) + ' with ' + TermStr(b);
    Exit(False);
  end;
  (* Self is the receiver type inside a method body. It unifies with itself and
     with the concrete type being checked, so `self` works against the concrete
     field accessors. Call sites substitute Self away before unifying, so a Self
     reaching here is always inside the body it belongs to. *)
  if (a^.Kind = tkSelf) and (b^.Kind = tkSelf) then Exit(True);
  if (a^.Kind = tkSelf) and (b^.Kind = tkObj) and (b^.ObjId = CurSelfType) then Exit(True);
  if (b^.Kind = tkSelf) and (a^.Kind = tkObj) and (a^.ObjId = CurSelfType) then Exit(True);
  if (a^.Kind = tkAddr) and (b^.Kind = tkAddr) then
    Exit(UnifyTermInvariant(a^.Elem, b^.Elem));  (* Addr a ~ Addr b iff a ~ b, exactly *)
  if (a^.Kind = tkVec) and (b^.Kind = tkVec) then
    (* Vector a ~ Vector b iff a ~ b, exactly. A vector is mutable, so its element
       is invariant: a Vector of a child is not a Vector of a parent, or a stored
       child could be read back where a parent is promised and vice versa. *)
    Exit(UnifyTermInvariant(a^.Elem, b^.Elem));
  UnifyErr := 'cannot unify ' + TermStr(a) + ' with ' + TermStr(b);
  Result := False;
end;

(* Bind row variable r to the stack (elems over row2). *)
function BindRow(r: Integer; const elems: array of PTerm; row2: Integer): Boolean;
var s: TStackType; i: Integer;
begin
  s := Stk(row2, elems);
  (* occurs: r must not appear within what it is bound to *)
  for i := 0 to High(elems) do
    if OccursRowTerm(r, elems[i]) then
    begin
      UnifyErr := 'recursive stack (row occurs check)';
      Exit(False);
    end;
  if row2 = r then
  begin
    if Length(elems) = 0 then Exit(True);   (* binding a row to itself: no-op *)
    UnifyErr := 'recursive stack (row occurs check)';
    Exit(False);
  end;
  RowBound[r] := True;
  RowVal[r] := s;
  Result := True;
end;

(* Drop the top element of a stack, returning the stack below it. Assumes the
   stack has at least one explicit element. *)
function DropTop(const s: TStackType): TStackType;
var i: Integer;
begin
  Result.Row := s.Row;
  SetLength(Result.Elems, Length(s.Elems) - 1);
  for i := 0 to Length(s.Elems) - 2 do Result.Elems[i] := s.Elems[i];
end;

(* Unify two stacks from the top down. Each step re-normalizes, so a row bound
   while unifying an element is seen expanded by the next step and never bound
   twice. *)
function UnifyStack(const a, b: TStackType): Boolean;
var
  sa, sb: TStackType;
  ma, mb: Integer;
begin
  sa := NormStack(a);
  sb := NormStack(b);
  ma := Length(sa.Elems);
  mb := Length(sb.Elems);
  if (ma > 0) and (mb > 0) then
  begin
    if not UnifyTerm(sa.Elems[ma - 1], sb.Elems[mb - 1]) then Exit(False);
    Exit(UnifyStack(DropTop(sa), DropTop(sb)));
  end;
  if (ma = 0) and (mb = 0) then
  begin
    if sa.Row = sb.Row then Exit(True);
    Exit(BindRow(sa.Row, [], sb.Row));
  end;
  if ma = 0 then
    Result := BindRow(sa.Row, sb.Elems, sb.Row)   (* sa is a bare row; absorb sb *)
  else
    Result := BindRow(sb.Row, sa.Elems, sa.Row);
end;

(* Join two terms to their least common type, used for the two arms of an IF.
   It differs from unification in one case: two distinct object types join to
   their nearest common ancestor (the result value is usable at that supertype,
   and a child-only selector on it is rejected, as with input widening).
   Everything else is ordinary unification, so a matching position keeps its
   type and a variable binds, exactly as before. *)
function JoinTerm(a, b: PTerm; out r: PTerm): Boolean;
var c: Integer;
begin
  a := Resolve(a);
  b := Resolve(b);
  if (a^.Kind = tkObj) and (b^.Kind = tkObj) and (a^.ObjId <> b^.ObjId) then
  begin
    c := CommonAncestor(a^.ObjId, b^.ObjId);
    if c < 0 then
    begin UnifyErr := 'cannot unify ' + TermStr(a) + ' with ' + TermStr(b); Exit(False); end;
    r := MkObj(c);
    Exit(True);
  end;
  if not UnifyTerm(a, b) then Exit(False);
  r := Resolve(a);
  Result := True;
end;

(* Join two stacks top down, mirroring UnifyStack: a bare row absorbs the other
   side (so a divergent arm like ABORT, whose output row is independent, fits
   anything, while a same-row absorb is still an occurs-check error). The one
   difference is that paired elements are joined, not unified, so two object
   types widen to a common ancestor. The result is the stack the IF leaves. *)
function JoinStack(const a, b: TStackType; out r: TStackType): Boolean;
var sa, sb: TStackType; ma, mb, k: Integer; jt: PTerm; subr: TStackType;
begin
  sa := NormStack(a);
  sb := NormStack(b);
  ma := Length(sa.Elems);
  mb := Length(sb.Elems);
  if (ma > 0) and (mb > 0) then
  begin
    if not JoinTerm(sa.Elems[ma - 1], sb.Elems[mb - 1], jt) then Exit(False);
    if not JoinStack(DropTop(sa), DropTop(sb), subr) then Exit(False);
    r.Row := subr.Row;
    SetLength(r.Elems, Length(subr.Elems) + 1);
    for k := 0 to High(subr.Elems) do r.Elems[k] := subr.Elems[k];
    r.Elems[High(r.Elems)] := jt;
    Exit(True);
  end;
  if (ma = 0) and (mb = 0) then
  begin
    if sa.Row = sb.Row then begin r := sa; Exit(True); end;
    if not BindRow(sa.Row, [], sb.Row) then Exit(False);
    r := Stk(sb.Row, []);
    Exit(True);
  end;
  if ma = 0 then
  begin
    if not BindRow(sa.Row, sb.Elems, sb.Row) then Exit(False);
    r := sb;
  end
  else
  begin
    if not BindRow(sb.Row, sa.Elems, sa.Row) then Exit(False);
    r := sa;
  end;
  Result := True;
end;

(* --- fresh instantiation of a signature template --- *)

type
  TElemMap = array of record Old: Integer; New_: PTerm; end;
  TRowMap = array of record Old, New_: Integer; end;

var
  InstElem: TElemMap;
  InstRow: TRowMap;

function MapElem(oldId: Integer): PTerm;
var i: Integer;
begin
  for i := 0 to High(InstElem) do
    if InstElem[i].Old = oldId then Exit(InstElem[i].New_);
  SetLength(InstElem, Length(InstElem) + 1);
  InstElem[High(InstElem)].Old := oldId;
  InstElem[High(InstElem)].New_ := FreshElem;
  Result := InstElem[High(InstElem)].New_;
end;

function MapRow(oldId: Integer): Integer;
var i: Integer;
begin
  for i := 0 to High(InstRow) do
    if InstRow[i].Old = oldId then Exit(InstRow[i].New_);
  SetLength(InstRow, Length(InstRow) + 1);
  InstRow[High(InstRow)].Old := oldId;
  InstRow[High(InstRow)].New_ := FreshRow;
  Result := InstRow[High(InstRow)].New_;
end;

function InstTerm(t: PTerm): PTerm; forward;

function InstStack(const s: TStackType): TStackType;
var i: Integer;
begin
  Result.Row := MapRow(s.Row);
  SetLength(Result.Elems, Length(s.Elems));
  for i := 0 to High(s.Elems) do Result.Elems[i] := InstTerm(s.Elems[i]);
end;

function InstEffect(e: PEffect): PEffect;
var inp, outp: TStackType;
begin
  inp := InstStack(e^.Inp);
  outp := InstStack(e^.Outp);
  Result := NewEffect(inp, outp);
end;

function InstTerm(t: PTerm): PTerm;
var args: array of PTerm; i: Integer;
begin
  case t^.Kind of
    tkBase: Result := MkBase(t^.Base);
    tkElemVar: Result := MapElem(t^.VarId);
    tkQuot: Result := MkQuot(InstEffect(t^.QEff));
    tkAddr: Result := MkAddr(InstTerm(t^.Elem));
    tkVec: Result := MkVec(InstTerm(t^.Elem));
    tkObj: begin
      if Length(t^.Args) = 0 then Exit(t);
      SetLength(args, Length(t^.Args));
      for i := 0 to High(t^.Args) do args[i] := InstTerm(t^.Args[i]);
      Result := MkObjA(t^.ObjId, args);
    end;
  else
    Result := t;
  end;
end;

(* A fresh copy of a signature template, with every variable renamed. *)
function Instantiate(tmpl: PEffect): PEffect;
begin
  SetLength(InstElem, 0);
  SetLength(InstRow, 0);
  Result := InstEffect(tmpl);
end;

(* A fresh copy with each distinct element variable replaced by a rigid skolem:
   a sentinel object with a unique out-of-range id, which unifies only with
   itself and with a flexible variable, never with a concrete type or a second
   skolem. Row variables are left flexible (renamed like Instantiate), so stack
   rows still reconcile normally. Used by override conformance to pin the parent
   signature while the override instantiates flexibly, so the override is
   accepted only when it is equal to or more general than the parent: a concrete
   type where the parent had a variable fails to unify with the skolem, and
   collapsing two parent variables fails because their skolems differ. *)
var
  SkElem: array of record Old: Integer; Obj: PTerm; end;
  SkolemNext: Integer;

function SkMapElem(oldId: Integer): PTerm;
var i: Integer;
begin
  for i := 0 to High(SkElem) do
    if SkElem[i].Old = oldId then Exit(SkElem[i].Obj);
  Dec(SkolemNext);                 (* negative, out of TypeTable range *)
  SetLength(SkElem, Length(SkElem) + 1);
  SkElem[High(SkElem)].Old := oldId;
  SkElem[High(SkElem)].Obj := MkObj(SkolemNext);
  Result := SkElem[High(SkElem)].Obj;
end;

function InstTermSk(t: PTerm): PTerm; forward;

function InstStackSk(const s: TStackType): TStackType;
var i: Integer;
begin
  Result.Row := MapRow(s.Row);
  SetLength(Result.Elems, Length(s.Elems));
  for i := 0 to High(s.Elems) do Result.Elems[i] := InstTermSk(s.Elems[i]);
end;

function InstEffectSk(e: PEffect): PEffect;
begin
  Result := NewEffect(InstStackSk(e^.Inp), InstStackSk(e^.Outp));
end;

function InstTermSk(t: PTerm): PTerm;
var args: array of PTerm; i: Integer;
begin
  case t^.Kind of
    tkElemVar: Result := SkMapElem(t^.VarId);
    tkQuot: Result := MkQuot(InstEffectSk(t^.QEff));
    tkAddr: Result := MkAddr(InstTermSk(t^.Elem));
    tkVec: Result := MkVec(InstTermSk(t^.Elem));
    tkObj: begin
      if Length(t^.Args) = 0 then Exit(t);
      SetLength(args, Length(t^.Args));
      for i := 0 to High(t^.Args) do args[i] := InstTermSk(t^.Args[i]);
      Result := MkObjA(t^.ObjId, args);
    end;
  else
    Result := t;
  end;
end;

function SkolemInstantiate(tmpl: PEffect): PEffect;
begin
  SetLength(SkElem, 0);
  SetLength(InstRow, 0);           (* rows renamed fresh and left flexible *)
  Result := InstEffectSk(tmpl);
end;

(* Override conformance: the parent signature must be an instance of the
   override, so the override is equal to or more general than the parent. The
   override instantiates with flexible variables, the parent with rigid skolems;
   unification (invariant, no object widening) then succeeds only for a
   conforming override. *)
function OverrideConforms(overrideEff, parentEff: PEffect): Boolean;
begin
  Result := UnifyEffectInvariant(Instantiate(overrideEff),
                                 SkolemInstantiate(parentEff));
end;

(* Replace every Self term in a (freshly instantiated) effect with a concrete
   object type. Used at a selector call site to bind Self to the static receiver
   type, so an inherited method that returns Self reports the child type. Element
   and row variables keep their identity, so input/output links survive. *)
function SubstSelfTerm(t: PTerm; objId: Integer): PTerm; forward;

function SubstSelfStack(const s: TStackType; objId: Integer): TStackType;
var i: Integer;
begin
  Result.Row := s.Row;
  SetLength(Result.Elems, Length(s.Elems));
  for i := 0 to High(s.Elems) do Result.Elems[i] := SubstSelfTerm(s.Elems[i], objId);
end;

function SubstSelfEffect(e: PEffect; objId: Integer): PEffect;
begin
  Result := NewEffect(SubstSelfStack(e^.Inp, objId), SubstSelfStack(e^.Outp, objId));
end;

function SubstSelfTerm(t: PTerm; objId: Integer): PTerm;
var args: array of PTerm; i: Integer;
begin
  case t^.Kind of
    tkSelf: Result := MkObj(objId);
    tkQuot: Result := MkQuot(SubstSelfEffect(t^.QEff, objId));
    tkAddr: Result := MkAddr(SubstSelfTerm(t^.Elem, objId));
    tkVec: Result := MkVec(SubstSelfTerm(t^.Elem, objId));
    tkObj: begin
      if Length(t^.Args) = 0 then Exit(t);
      SetLength(args, Length(t^.Args));
      for i := 0 to High(t^.Args) do args[i] := SubstSelfTerm(t^.Args[i], objId);
      Result := MkObjA(t^.ObjId, args);
    end;
  else
    Result := t;             (* base, elemvar: keep identity *)
  end;
end;

(* --- deep resolution: materialize an effect under the current substitution --- *)

(* Produce a fresh effect with every binding applied and every bound row
   expanded, leaving unbound variables as themselves. Used to freeze an inferred
   definition effect into a reusable signature template, so later Instantiate
   calls rename its remaining (polymorphic) variables. *)
function ApplyTerm(t: PTerm): PTerm; forward;

function ApplyStack(const s: TStackType): TStackType;
var ns: TStackType; i: Integer;
begin
  ns := NormStack(s);
  Result.Row := ns.Row;
  SetLength(Result.Elems, Length(ns.Elems));
  for i := 0 to High(ns.Elems) do Result.Elems[i] := ApplyTerm(ns.Elems[i]);
end;

function ApplyEffect(e: PEffect): PEffect;
var inp, outp: TStackType;
begin
  inp := ApplyStack(e^.Inp);
  outp := ApplyStack(e^.Outp);
  Result := NewEffect(inp, outp);
end;

function ApplyTerm(t: PTerm): PTerm;
var args: array of PTerm; i: Integer;
begin
  t := Resolve(t);
  case t^.Kind of
    tkBase: Result := MkBase(t^.Base);
    tkElemVar: Result := t;                  (* unbound var: keep it *)
    tkQuot: Result := MkQuot(ApplyEffect(t^.QEff));
    tkAddr: Result := MkAddr(ApplyTerm(t^.Elem));
    tkVec: Result := MkVec(ApplyTerm(t^.Elem));
    tkObj: begin
      if Length(t^.Args) = 0 then Exit(t);
      SetLength(args, Length(t^.Args));
      for i := 0 to High(t^.Args) do args[i] := ApplyTerm(t^.Args[i]);
      Result := MkObjA(t^.ObjId, args);
    end;
  else
    Result := t;
  end;
end;

(* --- the core signature table --- *)

type
  TSig = record
    Name: ShortString;
    Eff: PEffect;
  end;

var
  Sigs: array of TSig;

procedure AddSig(const name: ShortString; eff: PEffect);
begin
  SetLength(Sigs, Length(Sigs) + 1);
  Sigs[High(Sigs)].Name := name;
  Sigs[High(Sigs)].Eff := eff;
end;

(* Templates are built from persistent terms kept outside the per-run arena, so
   ResetTypes does not free them. They use their own small variable numbering,
   remapped fresh on every use by Instantiate. *)
var
  TemplatesBuilt: Boolean = False;
  TmplArena: array of PTerm;
  TmplEffArena: array of PEffect;
  (* Logical lengths. The template arenas grow one entry per frozen term across a
     whole session, so they over-allocate (capacity doubling) and track the used
     count separately, to keep appends amortized O(1) rather than reallocating and
     copying the whole arena on every freeze. *)
  TmplArenaN, TmplEffArenaN: Integer;
  TmplElemN, TmplRowN: Integer;

procedure TmplPushTerm(t: PTerm);
begin
  if TmplArenaN >= Length(TmplArena) then
    SetLength(TmplArena, 16 + Length(TmplArena) * 2);
  TmplArena[TmplArenaN] := t;
  Inc(TmplArenaN);
end;

procedure TmplPushEff(e: PEffect);
begin
  if TmplEffArenaN >= Length(TmplEffArena) then
    SetLength(TmplEffArena, 16 + Length(TmplEffArena) * 2);
  TmplEffArena[TmplEffArenaN] := e;
  Inc(TmplEffArenaN);
end;

function TNewTerm: PTerm;
begin
  New(Result);
  TmplPushTerm(Result);
end;

function TBase(b: TBaseType): PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkBase; Result^.Base := b;
end;

function TElem(id: Integer): PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkElemVar; Result^.VarId := id;
  if id + 1 > TmplElemN then TmplElemN := id + 1;
end;

function TAddr(elem: PTerm): PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkAddr; Result^.Elem := elem;
end;

function TVec(elem: PTerm): PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkVec; Result^.Elem := elem;
end;

function TObj(id: Integer): PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkObj; Result^.ObjId := id;
end;

function TObjA(id: Integer; const args: array of PTerm): PTerm;
var k: Integer;
begin
  Result := TNewTerm; Result^.Kind := tkObj; Result^.ObjId := id;
  SetLength(Result^.Args, Length(args));
  for k := 0 to High(args) do Result^.Args[k] := args[k];
end;

function TSelf: PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkSelf;
end;

function TEff(const inp, outp: TStackType): PEffect;
begin
  New(Result);
  TmplPushEff(Result);
  Result^.Inp := inp; Result^.Outp := outp;
end;

function TQuot(eff: PEffect): PTerm;
begin
  Result := TNewTerm; Result^.Kind := tkQuot; Result^.QEff := eff;
end;

procedure BuildTemplates;
var
  R, a, b, c: Integer;
  ea, eb, ec: PTerm;
begin
  if TemplatesBuilt then Exit;
  (* Each template uses row 0 and element vars 0,1,2 as needed; Instantiate
     renames them per use, so the fixed numbering here is only internal. *)
  R := 0;
  a := 0; b := 1; c := 2;

  ea := TElem(a); eb := TElem(b); ec := TElem(c);

  AddSig('DUP',  TEff(Stk(R, [ea]), Stk(R, [ea, ea])));
  AddSig('DROP', TEff(Stk(R, [ea]), Stk(R, [])));
  AddSig('SWAP', TEff(Stk(R, [ea, eb]), Stk(R, [eb, ea])));
  AddSig('OVER', TEff(Stk(R, [ea, eb]), Stk(R, [ea, eb, ea])));
  AddSig('ROT',  TEff(Stk(R, [ea, eb, ec]), Stk(R, [eb, ec, ea])));
  AddSig('-ROT', TEff(Stk(R, [ea, eb, ec]), Stk(R, [ec, ea, eb])));
  AddSig('NIP',  TEff(Stk(R, [ea, eb]), Stk(R, [eb])));
  AddSig('TUCK', TEff(Stk(R, [ea, eb]), Stk(R, [eb, ea, eb])));
  AddSig('2DUP', TEff(Stk(R, [ea, eb]), Stk(R, [ea, eb, ea, eb])));
  AddSig('2DROP',TEff(Stk(R, [ea, eb]), Stk(R, [])));

  (* Arithmetic (+ - * / MOD) and comparison (= < > <= >= <>) are overloaded and
     resolved from operand types by ComposeArith, not table entries. *)

  (* Explicit, directional numeric and string conversions. *)
  AddSig('>REAL', TEff(Stk(R, [TBase(btInt)]), Stk(R, [TBase(btReal)])));
  AddSig('>INT',  TEff(Stk(R, [TBase(btReal)]), Stk(R, [TBase(btInt)])));
  AddSig('>STR',  TEff(Stk(R, [ea]), Stk(R, [TBase(btString)])));

  (* String words. *)
  AddSig('STRLEN', TEff(Stk(R, [TBase(btString)]), Stk(R, [TBase(btInt)])));
  AddSig('CONCAT', TEff(Stk(R, [TBase(btString), TBase(btString)]),
                        Stk(R, [TBase(btString)])));
  AddSig('SUBSTR', TEff(Stk(R, [TBase(btString), TBase(btInt), TBase(btInt)]),
                        Stk(R, [TBase(btString)])));
  (* TYPE prints a string exactly (no trailing space), the string-exact
     counterpart of `.`. ?ABORT is a conditional ABORT carrying a string message;
     it consumes a Bool and a String and is otherwise neutral (the abort path
     diverges, so it adds no constraint). *)
  AddSig('TYPE',   TEff(Stk(R, [TBase(btString)]), Stk(R, [])));
  AddSig('?ABORT', TEff(Stk(R, [TBase(btBool), TBase(btString)]), Stk(R, [])));

  (* Printing: `.` prints and consumes any one value; CR prints a newline. *)
  AddSig('.',  TEff(Stk(R, [ea]), Stk(R, [])));
  AddSig('CR', TEff(Stk(R, []), Stk(R, [])));

  (* ABORT diverges: it never returns, so it is callable on any stack and leaves
     an arbitrary one. The input row swallows the current stack and the output is
     a fresh, independent row (row 1 here), so code after ABORT is dead and types
     against anything, and `flag IF ABORT THEN` unifies the abort arm's fresh
     output with the fall-through arm. *)
  AddSig('ABORT', TEff(Stk(R, []), Stk(1, [])));

  (* Simple numeric prelude words (Int only for now; Real overloads deferred). *)
  AddSig('ABS', TEff(Stk(R, [TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('MIN', TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('MAX', TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));

  (* Typed memory access over Addr a. Fetch yields the element type, store takes
     it. The defining words VARIABLE/BUFFER: make an (Addr Int). Address stepping
     is byte-granular (matching the runtime): see ComposeArith for + and -, and
     CELLS/CELL+ below. Scaled pointer arithmetic is a deferred refinement. *)
  (* @ and ! are handled directly in ComposeSeq: the stored element must fit a
     byte-heap cell (see CellStorable), which a plain signature cannot express. *)
  AddSig('+!', TEff(Stk(R, [TBase(btInt), TAddr(TBase(btInt))]), Stk(R, [])));
  AddSig('C@', TEff(Stk(R, [TAddr(ea)]), Stk(R, [TBase(btInt)])));
  AddSig('C!', TEff(Stk(R, [TBase(btInt), TAddr(ea)]), Stk(R, [])));
  AddSig('F@', TEff(Stk(R, [TAddr(ea)]), Stk(R, [TBase(btReal)])));
  AddSig('F!', TEff(Stk(R, [TBase(btReal), TAddr(ea)]), Stk(R, [])));
  AddSig('CELLS', TEff(Stk(R, [TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('CELL+', TEff(Stk(R, [TAddr(ea)]), Stk(R, [TAddr(ea)])));

  (* DUMP shows a byte range at an address; SEE and WORDS are handled directly in
     ComposeSeq because they parse a following name rather than take it from the
     stack. All three are interactive introspection, neutral on the data stack. *)
  AddSig('DUMP', TEff(Stk(R, [TAddr(ea), TBase(btInt)]), Stk(R, [])));

  (* data-space builders, used after CREATE: append a cell/byte or reserve. *)
  AddSig(',',  TEff(Stk(R, [TBase(btInt)]), Stk(R, [])));
  AddSig('C,', TEff(Stk(R, [TBase(btInt)]), Stk(R, [])));
  AddSig('ALLOT', TEff(Stk(R, [TBase(btInt)]), Stk(R, [])));

  (* Loop index words, each pushing an Int. They are meaningful only inside a
     DO/LOOP; scoping them to the loop is a later refinement. *)
  AddSig('I',  TEff(Stk(R, []), Stk(R, [TBase(btInt)])));
  AddSig('J',  TEff(Stk(R, []), Stk(R, [TBase(btInt)])));

  (* Number base. BASE is the radix variable (one Int cell); the setters are
     stack-neutral. `.R`/`U.R` print an Int right-justified in a field width.
     Input radix is a runtime value, so a bare non-decimal literal cannot be
     typed; use the base-explicit `#`/`$`/`%` prefixes, recognized as Int
     literals. *)
  AddSig('BASE',    TEff(Stk(R, []), Stk(R, [TAddr(TBase(btInt))])));
  AddSig('DECIMAL', TEff(Stk(R, []), Stk(R, [])));
  AddSig('HEX',     TEff(Stk(R, []), Stk(R, [])));
  AddSig('BINARY',  TEff(Stk(R, []), Stk(R, [])));
  AddSig('OCTAL',   TEff(Stk(R, []), Stk(R, [])));
  AddSig('.R',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [])));
  AddSig('U.R', TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [])));

  (* Pictured numeric output, a closed idiom: the value to convert sits on the
     stack across `<#`; `#` and `#S` consume digits from it; `HOLD` and `SIGN`
     take a char/sign from the top; `#>` ends and leaves the finished String. *)
  AddSig('<#',  TEff(Stk(R, []), Stk(R, [])));
  AddSig('#',   TEff(Stk(R, [TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('#S',  TEff(Stk(R, [TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('HOLD',TEff(Stk(R, [TBase(btInt)]), Stk(R, [])));
  AddSig('SIGN',TEff(Stk(R, [TBase(btInt)]), Stk(R, [])));
  AddSig('#>',  TEff(Stk(R, [TBase(btInt)]), Stk(R, [TBase(btString)])));

  (* Generic growable vector, parametric over its element type. The element is a
     checker-only parameter, erased to a value cell at run time, so one runtime
     serves every element type (Stage 1 of the container framework). VEC-SET and
     VEC-AT share the ( Vector a ) Int prefix. *)
  AddSig('VEC-NEW',  TEff(Stk(R, []), Stk(R, [TVec(ea)])));
  AddSig('VEC-PUSH', TEff(Stk(R, [ea, TVec(ea)]), Stk(R, [])));
  AddSig('VEC-AT',   TEff(Stk(R, [TVec(ea), TBase(btInt)]), Stk(R, [ea])));
  AddSig('VEC-SET',  TEff(Stk(R, [TVec(ea), TBase(btInt), ea]), Stk(R, [])));
  AddSig('VEC-LEN',  TEff(Stk(R, [TVec(ea)]), Stk(R, [TBase(btInt)])));
  (* VEC-POP shrinks the vector and yields its last element. VEC-EACH runs a
     quotation once per element, newest convention on top: the quotation
     consumes one element and is otherwise neutral on its own row (row 1 here),
     kept independent of the caller's row so the callback is polymorphic in
     whatever sits below it. VEC-EACH is a primitive because a Forth version
     would keep the quotation on the stack across EXECUTE, which the row-based
     checker rejects as a recursive stack. *)
  AddSig('VEC-POP',  TEff(Stk(R, [TVec(ea)]), Stk(R, [ea])));
  AddSig('VEC-EACH', TEff(Stk(R, [TVec(ea), TQuot(TEff(Stk(1, [ea]), Stk(1, [])))]),
                          Stk(R, [])));

  TmplRowN := 2;
  TemplatesBuilt := True;
end;

(* --- freeze: copy a resolved effect into the persistent template arena --- *)

(* Deep-copy a term/stack/effect into TmplArena, which ResetTypes never frees.
   Bindings are resolved away first; remaining free variables keep their ids,
   which only need to be consistent within one effect because Instantiate renames
   them per use. The incremental gate freezes each accepted unit's new signatures
   and its running stack, so the next unit sees them without re-checking all the
   prior source. This mirrors ApplyEffect, but targets the persistent arena. *)
function FreezeTerm(t: PTerm): PTerm; forward;

function FreezeStack(const s: TStackType): TStackType;
var ns: TStackType; i: Integer;
begin
  ns := NormStack(s);
  Result.Row := ns.Row;
  SetLength(Result.Elems, Length(ns.Elems));
  for i := 0 to High(ns.Elems) do Result.Elems[i] := FreezeTerm(ns.Elems[i]);
end;

function FreezeEffect(e: PEffect): PEffect;
begin
  Result := TEff(FreezeStack(e^.Inp), FreezeStack(e^.Outp));
end;

function FreezeTerm(t: PTerm): PTerm;
var args: array of PTerm; i: Integer;
begin
  t := Resolve(t);
  case t^.Kind of
    tkBase: Result := TBase(t^.Base);
    tkElemVar: Result := TElem(t^.VarId);
    tkQuot: Result := TQuot(FreezeEffect(t^.QEff));
    tkAddr: Result := TAddr(FreezeTerm(t^.Elem));
    tkVec: Result := TVec(FreezeTerm(t^.Elem));
    tkObj: begin
      if Length(t^.Args) = 0 then Result := TObj(t^.ObjId)
      else begin
        SetLength(args, Length(t^.Args));
        for i := 0 to High(t^.Args) do args[i] := FreezeTerm(t^.Args[i]);
        Result := TObjA(t^.ObjId, args);
      end;
    end;
    tkSelf: Result := TSelf;
  else
    Result := t;
  end;
end;

(* Names created by VALUE, with the type TO must store. Per-run, like UserSigs. *)
type
  TValueName = record Name: ShortString; Typ: PTerm; end;
  (* Defining words: a colon definition whose body uses CREATE. Invoking one
     consumes per Consume, reads a name, and registers that name with Created
     (the effect of the word the defining word builds). Per-run. *)
  TDefWord = record Name: ShortString; Consume, Created: PEffect; end;

(* The working declarations of the unit being checked, and the persistent context
   carried across gated units (the P-prefixed arrays). Lookups search the working
   arrays first, then the persistent ones, so the incremental gate never has to
   copy the accumulated declarations into the working tables on each unit (which
   would restore the quadratic cost). CheckProgram leaves the persistent arrays
   empty and uses only the working arrays. See the design note in V2-SPEC.md. *)
var
  UserSigs: array of TSig;
  ValueNames: array of TValueName;
  DefWords: array of TDefWord;
  (* The persistent arrays grow one entry per committed definition across a whole
     session, so each tracks its used length separately and over-allocates
     (capacity doubling), keeping commits amortized O(1) instead of copying the
     whole array on every append. Readers use the N counters, not Length/High. *)
  PUserSigs: array of TSig;
  PTypeTable: array of TTypeDesc;
  PValueNames: array of TValueName;
  PDefWords: array of TDefWord;
  PUserSigsN, PTypeTableN, PValueNamesN, PDefWordsN: Integer;
  (* the running top-level effect, frozen and carried forward; nil = empty *)
  PAccStack: PEffect;
  (* the running effect of the unit CheckUnit just accepted, held in the per-run
     arena until CommitUnit folds it in or the next ResetTypes discards it *)
  StagedRun: PEffect;
  (* reset base, captured after the prelude and baked library load *)
  BaseUserSigsN, BaseValueNamesN, BaseDefWordsN: Integer;
  BaseTypeTable: array of TTypeDesc;
  BaseAccStack: PEffect;
  BaseTmplN, BaseTmplEffN: Integer;

procedure AddUserSig(const name: ShortString; eff: PEffect);
begin
  SetLength(UserSigs, Length(UserSigs) + 1);
  UserSigs[High(UserSigs)].Name := UpperCase(name);
  UserSigs[High(UserSigs)].Eff := eff;
end;

function LookupSig(const name: ShortString): PEffect;
var i: Integer; up: ShortString;
begin
  up := UpperCase(name);
  (* a later user definition shadows an earlier one and the core table; the
     working unit shadows the persistent context, which shadows the core *)
  for i := High(UserSigs) downto 0 do
    if UserSigs[i].Name = up then Exit(UserSigs[i].Eff);
  for i := PUserSigsN - 1 downto 0 do
    if PUserSigs[i].Name = up then Exit(PUserSigs[i].Eff);
  for i := 0 to High(Sigs) do
    if Sigs[i].Name = up then Exit(Sigs[i].Eff);
  Result := nil;
end;

(* While composing the pre-DOES> part of a defining word, CREATE neither reads
   a name nor pushes an address: the name is supplied when the defining word is
   later invoked. Outside that, CREATE is a top-level defining action. *)
var
  CreateIsNoName: Boolean = False;

procedure AddDefWord(const name: ShortString; cons, crea: PEffect);
begin
  SetLength(DefWords, Length(DefWords) + 1);
  DefWords[High(DefWords)].Name := UpperCase(name);
  DefWords[High(DefWords)].Consume := cons;
  DefWords[High(DefWords)].Created := crea;
end;

function FindDefWord(const name: ShortString; out cons, crea: PEffect): Boolean;
var i: Integer; up: ShortString;
begin
  up := UpperCase(name);
  for i := High(DefWords) downto 0 do
    if DefWords[i].Name = up then
    begin cons := DefWords[i].Consume; crea := DefWords[i].Created; Exit(True); end;
  for i := PDefWordsN - 1 downto 0 do
    if PDefWords[i].Name = up then
    begin cons := PDefWords[i].Consume; crea := PDefWords[i].Created; Exit(True); end;
  Result := False;
end;

(* The compile-time return-stack model: a LIFO of the types stashed by >R, bottom
   to top. It carries types so R> and R@ restore the exact type. It is scratch,
   tracked within a definition, quotation, or top-level phrase, and must be empty
   at every such boundary; it never appears in a word's signature. Control-flow
   arms must agree on it and loop bodies must leave it unchanged (the StrongForth
   and Factor discipline). *)
type
  TTermArr = array of PTerm;
var
  RetTypes: TTermArr;

procedure RetReset;
begin SetLength(RetTypes, 0); end;

procedure RetPush(t: PTerm);
begin SetLength(RetTypes, Length(RetTypes) + 1); RetTypes[High(RetTypes)] := t; end;

function RetPop(out t: PTerm): Boolean;
begin
  if Length(RetTypes) = 0 then Exit(False);
  t := RetTypes[High(RetTypes)];
  SetLength(RetTypes, Length(RetTypes) - 1);
  Result := True;
end;

function RetSave: TTermArr;
begin Result := Copy(RetTypes, 0, Length(RetTypes)); end;

procedure RetLoad(const s: TTermArr);
begin RetTypes := Copy(s, 0, Length(s)); end;

(* Two return-stack states agree if they are the same depth and their element
   types unify pairwise. Used at IF/ELSE joins. *)
function RetAgree(const a, b: TTermArr): Boolean;
var i: Integer;
begin
  if Length(a) <> Length(b) then
  begin UnifyErr := 'return-stack depth differs between branches'; Exit(False); end;
  for i := 0 to High(a) do
    if not UnifyTerm(a[i], b[i]) then Exit(False);
  Result := True;
end;

(* Named locals from a `{ a b }` list at the head of a definition. Each name
   binds the type of a popped data item and reads it back by name; the binding
   term is shared, so inference through a local flows to its binding site. Locals
   are read-only (no TO), frame-scoped (live only within the one definition), and
   cleared at its `;`. *)
var
  Locals: array of record Name: ShortString; Typ: PTerm; end;

procedure ClearLocals;
begin SetLength(Locals, 0); end;

procedure AddLocal(const name: ShortString; t: PTerm);
begin
  SetLength(Locals, Length(Locals) + 1);
  Locals[High(Locals)].Name := UpperCase(name);
  Locals[High(Locals)].Typ := t;
end;

function FindLocal(const name: ShortString; out t: PTerm): Boolean;
var i: Integer; up: ShortString;
begin
  up := UpperCase(name);
  for i := High(Locals) downto 0 do
    if Locals[i].Name = up then begin t := Locals[i].Typ; Exit(True); end;
  Result := False;
end;

procedure AddValueName(const name: ShortString; t: PTerm);
begin
  SetLength(ValueNames, Length(ValueNames) + 1);
  ValueNames[High(ValueNames)].Name := UpperCase(name);
  ValueNames[High(ValueNames)].Typ := t;
end;

function FindValueName(const name: ShortString; out t: PTerm): Boolean;
var i: Integer; up: ShortString;
begin
  up := UpperCase(name);
  for i := High(ValueNames) downto 0 do
    if ValueNames[i].Name = up then begin t := ValueNames[i].Typ; Exit(True); end;
  for i := PValueNamesN - 1 downto 0 do
    if PValueNames[i].Name = up then begin t := PValueNames[i].Typ; Exit(True); end;
  Result := False;
end;

(* --- pretty printer with canonical variable names --- *)

var
  PNElem: array of record Id: Integer; Name: ShortString; end;
  PNRow: array of record Id: Integer; Name: ShortString; end;

function ElemName(id: Integer): ShortString;
var i: Integer;
begin
  for i := 0 to High(PNElem) do
    if PNElem[i].Id = id then Exit(PNElem[i].Name);
  SetLength(PNElem, Length(PNElem) + 1);
  PNElem[High(PNElem)].Id := id;
  PNElem[High(PNElem)].Name := Chr(Ord('a') + (Length(PNElem) - 1) mod 26);
  Result := PNElem[High(PNElem)].Name;
end;

function RowName(id: Integer): ShortString;
var i: Integer;
begin
  for i := 0 to High(PNRow) do
    if PNRow[i].Id = id then Exit(PNRow[i].Name);
  SetLength(PNRow, Length(PNRow) + 1);
  PNRow[High(PNRow)].Id := id;
  PNRow[High(PNRow)].Name := Chr(Ord('R') + (Length(PNRow) - 1) mod 9);
  Result := PNRow[High(PNRow)].Name;
end;

function BaseStr(b: TBaseType): ShortString;
begin
  case b of
    btInt: Result := 'Int';
    btReal: Result := 'Real';
    btBool: Result := 'Bool';
    btString: Result := 'String';
  else Result := '?';
  end;
end;

function StackStr(const s0: TStackType): AnsiString; forward;

function TermStr(t: PTerm): AnsiString;
var i: Integer;
begin
  t := Resolve(t);
  case t^.Kind of
    tkBase: Result := BaseStr(t^.Base);
    tkElemVar: Result := ElemName(t^.VarId);
    tkQuot: Result := '( ' + StackStr(t^.QEff^.Inp) + '-- ' + StackStr(t^.QEff^.Outp) + ')';
    tkObj: if (t^.ObjId >= 0) and (t^.ObjId <= High(TypeTable)) then
           begin
             if Length(t^.Args) = 0 then
               Result := TypeTable[t^.ObjId].Name
             else
             begin
               Result := '(' + TypeTable[t^.ObjId].Name;
               for i := 0 to High(t^.Args) do
                 Result := Result + ' ' + TermStr(t^.Args[i]);
               Result := Result + ')';
             end;
           end
           else
             Result := '<any>';   (* a skolemized conformance variable *)
    tkAddr: Result := '(Addr ' + TermStr(t^.Elem) + ')';
    tkVec: Result := '(Vector ' + TermStr(t^.Elem) + ')';
    tkSelf: Result := 'Self';
  else
    Result := '?';
  end;
end;

(* Render a stack as "R a b " (row name first, then elements bottom-to-top,
   each followed by a space). *)
function StackStr(const s0: TStackType): AnsiString;
var s: TStackType; i: Integer;
begin
  s := NormStack(s0);
  Result := RowName(s.Row) + ' ';
  for i := 0 to High(s.Elems) do
    Result := Result + TermStr(s.Elems[i]) + ' ';
end;

function EffectStr(e: PEffect): AnsiString;
begin
  SetLength(PNElem, 0);
  SetLength(PNRow, 0);
  Result := '( ' + StackStr(e^.Inp) + '-- ' + StackStr(e^.Outp) + ')';
end;

(* --- composition over a token stream --- *)

function IsIntLiteral(const tok: ShortString): Boolean;
var i: Integer;
begin
  if tok = '' then Exit(False);
  i := 1;
  if (tok[1] = '-') or (tok[1] = '+') then
  begin
    if Length(tok) = 1 then Exit(False);
    i := 2;
  end;
  while i <= Length(tok) do
  begin
    if not (tok[i] in ['0'..'9']) then Exit(False);
    Inc(i);
  end;
  Result := True;
end;

function IntLiteralSig: PEffect;
var R: Integer;
begin
  R := FreshRow;
  Result := NewEffect(Stk(R, []), Stk(R, [MkBase(btInt)]));
end;

(* An Int is 32-bit. A decimal literal that does not fit is rejected here, so the
   gate and the engine agree: the engine keeps no wider integer type for v2. *)
function IntLiteralInRange(const tok: ShortString): Boolean;
var v: Int64; code: Integer;
begin
  Val(tok, v, code);
  Result := (code = 0) and (v >= Low(Integer)) and (v <= High(Integer));
end;

(* A base-explicit integer literal: a `#`/`$`/`%` prefix fixes the radix
   (decimal, hex, binary) regardless of the runtime BASE, with an optional sign
   before or after the prefix. Only the prefixed form is typeable, because a bare
   non-decimal literal depends on the input radix, which is a runtime value. The
   value is returned so the 32-bit range can be checked. Mirrors the engine's
   TryParseIntInBase for the prefixed case. *)
function BasePrefixInt(const tok: ShortString; out v: Int64): Boolean;
var i, start, d, eff: Integer; neg: Boolean; acc: Int64; c: Char;
begin
  Result := False;
  if tok = '' then Exit;
  start := 1; neg := False;
  if (tok[start] = '-') or (tok[start] = '+') then
  begin neg := tok[start] = '-'; Inc(start); end;
  if start > Length(tok) then Exit;
  case tok[start] of
    '#': eff := 10;
    '$': eff := 16;
    '%': eff := 2;
  else Exit;   (* no base prefix: not a typeable base-explicit literal *)
  end;
  Inc(start);
  if (start <= Length(tok)) and ((tok[start] = '-') or (tok[start] = '+')) then
  begin
    if neg then Exit;                 (* sign given twice *)
    neg := tok[start] = '-'; Inc(start);
  end;
  if start > Length(tok) then Exit;   (* nothing but a sign and the prefix *)
  acc := 0;
  for i := start to Length(tok) do
  begin
    c := UpCase(tok[i]);
    if (c >= '0') and (c <= '9') then d := Ord(c) - Ord('0')
    else if (c >= 'A') and (c <= 'Z') then d := Ord(c) - Ord('A') + 10
    else Exit;
    if d >= eff then Exit;
    acc := acc * eff + d;
  end;
  if neg then acc := -acc;
  v := acc; Result := True;
end;

(* A real literal has digits with a decimal point or an exponent, e.g. 2.0,
   -3.5, 1e9, .5. A bare integer is handled by IsIntLiteral, not here. *)
function IsRealLiteral(const tok: ShortString): Boolean;
var i: Integer; seenDigit, seenDot, seenExp: Boolean;
begin
  if tok = '' then Exit(False);
  i := 1;
  if (tok[1] = '-') or (tok[1] = '+') then
  begin
    if Length(tok) = 1 then Exit(False);
    i := 2;
  end;
  seenDigit := False; seenDot := False; seenExp := False;
  while i <= Length(tok) do
  begin
    if tok[i] in ['0'..'9'] then seenDigit := True
    else if tok[i] = '.' then
    begin
      if seenDot or seenExp then Exit(False);
      seenDot := True;
    end
    else if (tok[i] = 'e') or (tok[i] = 'E') then
    begin
      if seenExp or not seenDigit then Exit(False);
      seenExp := True;
      if (i < Length(tok)) and ((tok[i+1] = '-') or (tok[i+1] = '+')) then Inc(i);
    end
    else Exit(False);
    Inc(i);
  end;
  Result := seenDigit and (seenDot or seenExp);
end;

function RealLiteralSig: PEffect;
var R: Integer;
begin
  R := FreshRow;
  Result := NewEffect(Stk(R, []), Stk(R, [MkBase(btReal)]));
end;

(* A string literal is a token that opens with a double quote (SplitTokens keeps
   the quoted span together). It pushes a String. *)
function IsStringLiteral(const tok: ShortString): Boolean;
begin
  Result := (Length(tok) >= 1) and (tok[1] = '"');
end;

function StrLiteralSig: PEffect;
var R: Integer;
begin
  R := FreshRow;
  Result := NewEffect(Stk(R, []), Stk(R, [MkBase(btString)]));
end;

procedure SplitTokens(const Src: AnsiString; out toks: array of ShortString;
  out n: Integer);
var i: Integer; cur: ShortString; inStr: Boolean;
begin
  n := 0; cur := ''; inStr := False;
  i := 1;
  while i <= Length(Src) do
  begin
    if inStr then
    begin
      cur := cur + Src[i];
      if Src[i] = '"' then
      begin
        if n <= High(toks) then begin toks[n] := cur; Inc(n); end;
        cur := ''; inStr := False;
      end;
    end
    else if Src[i] = '"' then
    begin
      (* a quoted string literal keeps its spaces and stays one token *)
      if cur <> '' then begin if n <= High(toks) then begin toks[n] := cur; Inc(n); end; cur := ''; end;
      cur := '"'; inStr := True;
    end
    else if Src[i] in [' ', #9, #10, #13] then
    begin
      if cur <> '' then begin if n <= High(toks) then begin toks[n] := cur; Inc(n); end; cur := ''; end;
    end
    else
      cur := cur + Src[i];
    Inc(i);
  end;
  if (cur <> '') and (n <= High(toks)) then begin toks[n] := cur; Inc(n); end;
end;

function IdentityEffect: PEffect;
var R: Integer;
begin
  R := FreshRow;
  Result := NewEffect(Stk(R, []), Stk(R, []));
end;

function BaseByName(const name: ShortString; out t: PTerm): Boolean;
var up: ShortString;
begin
  up := UpperCase(name);
  if up = 'INT' then t := MkBase(btInt)
  else if up = 'REAL' then t := MkBase(btReal)
  else if up = 'BOOL' then t := MkBase(btBool)
  else if up = 'STRING' then t := MkBase(btString)
  else Exit(False);
  Result := True;
end;

(* --- object type table helpers --- *)

function FindType(const name: ShortString): Integer;
var i: Integer; up: ShortString;
begin
  up := UpperCase(name);
  for i := 0 to High(TypeTable) do
    if UpperCase(TypeTable[i].Name) = up then Exit(i);
  Result := -1;
end;

(* A type name resolves to a base type or a declared object type. A generic type
   named bare resolves to its applied form over its own parameter variables, so a
   field of a generic's own type works. *)
function TypeByName(const name: ShortString; out t: PTerm): Boolean;
var id, k: Integer; args: array of PTerm;
begin
  if BaseByName(name, t) then Exit(True);
  id := FindType(name);
  if id >= 0 then
  begin
    if Length(TypeTable[id].Params) = 0 then t := MkObj(id)
    else
    begin
      SetLength(args, Length(TypeTable[id].Params));
      for k := 0 to High(TypeTable[id].Params) do
        args[k] := MkElem(TypeTable[id].Params[k]);
      t := MkObjA(id, args);
    end;
    Exit(True);
  end;
  Result := False;
end;

(* The receiver term used in a type's own field and method effects: the applied
   form (Name p0 p1 ...) for a generic, Self for a plain type (so inheritance and
   Self-returning methods keep working). *)
function ReceiverTerm(id: Integer): PTerm;
var k: Integer; args: array of PTerm;
begin
  if Length(TypeTable[id].Params) = 0 then Exit(MkSelf);
  SetLength(args, Length(TypeTable[id].Params));
  for k := 0 to High(TypeTable[id].Params) do
    args[k] := MkElem(TypeTable[id].Params[k]);
  Result := MkObjA(id, args);
end;

(* Look up a selector in a type's method table, which already carries inherited
   entries. Returns the stored (un-instantiated) effect template. *)
function FindMethod(typeId: Integer; const sel: ShortString; out eff: PEffect): Boolean;
var i: Integer; up: ShortString;
begin
  up := UpperCase(sel);
  for i := 0 to High(TypeTable[typeId].Methods) do
    if UpperCase(TypeTable[typeId].Methods[i].Sel) = up then
    begin eff := TypeTable[typeId].Methods[i].Eff; Exit(True); end;
  Result := False;
end;

(* Add a selector to a type, or override it if already present. *)
procedure AddMethod(typeId: Integer; const sel: ShortString; eff: PEffect);
var i: Integer; up: ShortString;
begin
  up := UpperCase(sel);
  for i := 0 to High(TypeTable[typeId].Methods) do
    if UpperCase(TypeTable[typeId].Methods[i].Sel) = up then
    begin TypeTable[typeId].Methods[i].Eff := eff; Exit; end;
  SetLength(TypeTable[typeId].Methods, Length(TypeTable[typeId].Methods) + 1);
  TypeTable[typeId].Methods[High(TypeTable[typeId].Methods)].Sel := sel;
  TypeTable[typeId].Methods[High(TypeTable[typeId].Methods)].Eff := eff;
end;

(* Fresh instance of a token's signature. defName/defSig give the word currently
   being defined: a self-call uses defSig (recursion), and a self-call with no
   declared defSig is the error the spec requires. *)
function SigInstance(const tok, defName: ShortString; defSig: PEffect;
  out inst: PEffect; out err: AnsiString): Boolean;
var sig: PEffect; lt: PTerm; Rp: Integer; pv: Int64;
begin
  err := '';
  if IsIntLiteral(tok) then
  begin
    if not IntLiteralInRange(tok) then
    begin err := 'integer literal out of 32-bit range: ' + tok; Exit(False); end;
    inst := IntLiteralSig; Exit(True);
  end;
  if BasePrefixInt(tok, pv) then
  begin
    if (pv < Low(Integer)) or (pv > High(Integer)) then
    begin err := 'integer literal out of 32-bit range: ' + tok; Exit(False); end;
    inst := IntLiteralSig; Exit(True);
  end;
  if IsRealLiteral(tok) then begin inst := RealLiteralSig; Exit(True); end;
  if IsStringLiteral(tok) then begin inst := StrLiteralSig; Exit(True); end;
  (* a named local shadows dictionary words; reading it pushes its bound type.
     The term is shared (not instantiated), so uses unify with the binding. *)
  if FindLocal(tok, lt) then
  begin
    Rp := FreshRow;
    inst := NewEffect(Stk(Rp, []), Stk(Rp, [lt]));
    Exit(True);
  end;
  if (defName <> '') and (UpperCase(tok) = UpperCase(defName)) then
  begin
    if defSig = nil then
    begin
      err := 'recursive definition ' + defName + ' requires a stack-effect annotation';
      Exit(False);
    end;
    inst := Instantiate(defSig);
    Exit(True);
  end;
  sig := LookupSig(tok);
  if sig = nil then begin err := 'unknown word: ' + tok; Exit(False); end;
  inst := Instantiate(sig);
  Result := True;
end;

(* Compose an effect e onto the running effect by unifying the running output
   with e's input and advancing. *)
function ComposeEffect(run, e: PEffect; out err: AnsiString): Boolean;
var ok, saved: Boolean;
begin
  err := '';
  (* The running stack (run^.Outp) is the provided side and the word's declared
     input (e^.Inp) the expected side, so a child on the stack may widen to a
     parent input. Composition then takes the word's own output, so the result
     carries the declared type (the child is not narrowed through). *)
  saved := SubtypeInputs;
  SubtypeInputs := True;
  ok := UnifyStack(run^.Outp, e^.Inp);
  SubtypeInputs := saved;
  if not ok then begin err := UnifyErr; Exit(False); end;
  run^.Outp := e^.Outp;
  Result := True;
end;

(* Compose one word into the running effect. *)
function StepWord(const tok, defName: ShortString; defSig, run: PEffect;
  out err: AnsiString): Boolean;
var inst: PEffect;
begin
  if not SigInstance(tok, defName, defSig, inst, err) then Exit(False);
  Result := ComposeEffect(run, inst, err);
end;

(* small effect templates used by the control-flow rules, fresh per call *)
function EffPopBool: PEffect;
var R: Integer;
begin R := FreshRow; Result := NewEffect(Stk(R, [MkBase(btBool)]), Stk(R, [])); end;

function EffPushBool: PEffect;   (* ( R -- R Bool ): a loop condition's required shape *)
var R: Integer;
begin R := FreshRow; Result := NewEffect(Stk(R, []), Stk(R, [MkBase(btBool)])); end;

function EffDoConsume: PEffect;  (* ( R Int Int -- R ): DO takes limit and index *)
var R: Integer;
begin R := FreshRow;
  Result := NewEffect(Stk(R, [MkBase(btInt), MkBase(btInt)]), Stk(R, [])); end;

function Neutral(const s: TStackType): PEffect;  (* ( s -- s ) *)
begin Result := NewEffect(s, s); end;

function InStops(const tok: ShortString; const stops: array of ShortString): Boolean;
var j: Integer;
begin
  for j := 0 to High(stops) do if stops[j] = tok then Exit(True);
  Result := False;
end;

function PushElem(const s: TStackType; t: PTerm): TStackType;
var i: Integer;
begin
  Result.Row := s.Row;
  SetLength(Result.Elems, Length(s.Elems) + 1);
  for i := 0 to High(s.Elems) do Result.Elems[i] := s.Elems[i];
  Result.Elems[High(Result.Elems)] := t;
end;

function IsArithOp(const u: ShortString): Boolean;
begin
  Result := (u = '+') or (u = '-') or (u = '*') or (u = '/') or (u = 'MOD');
end;

function IsCmpOp(const u: ShortString): Boolean;
begin
  Result := (u = '=') or (u = '<') or (u = '>') or
            (u = '<=') or (u = '>=') or (u = '<>');
end;

(* Equality (= <>) works on any two operands of the same type and yields Bool.
   Ordering (< > <= >=) is numeric only. *)
function IsEqOp(const u: ShortString): Boolean;
begin
  Result := (u = '=') or (u = '<>');
end;

(* Is t a number (Int or Real), a free variable, or neither? *)
function NumBase(t: PTerm; out b: TBaseType; out isVar: Boolean): Boolean;
begin
  t := Resolve(t);
  isVar := False;
  if t^.Kind = tkBase then
  begin
    b := t^.Base;
    Result := (b = btInt) or (b = btReal);
  end
  else if t^.Kind = tkElemVar then
  begin
    isVar := True;
    Result := True;
  end
  else
    Result := False;
end;

(* A byte-heap cell holds one 4-byte integer, so `@`/`!` can only store a value
   that round-trips through that cell: an Int, a Bool flag, or an address (itself
   a byte offset). A Real is 8 bytes and a String, quotation, object, or vector
   is a tagged handle, so storing one through `!` would truncate it. Those use
   F!/F@ or require an explicit conversion. A still-free element variable is
   allowed: a concrete misuse is caught where the type is pinned. *)
function CellStorable(t: PTerm; out why: AnsiString): Boolean;
begin
  t := Resolve(t);
  why := '';
  case t^.Kind of
    tkElemVar, tkAddr: Result := True;
    tkBase:
      begin
        Result := (t^.Base = btInt) or (t^.Base = btBool);
        if not Result then
          why := 'a cell holds an Int; ' + TermStr(t) +
                 ' does not fit (use F!/F@ for Real, or convert explicitly)';
      end;
  else
    begin
      Result := False;
      why := 'a cell holds an Int; ' + TermStr(t) + ' does not fit';
    end;
  end;
end;

(* Return the top element of a stack and the stack below it. If the stack has no
   explicit top (just a row variable), the row is grown by one fresh element so
   a word like EXECUTE can still name the top that an argument supplies. *)
procedure EnsureTop(const s: TStackType; out top: PTerm; out rest: TStackType);
var ns: TStackType; a: PTerm; R2, i: Integer;
begin
  ns := NormStack(s);
  if Length(ns.Elems) = 0 then
  begin
    a := FreshElem; R2 := FreshRow;
    RowBound[ns.Row] := True;
    RowVal[ns.Row] := Stk(R2, [a]);
    top := a;
    rest.Row := R2; SetLength(rest.Elems, 0);
  end
  else
  begin
    top := ns.Elems[High(ns.Elems)];
    rest.Row := ns.Row;
    SetLength(rest.Elems, Length(ns.Elems) - 1);
    for i := 0 to Length(ns.Elems) - 2 do rest.Elems[i] := ns.Elems[i];
  end;
end;

(* Overloaded arithmetic and comparison: resolve the instance from the two
   operand types on top of the stack. Two Ints give Int (Bool for a comparison),
   two Reals give Real (Bool), a free variable takes the other operand's type,
   two free variables default to Int, and a mix of Int and Real is an error with
   no implicit coercion. *)
function ComposeArith(run: PEffect; const u: ShortString; out err: AnsiString): Boolean;
var
  t1, t2, rt1, rt2: PTerm;
  rest1, rest0: TStackType;
  b1, b2, base, resb: TBaseType;
  v1, v2: Boolean;
begin
  err := '';
  EnsureTop(run^.Outp, t2, rest1);
  EnsureTop(rest1, t1, rest0);
  if IsEqOp(u) then
  begin
    (* equality: operands must share a type, of any kind; the result is Bool *)
    if not UnifyTerm(t1, t2) then
    begin err := u + ' compares values of different types: ' + UnifyErr; Exit(False); end;
    run^.Outp := PushElem(rest0, MkBase(btBool));
    Exit(True);
  end;
  (* byte-granular address arithmetic: address plus or minus an Int is an
     address; one address minus another (same element type) is a byte distance.
     Scaled, element-sized pointer arithmetic is a deferred refinement. *)
  if (u = '+') or (u = '-') then
  begin
    rt1 := Resolve(t1); rt2 := Resolve(t2);
    if (rt1^.Kind = tkAddr) or (rt2^.Kind = tkAddr) then
    begin
      if u = '+' then
      begin
        if (rt1^.Kind = tkAddr) and (rt2^.Kind = tkBase) and (rt2^.Base = btInt) then
        begin run^.Outp := PushElem(rest0, rt1); Exit(True); end;
        if (rt2^.Kind = tkAddr) and (rt1^.Kind = tkBase) and (rt1^.Base = btInt) then
        begin run^.Outp := PushElem(rest0, rt2); Exit(True); end;
        err := '+ on an address needs an address and an Int'; Exit(False);
      end
      else
      begin
        if (rt1^.Kind = tkAddr) and (rt2^.Kind = tkBase) and (rt2^.Base = btInt) then
        begin run^.Outp := PushElem(rest0, rt1); Exit(True); end;
        if (rt1^.Kind = tkAddr) and (rt2^.Kind = tkAddr) then
        begin
          if not UnifyTerm(rt1^.Elem, rt2^.Elem) then
          begin err := '- on addresses of different element types: ' + UnifyErr; Exit(False); end;
          run^.Outp := PushElem(rest0, MkBase(btInt)); Exit(True);
        end;
        err := '- on an address needs Addr Int or two matching addresses'; Exit(False);
      end;
    end;
  end;
  if not (NumBase(t1, b1, v1) and NumBase(t2, b2, v2)) then
  begin err := u + ' needs numeric operands'; Exit(False); end;
  if v1 and v2 then base := btInt
  else if v1 then base := b2
  else if v2 then base := b1
  else if b1 = b2 then base := b1
  else begin err := u + ' mixes Int and Real (convert explicitly)'; Exit(False); end;
  if not UnifyTerm(t1, MkBase(base)) then begin err := UnifyErr; Exit(False); end;
  if not UnifyTerm(t2, MkBase(base)) then begin err := UnifyErr; Exit(False); end;
  if IsCmpOp(u) then resb := btBool else resb := base;
  run^.Outp := PushElem(rest0, MkBase(resb));
  Result := True;
end;

(* True when the current top of stack is a concrete object receiver (an object
   type, or Self in a method body) whose type defines the selector. Used to let a
   field or method selector win over a core word of the same name (for example a
   field `.r` versus the core `.R`): the receiver decides. Non-mutating, so it
   never forces a fresh element onto an empty stack. *)
function ReceiverHasSelector(run: PEffect; const sel: ShortString): Boolean;
var ns: TStackType; top: PTerm; id: Integer; eff: PEffect;
begin
  Result := False;
  ns := NormStack(run^.Outp);
  if Length(ns.Elems) = 0 then Exit;        (* no explicit receiver yet *)
  top := Resolve(ns.Elems[High(ns.Elems)]);
  if top^.Kind = tkSelf then id := CurSelfType
  else if top^.Kind = tkObj then id := top^.ObjId
  else Exit;
  if (id < 0) or (id > High(TypeTable)) then Exit;
  Result := FindMethod(id, sel, eff);
end;

(* Dispatch a selector call at a call site: the receiver is the top of stack and
   its concrete object type must be statically known (the compile-time vtable).
   Its method effect is instantiated and composed. A receiver whose type is not a
   known object is rejected; runtime dispatch on a parent type is a v1-runtime
   concern, out of this standalone checker. *)
function ComposeSelector(run: PEffect; const sel: ShortString; out err: AnsiString): Boolean;
var top: PTerm; rest: TStackType; eff, inst: PEffect; id: Integer; recvSelf: Boolean;
begin
  err := '';
  EnsureTop(run^.Outp, top, rest);
  top := Resolve(top);
  recvSelf := top^.Kind = tkSelf;
  if recvSelf then
    id := CurSelfType                 (* inside a method body: self's concrete type *)
  else if top^.Kind = tkObj then
    id := top^.ObjId
  else
  begin
    err := 'selector ' + sel + ' needs an object receiver, found ' + TermStr(top);
    Exit(False);
  end;
  if not FindMethod(id, sel, eff) then
  begin
    err := 'type ' + TypeTable[id].Name + ' has no method ' + sel;
    Exit(False);
  end;
  inst := Instantiate(eff);
  (* A concrete receiver fixes Self to its type (so an inherited Self-returning
     method yields the child). A Self receiver keeps Self abstract, so returning
     self stays Self and flows out to the method's own call site. *)
  if not recvSelf then inst := SubstSelfEffect(inst, id);
  Result := ComposeEffect(run, inst, err);
end;

(* Defined below; ComposeSeq needs it for the DEFER effect annotation. *)
function ParseAnnotation(const toks: array of ShortString; n: Integer;
  var i: Integer; out eff: PEffect; out err: AnsiString): Boolean; forward;

(* Compose a sequence of tokens into run, handling literals, words, and the
   control-flow constructs, until a token in stops is seen at this level (its
   name is returned in stopTok, with i left pointing at it) or the tokens run
   out (stopTok = ''). Recurses for branch arms and loop bodies. *)
function ComposeSeq(run: PEffect; const defName: ShortString; defSig: PEffect;
  const toks: array of ShortString; n: Integer; var i: Integer;
  const stops: array of ShortString; out stopTok: ShortString;
  out err: AnsiString): Boolean;
var
  utok, st: ShortString;
  thenE, elseE, condE, bodyE, qbody, pushE: PEffect;
  top: PTerm; rest: TStackType; qterm: PTerm; qeff: PEffect; Rp: Integer;
  top2: PTerm; rest2: TStackType; peff: PEffect; vt: PTerm;
  cons, crea: PEffect; rt: PTerm;
  rsSnap, rsThen, rsElse: TTermArr; tid: Integer; initEff: PEffect;
  joinedOut: TStackType; stoErr: AnsiString;
  pickV: Int64; pickCode, pickN, pd: Integer;
  curStk, newStk: TStackType; pickTops: TTermArr;
  xtEff: PEffect; xtName: ShortString;
  newObj: PTerm; newArgs: array of PTerm;
begin
  stopTok := ''; err := '';
  while i < n do
  begin
    utok := UpperCase(toks[i]);
    if InStops(utok, stops) then begin stopTok := utok; Exit(True); end;

    if toks[i] = '(' then
    begin
      while (i < n) and (toks[i] <> ')') do Inc(i);
      if i < n then Inc(i);
      Continue;
    end;

    if utok = 'IF' then
    begin
      Inc(i);
      if not ComposeEffect(run, EffPopBool, err) then Exit(False);
      (* both arms start from the same return-stack state and must agree on it *)
      rsSnap := RetSave;
      thenE := IdentityEffect;
      if not ComposeSeq(thenE, defName, defSig, toks, n, i, ['ELSE', 'THEN'], st, err) then Exit(False);
      if st = '' then begin err := 'IF without THEN'; Exit(False); end;
      rsThen := RetSave;
      RetLoad(rsSnap);
      if st = 'ELSE' then
      begin
        Inc(i);
        elseE := IdentityEffect;
        if not ComposeSeq(elseE, defName, defSig, toks, n, i, ['THEN'], st, err) then Exit(False);
        if st <> 'THEN' then begin err := 'IF/ELSE without THEN'; Exit(False); end;
        Inc(i);
      end
      else
      begin
        Inc(i);                 (* past THEN *)
        elseE := IdentityEffect; (* single-armed: the else is empty, hence neutral *)
      end;
      rsElse := RetSave;
      (* The arms must agree on what they consume, and their results join to a
         common type: equal types stay, two objects widen to a common ancestor. *)
      if not UnifyStack(thenE^.Inp, elseE^.Inp) then
      begin err := 'IF branches have different stack effects: ' + UnifyErr; Exit(False); end;
      if not JoinStack(thenE^.Outp, elseE^.Outp, joinedOut) then
      begin err := 'IF branches have different stack effects: ' + UnifyErr; Exit(False); end;
      if not RetAgree(rsThen, rsElse) then
      begin err := 'IF branches leave the return stack differently: ' + UnifyErr; Exit(False); end;
      RetLoad(rsThen);
      if not ComposeEffect(run, NewEffect(thenE^.Inp, joinedOut), err) then Exit(False);
    end
    else if utok = 'BEGIN' then
    begin
      Inc(i);
      rsSnap := RetSave;        (* the whole loop must be return-stack-neutral *)
      condE := IdentityEffect;
      if not ComposeSeq(condE, defName, defSig, toks, n, i, ['UNTIL', 'WHILE'], st, err) then Exit(False);
      if st = 'UNTIL' then
      begin
        Inc(i);
        (* body (to UNTIL) must leave one Bool: ( A -- A Bool ) *)
        if not UnifyEffect(condE, EffPushBool) then
        begin err := 'BEGIN/UNTIL body must leave one Bool: ' + UnifyErr; Exit(False); end;
        if not RetAgree(RetSave, rsSnap) then
        begin err := 'BEGIN/UNTIL body must be return-stack-neutral: ' + UnifyErr; Exit(False); end;
        RetLoad(rsSnap);
        if not ComposeEffect(run, Neutral(condE^.Inp), err) then Exit(False);
      end
      else if st = 'WHILE' then
      begin
        Inc(i);
        if not UnifyEffect(condE, EffPushBool) then
        begin err := 'BEGIN/WHILE condition must leave one Bool: ' + UnifyErr; Exit(False); end;
        bodyE := IdentityEffect;
        if not ComposeSeq(bodyE, defName, defSig, toks, n, i, ['REPEAT'], st, err) then Exit(False);
        if st <> 'REPEAT' then begin err := 'BEGIN/WHILE without REPEAT'; Exit(False); end;
        Inc(i);
        if not UnifyStack(bodyE^.Inp, bodyE^.Outp) then
        begin err := 'BEGIN/WHILE body must be stack-neutral: ' + UnifyErr; Exit(False); end;
        if not UnifyStack(condE^.Inp, bodyE^.Inp) then
        begin err := 'BEGIN/WHILE loop stack mismatch: ' + UnifyErr; Exit(False); end;
        if not RetAgree(RetSave, rsSnap) then
        begin err := 'BEGIN/WHILE loop must be return-stack-neutral: ' + UnifyErr; Exit(False); end;
        RetLoad(rsSnap);
        if not ComposeEffect(run, Neutral(condE^.Inp), err) then Exit(False);
      end
      else
      begin err := 'BEGIN without UNTIL or WHILE'; Exit(False); end;
    end
    else if utok = 'DO' then
    begin
      Inc(i);
      if not ComposeEffect(run, EffDoConsume, err) then Exit(False);
      rsSnap := RetSave;
      bodyE := IdentityEffect;
      if not ComposeSeq(bodyE, defName, defSig, toks, n, i, ['LOOP'], st, err) then Exit(False);
      if st <> 'LOOP' then begin err := 'DO without LOOP'; Exit(False); end;
      Inc(i);
      if not UnifyStack(bodyE^.Inp, bodyE^.Outp) then
      begin err := 'DO/LOOP body must be stack-neutral: ' + UnifyErr; Exit(False); end;
      if not RetAgree(RetSave, rsSnap) then
      begin err := 'DO/LOOP body must be return-stack-neutral: ' + UnifyErr; Exit(False); end;
      RetLoad(rsSnap);
      if not ComposeEffect(run, Neutral(bodyE^.Inp), err) then Exit(False);
    end
    else if utok = '[:' then
    begin
      Inc(i);
      (* a quotation gets an isolated return stack and must balance it itself *)
      rsSnap := RetSave;
      RetReset;
      qbody := IdentityEffect;
      if not ComposeSeq(qbody, defName, defSig, toks, n, i, [';]'], st, err) then Exit(False);
      if st <> ';]' then begin err := '[: without ;]'; Exit(False); end;
      if Length(RetTypes) > 0 then
      begin err := 'quotation leaves items on the return stack'; Exit(False); end;
      RetLoad(rsSnap);
      Inc(i);
      (* push the quotation's own effect as a value of quotation type *)
      qterm := MkQuot(ApplyEffect(qbody));
      Rp := FreshRow;
      pushE := NewEffect(Stk(Rp, []), Stk(Rp, [qterm]));
      if not ComposeEffect(run, pushE, err) then Exit(False);
    end
    else if utok = 'EXECUTE' then
    begin
      Inc(i);
      (* ( R (R -- S) -- S ): the top must be a quotation whose input matches
         the rest of the stack; the result is that quotation's output. *)
      EnsureTop(run^.Outp, top, rest);
      qeff := NewEffect(Stk(FreshRow, []), Stk(FreshRow, []));
      if not UnifyTerm(top, MkQuot(qeff)) then
      begin err := 'EXECUTE needs a quotation: ' + UnifyErr; Exit(False); end;
      if not UnifyStack(rest, qeff^.Inp) then
      begin err := 'EXECUTE quotation input does not match the stack: ' + UnifyErr; Exit(False); end;
      run^.Outp := qeff^.Outp;
    end
    else if (utok = '''') or (utok = '['']') then
    begin
      (* ` ' name ` and ` ['] name ` push the named word's execution token, typed
         as a quotation carrying that word's stack effect, so EXECUTE runs it the
         same way it runs a `[: ;]` literal. The name must be a known word (not a
         literal). *)
      Inc(i);
      if i >= n then begin err := utok + ' requires a word name'; Exit(False); end;
      xtName := toks[i];
      if IsIntLiteral(xtName) or IsRealLiteral(xtName) or IsStringLiteral(xtName) then
      begin err := utok + ' needs a word name, not a literal: ' + xtName; Exit(False); end;
      if not SigInstance(xtName, defName, defSig, xtEff, err) then Exit(False);
      Rp := FreshRow;
      pushE := NewEffect(Stk(Rp, []), Stk(Rp, [MkQuot(xtEff)]));
      if not ComposeEffect(run, pushE, err) then Exit(False);
      Inc(i);
    end
    else if utok = '>BODY' then
    begin
      (* ( xt -- (Addr Int) ): the data-field address of a CREATE/VARIABLE word.
         The checker accepts any execution token (a quotation-typed value); the
         engine raises at run time if the word has no data field. The address is
         an Int cell, matching how VARIABLE and CREATE data are typed. *)
      Inc(i);
      EnsureTop(run^.Outp, top, rest);
      qeff := NewEffect(Stk(FreshRow, []), Stk(FreshRow, []));
      if not UnifyTerm(top, MkQuot(qeff)) then
      begin err := '>BODY needs an execution token: ' + UnifyErr; Exit(False); end;
      run^.Outp := PushElem(rest, MkAddr(MkBase(btInt)));
    end
    else if utok = 'RECOVER' then
    begin
      Inc(i);
      (* ( R (R -- S) (R -- S) -- S ): a protected quotation with a handler
         quotation of the same effect, so success and failure leave the same
         stack type. The handler takes no error value yet (a deferred
         refinement). The top is the handler, the protected quotation below. *)
      EnsureTop(run^.Outp, top, rest);
      qeff := NewEffect(Stk(FreshRow, []), Stk(FreshRow, []));
      if not UnifyTerm(top, MkQuot(qeff)) then
      begin err := 'RECOVER needs a handler quotation: ' + UnifyErr; Exit(False); end;
      EnsureTop(rest, top2, rest2);
      peff := NewEffect(Stk(FreshRow, []), Stk(FreshRow, []));
      if not UnifyTerm(top2, MkQuot(peff)) then
      begin err := 'RECOVER needs a protected quotation: ' + UnifyErr; Exit(False); end;
      if not UnifyEffect(peff, qeff) then
      begin err := 'RECOVER arms have different effects: ' + UnifyErr; Exit(False); end;
      if not UnifyStack(rest2, peff^.Inp) then
      begin err := 'RECOVER quotation input does not match the stack: ' + UnifyErr; Exit(False); end;
      run^.Outp := peff^.Outp;
    end
    else if utok = 'RECOVER-WHY' then
    begin
      Inc(i);
      (* ( R (R -- S) (R String -- S) -- S ): like RECOVER, but the handler
         receives the error message on top of the restored stack, so it can
         inspect or report the reason. The protected and handler arms share the
         input R and output S; the handler takes one extra String. The top is
         the handler, the protected quotation below. *)
      EnsureTop(run^.Outp, top, rest);
      qeff := NewEffect(Stk(FreshRow, []), Stk(FreshRow, []));
      if not UnifyTerm(top, MkQuot(qeff)) then
      begin err := 'RECOVER-WHY needs a handler quotation: ' + UnifyErr; Exit(False); end;
      EnsureTop(rest, top2, rest2);
      peff := NewEffect(Stk(FreshRow, []), Stk(FreshRow, []));
      if not UnifyTerm(top2, MkQuot(peff)) then
      begin err := 'RECOVER-WHY needs a protected quotation: ' + UnifyErr; Exit(False); end;
      if not UnifyStack(qeff^.Inp, PushElem(peff^.Inp, MkBase(btString))) then
      begin err := 'RECOVER-WHY handler must take the message plus the protected inputs: ' + UnifyErr; Exit(False); end;
      if not UnifyStack(qeff^.Outp, peff^.Outp) then
      begin err := 'RECOVER-WHY arms leave different results: ' + UnifyErr; Exit(False); end;
      if not UnifyStack(rest2, peff^.Inp) then
      begin err := 'RECOVER-WHY quotation input does not match the stack: ' + UnifyErr; Exit(False); end;
      run^.Outp := peff^.Outp;
    end
    else if IsArithOp(utok) or IsCmpOp(utok) then
    begin
      if not ComposeArith(run, utok, err) then Exit(False);
      Inc(i);
    end
    else if utok = 'RECURSE' then
    begin
      (* a self-call by keyword; like a self-name call it needs the definition's
         annotation to have an effect to compose *)
      if defSig = nil then
      begin err := 'RECURSE requires a stack-effect annotation'; Exit(False); end;
      if not ComposeEffect(run, Instantiate(defSig), err) then Exit(False);
      Inc(i);
    end
    else if utok = '>R' then
    begin
      (* move the data top to the return-stack model, tracking its type *)
      EnsureTop(run^.Outp, top, rest);
      run^.Outp := rest;
      RetPush(top);
      Inc(i);
    end
    else if utok = 'R>' then
    begin
      if not RetPop(rt) then begin err := 'R> with an empty return stack'; Exit(False); end;
      run^.Outp := PushElem(run^.Outp, rt);
      Inc(i);
    end
    else if utok = 'R@' then
    begin
      if Length(RetTypes) = 0 then begin err := 'R@ with an empty return stack'; Exit(False); end;
      run^.Outp := PushElem(run^.Outp, RetTypes[High(RetTypes)]);
      Inc(i);
    end
    else if (utok = 'I') or (utok = 'J') then
    begin
      (* The loop index lives on a dedicated loop-control stack the runtime keeps
         separate from the return stack, so a >R inside the body no longer aliases
         it: I and J are free to use while items are on the return stack. *)
      run^.Outp := PushElem(run^.Outp, MkBase(btInt));
      Inc(i);
    end
    else if utok = '@' then
    begin
      (* ( (Addr a) -- a ): the fetched element must fit a cell (see CellStorable) *)
      Inc(i);
      EnsureTop(run^.Outp, top, rest);
      vt := FreshElem;
      if not UnifyTerm(top, MkAddr(vt)) then
      begin err := '@ needs an address: ' + UnifyErr; Exit(False); end;
      if not CellStorable(vt, stoErr) then
      begin err := '@: ' + stoErr; Exit(False); end;
      run^.Outp := PushElem(rest, vt);
    end
    else if utok = '!' then
    begin
      (* ( a (Addr a) -- ): address on top, value below; the value must fit a cell *)
      Inc(i);
      EnsureTop(run^.Outp, top, rest);
      vt := FreshElem;
      if not UnifyTerm(top, MkAddr(vt)) then
      begin err := '! needs an address on top: ' + UnifyErr; Exit(False); end;
      EnsureTop(rest, top2, rest2);
      if not UnifyTerm(top2, vt) then
      begin err := '! value does not match the cell: ' + UnifyErr; Exit(False); end;
      if not CellStorable(vt, stoErr) then
      begin err := '!: ' + stoErr; Exit(False); end;
      run^.Outp := rest2;
    end
    else if (utok = 'PICK') or (utok = 'ROLL') then
    begin
      (* Compile-time-constant stack access. The index must be an integer
         literal written immediately before the word, so the checker knows the
         exact depth and can give a precise stack effect: PICK copies the
         element that deep to the top, ROLL removes it and moves it to the top
         (0 PICK is DUP, 1 PICK is OVER; 1 ROLL is SWAP, 2 ROLL is ROT). The
         runtime-index form is not in the typed core. *)
      if (i = 0) or not IsIntLiteral(toks[i-1]) then
      begin err := utok + ' needs an integer literal index immediately before it'; Exit(False); end;
      Val(toks[i-1], pickV, pickCode);
      if (pickCode <> 0) or (pickV < 0) or (pickV > 255) then
      begin err := utok + ' index out of range (0..255): ' + toks[i-1]; Exit(False); end;
      pickN := pickV;
      (* drop the index literal from the model; the runtime pops it *)
      EnsureTop(run^.Outp, top, rest);
      if not UnifyTerm(top, MkBase(btInt)) then
      begin err := utok + ' index must be Int: ' + UnifyErr; Exit(False); end;
      (* reach pickN+1 deep, collecting the elements at and above the target *)
      SetLength(pickTops, pickN + 1);
      curStk := rest;
      for pd := 0 to pickN do
      begin
        EnsureTop(curStk, top2, rest2);
        pickTops[pd] := top2;
        curStk := rest2;
      end;
      if utok = 'PICK' then
        run^.Outp := PushElem(rest, pickTops[pickN])
      else
      begin
        newStk := curStk;
        for pd := pickN - 1 downto 0 do newStk := PushElem(newStk, pickTops[pd]);
        run^.Outp := PushElem(newStk, pickTops[pickN]);
      end;
      Inc(i);
    end
    else if utok = 'VARIABLE' then
    begin
      Inc(i);
      if i >= n then begin err := 'VARIABLE missing name'; Exit(False); end;
      (* the name later pushes its address; a variable holds one cell (Int) *)
      Rp := FreshRow;
      AddUserSig(toks[i], NewEffect(Stk(Rp, []), Stk(Rp, [MkAddr(MkBase(btInt))])));
      Inc(i);
    end
    else if utok = 'DEFER' then
    begin
      (* `DEFER name ( in -- out )` declares a deferred word with a required
         stack effect. A call site types against that effect; IS checks that the
         assigned token has it. The effect rides in a `( ... )` the engine skips
         as a comment, so no runtime change is needed. *)
      Inc(i);
      if i >= n then begin err := 'DEFER missing name'; Exit(False); end;
      xtName := toks[i];
      Inc(i);
      if (i >= n) or (toks[i] <> '(') then
      begin err := 'DEFER ' + xtName + ' requires a stack-effect annotation, e.g. ( a -- b )'; Exit(False); end;
      if not ParseAnnotation(toks, n, i, xtEff, err) then Exit(False);
      AddUserSig(xtName, xtEff);
    end
    else if utok = 'IS' then
    begin
      (* `IS name ( xt -- )` points a deferred word at an execution token; the
         token's effect must match the word's declared effect. *)
      Inc(i);
      if i >= n then begin err := 'IS requires a word name'; Exit(False); end;
      xtName := toks[i];
      if not SigInstance(xtName, defName, defSig, xtEff, err) then Exit(False);
      EnsureTop(run^.Outp, top, rest);
      if not UnifyTerm(top, MkQuot(xtEff)) then
      begin err := 'IS ' + xtName + ': the token does not match its declared effect: ' + UnifyErr; Exit(False); end;
      run^.Outp := rest;
      Inc(i);
    end
    else if utok = 'BUFFER:' then
    begin
      Inc(i);
      if i >= n then begin err := 'BUFFER: missing name'; Exit(False); end;
      EnsureTop(run^.Outp, top, rest);          (* consumes a byte count ( Int -- ) *)
      if not UnifyTerm(top, MkBase(btInt)) then
      begin err := 'BUFFER: size must be Int: ' + UnifyErr; Exit(False); end;
      run^.Outp := rest;
      Rp := FreshRow;
      AddUserSig(toks[i], NewEffect(Stk(Rp, []), Stk(Rp, [MkAddr(MkBase(btInt))])));
      Inc(i);
    end
    else if utok = 'CONSTANT' then
    begin
      Inc(i);
      if i >= n then begin err := 'CONSTANT missing name'; Exit(False); end;
      EnsureTop(run^.Outp, top, rest);          (* the value gives the type *)
      vt := ApplyTerm(top);
      if ContainerFreeElem(vt) then
      begin err := 'CONSTANT ' + toks[i] + ': a container needs a determined element type here'; Exit(False); end;
      Rp := FreshRow;
      AddUserSig(toks[i], NewEffect(Stk(Rp, []), Stk(Rp, [vt])));
      run^.Outp := rest;
      Inc(i);
    end
    else if utok = 'VALUE' then
    begin
      Inc(i);
      if i >= n then begin err := 'VALUE missing name'; Exit(False); end;
      EnsureTop(run^.Outp, top, rest);
      vt := ApplyTerm(top);
      if ContainerFreeElem(vt) then
      begin err := 'VALUE ' + toks[i] + ': a container needs a determined element type here'; Exit(False); end;
      AddValueName(toks[i], vt);                (* TO may store this type *)
      Rp := FreshRow;
      AddUserSig(toks[i], NewEffect(Stk(Rp, []), Stk(Rp, [vt])));
      run^.Outp := rest;
      Inc(i);
    end
    else if utok = 'TO' then
    begin
      Inc(i);
      if i >= n then begin err := 'TO missing name'; Exit(False); end;
      if not FindValueName(toks[i], vt) then
      begin err := 'TO: ' + toks[i] + ' is not a VALUE'; Exit(False); end;
      EnsureTop(run^.Outp, top, rest);
      if not UnifyTerm(top, vt) then
      begin err := 'TO ' + toks[i] + ' type mismatch: ' + UnifyErr; Exit(False); end;
      run^.Outp := rest;
      Inc(i);
    end
    else if utok = 'CREATE' then
    begin
      Inc(i);
      if CreateIsNoName then
        (* inside a defining word's pre-DOES> part: the name comes later, and
           CREATE leaves nothing on the stack here *)
      else
      begin
        (* a top-level CREATE: read the name, which later pushes its data address *)
        if i >= n then begin err := 'CREATE missing name'; Exit(False); end;
        Rp := FreshRow;
        AddUserSig(toks[i], NewEffect(Stk(Rp, []), Stk(Rp, [MkAddr(MkBase(btInt))])));
        Inc(i);
      end;
    end
    else if utok = 'SEE' then
    begin
      (* SEE <name>: decompile a word. The name is any dictionary word, not
         necessarily a typed value, so consume it without checking. Neutral on
         the stack. *)
      Inc(i);
      if i >= n then begin err := 'SEE missing name'; Exit(False); end;
      Inc(i);
    end
    else if utok = 'WORDS' then
    begin
      (* WORDS lists the dictionary, with an optional name-prefix filter. The
         runtime greedily reads the next token on the line as the prefix, so
         consume one here too when a non-structural token follows. Neutral. *)
      Inc(i);
      if (i < n) and not InStops(UpperCase(toks[i]), stops) then Inc(i);
    end
    else if utok = 'DOES>' then
    begin err := 'DOES> outside a defining word'; Exit(False); end
    else if FindDefWord(utok, cons, crea) then
    begin
      (* invoke a defining word: consume its inputs, read the new name, and give
         that name the synthesized effect of the word being created *)
      if not ComposeEffect(run, Instantiate(cons), err) then Exit(False);
      Inc(i);
      if i >= n then begin err := utok + ' missing name'; Exit(False); end;
      AddUserSig(toks[i], Instantiate(crea));
      Inc(i);
    end
    else if (FindType(toks[i]) >= 0)
            and (i + 1 < n) and (UpperCase(toks[i + 1]) = 'NEW') then
    begin
      (* a type name is a value only as `TYPE NEW`: construct an instance. If the
         type (or an ancestor) defines .init, NEW runs it ( args ... obj -- obj ),
         so the args are consumed and an instance of the type is left. A type name
         not before NEW is handled below, so a type that shares a name with a core
         or user word (e.g. a type named BASE) still reaches that word. *)
      tid := FindType(toks[i]);
      Rp := FreshRow;
      if Length(TypeTable[tid].Params) = 0 then
        newObj := MkObj(tid)
      else
      begin
        (* a fresh type argument per construction, pinned by the arguments the
           field setters or .init receive and by later use *)
        SetLength(newArgs, Length(TypeTable[tid].Params));
        for pd := 0 to High(newArgs) do newArgs[pd] := FreshElem;
        newObj := MkObjA(tid, newArgs);
      end;
      pushE := NewEffect(Stk(Rp, []), Stk(Rp, [newObj]));
      if not ComposeEffect(run, pushE, err) then Exit(False);
      if FindMethod(tid, '.init', initEff) then
        if not ComposeEffect(run, SubstSelfEffect(Instantiate(initEff), tid), err) then Exit(False);
      Inc(i); Inc(i);         (* past TYPE NEW *)
    end
    else if (FindType(toks[i]) >= 0) and (LookupSig(toks[i]) = nil) then
    begin
      (* a type name not before NEW, and not also a word: the only use of a bare
         type name is construction, so this is an error. When a word of the same
         name exists (a shadowed core word), control falls through to it instead. *)
      err := 'type name ' + toks[i] + ' is only valid before NEW'; Exit(False);
    end
    else if utok = 'SUPER' then
    begin
      (* SUPER .sel calls the parent's .sel on the current (Self) receiver,
         bypassing this type's override. Static, like Smalltalk super: it binds
         to the parent of the type being defined, not the receiver's type. *)
      if CurSelfType < 0 then begin err := 'SUPER is only valid in a method body'; Exit(False); end;
      tid := TypeTable[CurSelfType].Parent;
      if tid < 0 then
      begin err := 'SUPER in ' + TypeTable[CurSelfType].Name + ': type has no parent'; Exit(False); end;
      Inc(i);
      if i >= n then begin err := 'SUPER missing selector'; Exit(False); end;
      if not FindMethod(tid, toks[i], initEff) then
      begin err := 'SUPER: parent ' + TypeTable[tid].Name + ' has no method ' + toks[i]; Exit(False); end;
      (* receiver stays Self, so the parent method composes against self and a
         Self return flows on unchanged *)
      if not ComposeEffect(run, Instantiate(initEff), err) then Exit(False);
      Inc(i);
    end
    else if (Length(toks[i]) >= 2) and (toks[i][1] = '.') and not IsRealLiteral(toks[i])
            and (ReceiverHasSelector(run, toks[i]) or (LookupSig(toks[i]) = nil)) then
    begin
      (* A `.`-prefixed token is an object selector either when the receiver on top
         of the stack has a method of that name (so a field such as `.r` is not
         shadowed by the core `.R`), or when it is not a known core or user word.
         Selectors live in a type's method table, never in the signature table. *)
      if not ComposeSelector(run, toks[i], err) then Exit(False);
      Inc(i);
    end
    else
    begin
      if not StepWord(toks[i], defName, defSig, run, err) then Exit(False);
      Inc(i);
    end;
  end;
  Result := True;
end;

(* Parse an optional `{ a b ... }` locals list at the head of a body. The top
   data items are bound to the names, right to left (the last name takes the
   top), popped from run, and recorded as read-only locals. Does nothing if the
   next token is not `{`. *)
function ParseLocals(const toks: array of ShortString; n: Integer;
  var i: Integer; run: PEffect; out err: AnsiString): Boolean;
var names: array of ShortString; k: Integer; t: PTerm; rest: TStackType;
begin
  err := '';
  if (i >= n) or (toks[i] <> '{') then Exit(True);
  Inc(i);                 (* past '{' *)
  SetLength(names, 0);
  while (i < n) and (toks[i] <> '}') do
  begin
    SetLength(names, Length(names) + 1);
    names[High(names)] := toks[i];
    Inc(i);
  end;
  if i >= n then begin err := 'locals list { missing }'; Exit(False); end;
  Inc(i);                 (* past '}' *)
  for k := High(names) downto 0 do
  begin
    EnsureTop(run^.Outp, t, rest);
    run^.Outp := rest;
    AddLocal(names[k], t);
  end;
  Result := True;
end;

(* Parse an annotation ( types -- types ) starting at toks[i] = '('. A bare type
   name Int/Real/Bool/String is a base type; any other name is an element
   variable (same name, same variable within the annotation). A fresh row
   variable is shared by both sides, so an annotation is row-polymorphic. *)
function ParseAnnotation(const toks: array of ShortString; n: Integer;
  var i: Integer; out eff: PEffect; out err: AnsiString): Boolean;
var
  R: Integer;
  names: array of ShortString;
  vars: array of PTerm;
  inElems, outElems: array of PTerm;
  side: Integer;         (* 0 = inputs, 1 = outputs *)
  t: PTerm;

  function VarFor(const nm: ShortString): PTerm;
  var j: Integer;
  begin
    for j := 0 to High(names) do
      if names[j] = nm then Exit(vars[j]);
    SetLength(names, Length(names) + 1);
    SetLength(vars, Length(vars) + 1);
    names[High(names)] := nm;
    vars[High(vars)] := FreshElem;
    Result := vars[High(vars)];
  end;

  (* Parse one type, advancing i past it. A bare token is a base type or an
     element variable; a parenthesized group is a compound type. The container
     constructors `( Addr <type> )` and `( Vector <type> )` are parsed
     recursively, so `( Addr ( Addr a ) )` and the like work. A parenthesized
     group with a `--` is a quotation type, a nested stack effect written the
     same way as the top-level annotation, for example `( a -- )` or
     `( Int Int -- Int )`. Element names are shared with the enclosing
     annotation, so the `a` in `( ( Vector a ) ( a -- ) -- )` is one element
     type; each quotation gets its own fresh row, so it stays polymorphic in
     whatever sits below it on the stack. *)
  function ParseAnnType(out ty: PTerm): Boolean;
  var
    inner, t2: PTerm; head: ShortString;
    qRow, qSide, gid: Integer;
    qIn, qOut, gargs: array of PTerm;
  begin
    if (i < n) and (toks[i] = '(') then
    begin
      Inc(i);               (* past '(' *)
      if i >= n then begin err := 'annotation type: unexpected end'; Exit(False); end;
      head := UpperCase(toks[i]);
      if (head = 'ADDR') or (head = 'VECTOR') then
      begin
        Inc(i);             (* past the constructor name *)
        if not ParseAnnType(inner) then Exit(False);
        if (i >= n) or (toks[i] <> ')') then
        begin err := 'annotation type: ( ' + head + ' ... missing )'; Exit(False); end;
        Inc(i);             (* past ')' *)
        if head = 'ADDR' then ty := MkAddr(inner) else ty := MkVec(inner);
        Exit(True);
      end;
      gid := FindType(toks[i]);
      if (gid >= 0) and (Length(TypeTable[gid].Params) > 0) then
      begin
        (* applied generic constructor: ( Name T1 T2 ... ) *)
        Inc(i);             (* past the type name *)
        SetLength(gargs, 0);
        while (i < n) and (toks[i] <> ')') do
        begin
          if not ParseAnnType(t2) then Exit(False);
          SetLength(gargs, Length(gargs) + 1);
          gargs[High(gargs)] := t2;
        end;
        if (i >= n) or (toks[i] <> ')') then
        begin err := 'annotation type: ( ' + toks[i - 1] + ' ... missing )'; Exit(False); end;
        if Length(gargs) <> Length(TypeTable[gid].Params) then
        begin err := 'type ' + TypeTable[gid].Name + ' takes ' +
          IntToStr(Length(TypeTable[gid].Params)) + ' arguments'; Exit(False); end;
        Inc(i);             (* past ')' *)
        ty := MkObjA(gid, gargs);
        Exit(True);
      end;
      (* Not a constructor: a quotation type, parsed as a nested effect with its
         own row. The element-name scope is the enclosing VarFor. *)
      qRow := FreshRow;
      qSide := 0;
      SetLength(qIn, 0); SetLength(qOut, 0);
      while (i < n) and (toks[i] <> ')') do
      begin
        if toks[i] = '--' then
        begin
          if qSide = 1 then begin err := 'quotation annotation has two --'; Exit(False); end;
          qSide := 1;
          Inc(i);
        end
        else
        begin
          if not ParseAnnType(t2) then Exit(False);
          if qSide = 0 then
          begin
            SetLength(qIn, Length(qIn) + 1); qIn[High(qIn)] := t2;
          end
          else
          begin
            SetLength(qOut, Length(qOut) + 1); qOut[High(qOut)] := t2;
          end;
        end;
      end;
      if (i >= n) or (toks[i] <> ')') then
      begin err := 'quotation annotation missing )'; Exit(False); end;
      if qSide = 0 then
      begin err := 'quotation annotation missing --'; Exit(False); end;
      Inc(i);               (* past ')' *)
      ty := MkQuot(NewEffect(Stk(qRow, qIn), Stk(qRow, qOut)));
      Exit(True);
    end;
    if i >= n then begin err := 'annotation type: unexpected end'; Exit(False); end;
    if not TypeByName(toks[i], ty) then ty := VarFor(toks[i]);
    Inc(i);
    Result := True;
  end;

begin
  err := '';
  R := FreshRow;
  Inc(i);                 (* past '(' *)
  side := 0;
  SetLength(inElems, 0); SetLength(outElems, 0);
  while (i < n) and (toks[i] <> ')') do
  begin
    if toks[i] = '--' then
    begin
      if side = 1 then begin err := 'annotation has two --'; Exit(False); end;
      side := 1;
      Inc(i);
    end
    else
    begin
      if not ParseAnnType(t) then Exit(False);
      if side = 0 then
      begin
        SetLength(inElems, Length(inElems) + 1);
        inElems[High(inElems)] := t;
      end
      else
      begin
        SetLength(outElems, Length(outElems) + 1);
        outElems[High(outElems)] := t;
      end;
    end;
  end;
  if (i >= n) or (toks[i] <> ')') then begin err := 'annotation missing )'; Exit(False); end;
  if side = 0 then begin err := 'annotation missing --'; Exit(False); end;
  Inc(i);                 (* past ')' *)
  eff := NewEffect(Stk(R, inElems), Stk(R, outElems));
  Result := True;
end;

(* Parse ':' NAME [annotation] body ';', adding NAME's signature. *)
function ParseDefinition(const toks: array of ShortString; n: Integer;
  var i: Integer; out err: AnsiString): Boolean;
var
  name, st: ShortString;
  annSig, body, annInst, consume, created: PEffect;
  j: Integer; hasCreate: Boolean;
  rsOuter: TTermArr;
begin
  err := '';
  Inc(i);                 (* past ':' *)
  if i >= n then begin err := ': missing name'; Exit(False); end;
  name := toks[i]; Inc(i);
  annSig := nil;
  if (i < n) and (toks[i] = '(') then
    if not ParseAnnotation(toks, n, i, annSig, err) then Exit(False);

  (* A body that uses CREATE defines a defining word: calling it builds a new
     word. Scan ahead (to the closing ;) to decide. *)
  hasCreate := False;
  j := i;
  while (j < n) and (toks[j] <> ';') do
  begin
    if UpperCase(toks[j]) = 'CREATE' then begin hasCreate := True; Break; end;
    Inc(j);
  end;
  (* a definition has its own return-stack scope, empty in and out *)
  rsOuter := RetSave;
  RetReset;

  if hasCreate then
  begin
    (* Pre-DOES> part: the defining action, consumed when the word is invoked.
       CREATE there neither reads a name nor touches the stack. *)
    CreateIsNoName := True;
    consume := IdentityEffect;
    if not ComposeSeq(consume, name, nil, toks, n, i, ['DOES>', ';'], st, err) then
    begin CreateIsNoName := False; err := 'in defining word ' + name + ': ' + err; Exit(False); end;
    CreateIsNoName := False;
    if Length(RetTypes) > 0 then
    begin err := 'defining word ' + name + ' leaves items on the return stack'; Exit(False); end;
    (* The created word starts by pushing its data address; a DOES> part, if
       present, then runs over that address. *)
    created := IdentityEffect;
    created^.Outp := PushElem(created^.Outp, MkAddr(MkBase(btInt)));
    if st = 'DOES>' then
    begin
      Inc(i);
      RetReset;
      if not ComposeSeq(created, name, nil, toks, n, i, [';'], st, err) then
      begin err := 'in defining word ' + name + ' DOES>: ' + err; Exit(False); end;
      if Length(RetTypes) > 0 then
      begin err := 'DOES> part of ' + name + ' leaves items on the return stack'; Exit(False); end;
    end;
    if st <> ';' then begin err := 'defining word ' + name + ' missing ;'; Exit(False); end;
    Inc(i);                 (* past ';' *)
    RetLoad(rsOuter);
    AddDefWord(name, ApplyEffect(consume), ApplyEffect(created));
    Exit(True);
  end;

  if annSig <> nil then
    AddUserSig(name, annSig);    (* provisional, so the body may recurse *)

  (* Seed the body from the annotation's declared input when present, so the
     running stack already carries the annotated operand types. This lets
     overloaded arithmetic resolve against the declared type (for example a
     Real argument makes DUP * a Real multiply) instead of defaulting to Int. *)
  annInst := nil;
  if annSig <> nil then
  begin
    annInst := Instantiate(annSig);
    body := NewEffect(annInst^.Inp, Stk(annInst^.Inp.Row, annInst^.Inp.Elems));
  end
  else
    body := IdentityEffect;

  (* an optional `{ ... }` locals list binds the top items by name *)
  ClearLocals;
  if not ParseLocals(toks, n, i, body, err) then
  begin ClearLocals; err := 'in definition ' + name + ': ' + err; Exit(False); end;

  if not ComposeSeq(body, name, annSig, toks, n, i, [';'], st, err) then
  begin
    ClearLocals;
    err := 'in definition ' + name + ': ' + err;
    Exit(False);
  end;
  ClearLocals;
  if st <> ';' then begin err := 'definition ' + name + ' missing ;'; Exit(False); end;
  if Length(RetTypes) > 0 then
  begin err := 'definition ' + name + ' leaves items on the return stack (missing R>)'; Exit(False); end;
  RetLoad(rsOuter);
  Inc(i);                 (* past ';' *)

  if annSig <> nil then
  begin
    (* body^.Inp is the annotation input by construction; only the output of the
       composed body must still match the annotation's declared output. *)
    if not UnifyStack(body^.Outp, annInst^.Outp) then
    begin
      err := 'definition ' + name + ' body does not match its annotation: ' + UnifyErr;
      Exit(False);
    end;
    (* Store the body-constrained annotation (the principal type), not the
       declared one. If the body forced an annotation variable to a concrete
       type, that variable must not stay polymorphic, or the signature would
       admit values the body cannot handle. A genuinely polymorphic body leaves
       its variables free, so its annotation is kept as written. *)
    AddUserSig(name, ApplyEffect(annInst));
  end
  else
    AddUserSig(name, ApplyEffect(body));   (* store the inferred effect *)
  Result := True;
end;

(* Parse `OBJECT NAME [EXTENDS PARENT] <field-decls> END-OBJECT`, or the generic
   form `OBJECT ( NAME p1 p2 ... ) <field-decls> END-OBJECT`. Each field
   `FIELD .name ( Type )` generates a getter `.name ( R Self -- R T )` and a setter
   `.name! ( R T Self -- R )`. A child seeds its method table from its parent,
   re-typing each inherited receiver to the child. A generic type names its
   parameters in the head; a field type may be a parameter name, and the receiver
   is the applied form (NAME p1 p2 ...) so a call site binds the parameters from
   the actual arguments. Generics carry no inheritance (no EXTENDS). *)
function ParseObject(const toks: array of ShortString; n: Integer;
  var i: Integer; out err: AnsiString): Boolean;
var
  name, sel, setsel: ShortString;
  id, parent, j, Rr: Integer;
  fterm, recv: PTerm; getEff, setEff: PEffect;
  paramNames: array of ShortString;
  pv: PTerm;

  (* Resolve a field type token: a parameter name of this generic type, else a
     base or declared object type. *)
  function FieldType(const tok: ShortString; out ty: PTerm): Boolean;
  var k: Integer;
  begin
    for k := 0 to High(paramNames) do
      if paramNames[k] = tok then
      begin ty := MkElem(TypeTable[id].Params[k]); Exit(True); end;
    Result := TypeByName(tok, ty);
  end;

begin
  err := '';
  SetLength(paramNames, 0);
  Inc(i);                 (* past OBJECT *)
  if i >= n then begin err := 'OBJECT missing name'; Exit(False); end;
  parent := -1;

  if toks[i] = '(' then
  begin
    (* generic head: ( NAME p1 p2 ... ) *)
    Inc(i);               (* past '(' *)
    if i >= n then begin err := 'OBJECT ( missing type name'; Exit(False); end;
    name := toks[i]; Inc(i);
    while (i < n) and (toks[i] <> ')') do
    begin
      SetLength(paramNames, Length(paramNames) + 1);
      paramNames[High(paramNames)] := toks[i];
      Inc(i);
    end;
    if i >= n then begin err := 'OBJECT ( ' + name + ' missing )'; Exit(False); end;
    if Length(paramNames) = 0 then
    begin err := 'generic object ' + name + ' needs at least one parameter'; Exit(False); end;
    Inc(i);               (* past ')' *)
  end
  else
  begin
    name := toks[i]; Inc(i);
    if (i < n) and (UpperCase(toks[i]) = 'EXTENDS') then
    begin
      Inc(i);
      if i >= n then begin err := 'EXTENDS missing parent type'; Exit(False); end;
      parent := FindType(toks[i]);
      if parent < 0 then begin err := 'unknown parent type ' + toks[i]; Exit(False); end;
      Inc(i);
    end;
  end;
  if FindType(name) >= 0 then begin err := 'type ' + name + ' already defined'; Exit(False); end;

  (* register before the fields so a field may name the type itself *)
  SetLength(TypeTable, Length(TypeTable) + 1);
  id := High(TypeTable);
  TypeTable[id].Name := name;
  TypeTable[id].Parent := parent;
  TypeTable[id].Sealed := False;
  SetLength(TypeTable[id].Methods, 0);
  (* A fresh element variable per parameter, held for the type's lifetime so
     field and method templates share one variable per parameter. *)
  SetLength(TypeTable[id].Params, Length(paramNames));
  for j := 0 to High(paramNames) do
  begin
    pv := FreshElem;
    TypeTable[id].Params[j] := pv^.VarId;
  end;
  (* Inherit the parent's methods verbatim. Their receiver is Self, which the
     call site binds to the actual (child) receiver type, so no re-typing is
     needed here and inherited Self-returning methods report the child. *)
  if parent >= 0 then
    for j := 0 to High(TypeTable[parent].Methods) do
      AddMethod(id, TypeTable[parent].Methods[j].Sel, TypeTable[parent].Methods[j].Eff);

  (* Each field is `FIELD .sel ( Type )`. The ( Type ) is a one-token type the
     engine skips as a comment and the checker reads. It generates a getter
     .sel ( obj -- Type ) and a setter .sel! ( Type obj -- ), both consuming the
     receiver, matching the engine's value-cell accessors. *)
  while (i < n) and (UpperCase(toks[i]) <> 'END-OBJECT') do
  begin
    if UpperCase(toks[i]) <> 'FIELD' then
    begin err := 'object ' + name + ': expected FIELD'; Exit(False); end;
    Inc(i);
    if i >= n then begin err := 'object ' + name + ': FIELD missing selector'; Exit(False); end;
    sel := toks[i]; Inc(i);
    if (i >= n) or (toks[i] <> '(') then
    begin err := 'object ' + name + ': field ' + sel + ' needs a type, as ( Type )'; Exit(False); end;
    Inc(i);                 (* past '(' *)
    if (i >= n) or not FieldType(toks[i], fterm) then
    begin err := 'object ' + name + ': unknown field type for ' + sel; Exit(False); end;
    Inc(i);
    if (i >= n) or (toks[i] <> ')') then
    begin err := 'object ' + name + ': field ' + sel + ' type must be one ( Type )'; Exit(False); end;
    Inc(i);                 (* past ')' *)
    setsel := sel + '!';
    recv := ReceiverTerm(id);
    Rr := FreshRow;
    getEff := NewEffect(Stk(Rr, [recv]), Stk(Rr, [fterm]));
    AddMethod(id, sel, ApplyEffect(getEff));
    Rr := FreshRow;
    setEff := NewEffect(Stk(Rr, [fterm, recv]), Stk(Rr, []));
    AddMethod(id, setsel, ApplyEffect(setEff));
  end;
  if i >= n then begin err := 'object ' + name + ' missing END-OBJECT'; Exit(False); end;
  Inc(i);                 (* past END-OBJECT *)
  Result := True;
end;

(* Parse `M: TYPE .sel body ;`. The body is inferred like a colon word, but it
   starts with the receiver (type TYPE) on top of the stack, matching the engine:
   a method runs with its receiver on top. Access it stack-style (DUP ...) or
   name it with a local, e.g. `.init { r self } ...`. There is no SELF word. The
   method's effect is simply the inferred body effect (receiver on top in). *)
function ParseMethod(const toks: array of ShortString; n: Integer;
  var i: Integer; out err: AnsiString): Boolean;
var
  tname, sel, st: ShortString;
  id, R, k: Integer;
  body, newEff, prevEff: PEffect;
  recv: PTerm; recvArgs: array of PTerm;
begin
  err := '';
  Inc(i);                 (* past M: *)
  if i >= n then begin err := 'M: missing type name'; Exit(False); end;
  tname := toks[i];
  id := FindType(tname);
  if id < 0 then begin err := 'M: unknown type ' + tname; Exit(False); end;
  if TypeTable[id].Sealed then begin err := 'type ' + tname + ' is sealed'; Exit(False); end;
  Inc(i);
  if i >= n then begin err := 'M: ' + tname + ' missing selector'; Exit(False); end;
  sel := toks[i]; Inc(i);

  (* seed the body with the receiver on top of the stack. A plain type uses Self;
     a generic uses its applied form with fresh argument variables (not the type's
     canonical parameter variables, which would leak bindings into the stored
     field templates), so field selectors instantiate and unify against them. *)
  if Length(TypeTable[id].Params) = 0 then
    recv := MkSelf
  else
  begin
    SetLength(recvArgs, Length(TypeTable[id].Params));
    for k := 0 to High(recvArgs) do recvArgs[k] := FreshElem;
    recv := MkObjA(id, recvArgs);
  end;
  R := FreshRow;
  body := NewEffect(Stk(R, [recv]), Stk(R, [recv]));
  ClearLocals;
  CurSelfType := id;        (* Self now unifies with this type; SUPER sees its parent *)
  if not ParseLocals(toks, n, i, body, err) then
  begin ClearLocals; CurSelfType := -1; err := 'in method ' + tname + ' ' + sel + ': ' + err; Exit(False); end;
  if not ComposeSeq(body, '', nil, toks, n, i, [';'], st, err) then
  begin
    ClearLocals; CurSelfType := -1;
    err := 'in method ' + tname + ' ' + sel + ': ' + err;
    Exit(False);
  end;
  ClearLocals; CurSelfType := -1;
  if st <> ';' then begin err := 'method ' + tname + ' ' + sel + ' missing ;'; Exit(False); end;
  if Length(RetTypes) > 0 then
  begin err := 'method ' + tname + ' ' + sel + ' leaves items on the return stack'; Exit(False); end;
  Inc(i);                 (* past ';' *)

  (* Override conformance: dispatch is dynamic (the runtime picks the method by
     the receiver's actual type) while the checker types a selector by the static
     type, so every implementation registered under a selector must share one
     external effect. If this type already has the selector (inherited from the
     parent or defined earlier), the override must match it. Without this, a child
     could override with a different effect and a call typed against the parent
     would run it unsoundly (for example a parent getter typed `-- Int` whose
     child override returns a String).

     The test is one-directional: the override must be equal to or more general
     than the parent signature, so the parent is an instance of the override.
     The override instantiates with flexible variables, the parent with rigid
     skolems (see OverrideConforms). An inherited entry shares the parent's
     stored effect, whose row carries its own refinement, and rows stay flexible
     in the check, so a contract-equivalent override (a SUPER-chained
     constructor, say) still conforms. An override that specializes a polymorphic
     parent method, a concrete type where the parent had a variable, now fails,
     closing that hole. *)
  newEff := ApplyEffect(body);
  if FindMethod(id, sel, prevEff) then
    if not OverrideConforms(newEff, prevEff) then
    begin
      err := 'method ' + tname + ' ' + sel + ' does not match the signature it ' +
             'overrides: has ' + EffectStr(newEff) + ', expected ' +
             EffectStr(prevEff);
      Exit(False);
    end;
  AddMethod(id, sel, newEff);
  Result := True;
end;

(* Parse `SEALED TYPE`: close a type to further M: attachment. *)
function ParseSealed(const toks: array of ShortString; n: Integer;
  var i: Integer; out err: AnsiString): Boolean;
var id: Integer;
begin
  err := '';
  Inc(i);                 (* past SEALED *)
  if i >= n then begin err := 'SEALED missing type name'; Exit(False); end;
  id := FindType(toks[i]);
  if id < 0 then begin err := 'SEALED unknown type ' + toks[i]; Exit(False); end;
  TypeTable[id].Sealed := True;
  Inc(i);
  Result := True;
end;

(* The statement loop shared by the whole-program and incremental entry points:
   dispatch each top-level token to the matching parser, composing phrases onto
   run, and require the return stack to be balanced at the end. *)
function RunTokens(const toks: array of ShortString; n: Integer; run: PEffect;
  out ErrMsg: AnsiString): Boolean;
var i: Integer; st: ShortString;
begin
  i := 0;
  while i < n do
  begin
    if toks[i] = ':' then
    begin
      if not ParseDefinition(toks, n, i, ErrMsg) then Exit(False);
    end
    else if UpperCase(toks[i]) = 'OBJECT' then
    begin
      if not ParseObject(toks, n, i, ErrMsg) then Exit(False);
    end
    else if UpperCase(toks[i]) = 'M:' then
    begin
      if not ParseMethod(toks, n, i, ErrMsg) then Exit(False);
    end
    else if UpperCase(toks[i]) = 'SEALED' then
    begin
      if not ParseSealed(toks, n, i, ErrMsg) then Exit(False);
    end
    else
    begin
      (* compose top-level words and control flow until the next statement *)
      if not ComposeSeq(run, '', nil, toks, n, i, [':', 'OBJECT', 'M:', 'SEALED'],
                        st, ErrMsg) then Exit(False);
    end;
  end;

  if Length(RetTypes) > 0 then
  begin
    ErrMsg := 'unbalanced return stack: ' + IntToStr(Length(RetTypes)) +
              ' item(s) left by >R with no matching R>';
    Exit(False);
  end;
  Result := True;
end;

function CheckProgram(const Src: AnsiString; out EffStr: AnsiString;
  out ErrMsg: AnsiString): Boolean;
var
  toks: array[0..4095] of ShortString;
  n: Integer;
  run: PEffect;
begin
  ResetTypes;
  BuildTemplates;
  SetLength(UserSigs, 0);
  SetLength(ValueNames, 0);
  SetLength(DefWords, 0);
  CreateIsNoName := False;
  RetReset;
  ClearLocals;
  EffStr := ''; ErrMsg := ''; UnifyErr := '';
  SplitTokens(Src, toks, n);

  run := IdentityEffect;
  if not RunTokens(toks, n, run, ErrMsg) then Exit(False);

  EffStr := EffectStr(run);
  Result := True;
end;

procedure InitUnitContext;
begin
  PUserSigsN := 0;
  PTypeTableN := 0;
  PValueNamesN := 0;
  PDefWordsN := 0;
  PAccStack := nil;
  StagedRun := nil;
end;

function CheckUnit(const UnitSrc: AnsiString; out EffStr: AnsiString;
  out ErrMsg: AnsiString): Boolean;
var
  toks: array[0..4095] of ShortString;
  n, i: Integer;
  run: PEffect;
begin
  (* A fresh per-run arena: ResetTypes frees the previous unit's inference terms
     and clears the bindings and the (per-run) TypeTable. The persistent context
     lives in the template arena and survives. *)
  ResetTypes;
  BuildTemplates;
  (* The working word/value/defining-word tables start empty; their lookups fall
     back to the persistent context, so there is no per-unit copy of the whole
     accumulated set (which would reintroduce the quadratic cost). The type table
     is the exception: tkObj carries an index into one contiguous table, so the
     persistent types must be present at their own indices. They are copied in
     with independent method arrays (a unit may attach or overwrite a method),
     but this is bounded by the type count, which is small, not by the far larger
     number of plain definitions. *)
  SetLength(UserSigs, 0);
  SetLength(ValueNames, 0);
  SetLength(DefWords, 0);
  SetLength(TypeTable, PTypeTableN);
  for i := 0 to PTypeTableN - 1 do
  begin
    TypeTable[i].Name := PTypeTable[i].Name;
    TypeTable[i].Parent := PTypeTable[i].Parent;
    TypeTable[i].Sealed := PTypeTable[i].Sealed;
    TypeTable[i].Methods := Copy(PTypeTable[i].Methods, 0, Length(PTypeTable[i].Methods));
    TypeTable[i].Params := Copy(PTypeTable[i].Params, 0, Length(PTypeTable[i].Params));
  end;
  CreateIsNoName := False;
  RetReset;
  ClearLocals;
  EffStr := ''; ErrMsg := ''; UnifyErr := '';
  SplitTokens(UnitSrc, toks, n);

  (* Seed the running stack from the accumulated top-level effect, so composition
     continues where the last accepted unit left off. By associativity this gives
     the same result as composing the whole program at once. *)
  if PAccStack = nil then run := IdentityEffect
  else run := Instantiate(PAccStack);
  if not RunTokens(toks, n, run, ErrMsg) then Exit(False);

  EffStr := EffectStr(run);
  StagedRun := run;
  Result := True;
end;

procedure CommitUnit;
var i, j, prevN, oldTypeN: Integer; prevMethods: array of TMethodDef;
begin
  (* Append the unit's new signatures, frozen. The working tables hold only this
     unit's additions (lookups fall back to the persistent context), so every
     working entry is new and holds per-run terms safe to freeze. The persistent
     arrays over-allocate and grow by their N counters, so appending stays
     amortized O(1) rather than copying the whole array on every definition. *)
  for i := 0 to High(UserSigs) do
  begin
    if PUserSigsN >= Length(PUserSigs) then
      SetLength(PUserSigs, 16 + Length(PUserSigs) * 2);
    PUserSigs[PUserSigsN].Name := UserSigs[i].Name;
    PUserSigs[PUserSigsN].Eff := FreezeEffect(UserSigs[i].Eff);
    Inc(PUserSigsN);
  end;
  for i := 0 to High(ValueNames) do
  begin
    if PValueNamesN >= Length(PValueNames) then
      SetLength(PValueNames, 16 + Length(PValueNames) * 2);
    PValueNames[PValueNamesN].Name := ValueNames[i].Name;
    PValueNames[PValueNamesN].Typ := FreezeTerm(ValueNames[i].Typ);
    Inc(PValueNamesN);
  end;
  for i := 0 to High(DefWords) do
  begin
    if PDefWordsN >= Length(PDefWords) then
      SetLength(PDefWords, 16 + Length(PDefWords) * 2);
    PDefWords[PDefWordsN].Name := DefWords[i].Name;
    PDefWords[PDefWordsN].Consume := FreezeEffect(DefWords[i].Consume);
    PDefWords[PDefWordsN].Created := FreezeEffect(DefWords[i].Created);
    Inc(PDefWordsN);
  end;

  (* Fold the type table back in. A method already carried over from the
     persistent table keeps its frozen pointer (pointer-equal to the previous
     entry); a method this unit added or overwrote in place holds a per-run
     effect and is frozen now. Only per-run terms are ever frozen, never an
     already-frozen template term (re-freezing one would misread the per-run
     bindings its ids collide with). Types are few, so the table is sized exactly
     rather than doubled. *)
  oldTypeN := PTypeTableN;
  if Length(TypeTable) > Length(PTypeTable) then
    SetLength(PTypeTable, Length(TypeTable));
  for i := 0 to High(TypeTable) do
  begin
    if i < oldTypeN then
    begin
      prevMethods := PTypeTable[i].Methods;
      prevN := Length(prevMethods);
    end
    else
    begin
      prevMethods := nil;
      prevN := 0;
    end;
    PTypeTable[i].Name := TypeTable[i].Name;
    PTypeTable[i].Parent := TypeTable[i].Parent;
    PTypeTable[i].Sealed := TypeTable[i].Sealed;
    PTypeTable[i].Params := Copy(TypeTable[i].Params, 0, Length(TypeTable[i].Params));
    SetLength(PTypeTable[i].Methods, Length(TypeTable[i].Methods));
    for j := 0 to High(TypeTable[i].Methods) do
    begin
      PTypeTable[i].Methods[j].Sel := TypeTable[i].Methods[j].Sel;
      if (j < prevN) and (TypeTable[i].Methods[j].Eff = prevMethods[j].Eff) then
        PTypeTable[i].Methods[j].Eff := prevMethods[j].Eff
      else
        PTypeTable[i].Methods[j].Eff := FreezeEffect(TypeTable[i].Methods[j].Eff);
    end;
  end;
  PTypeTableN := Length(TypeTable);

  (* Carry the running top-level stack forward. *)
  if StagedRun <> nil then PAccStack := FreezeEffect(StagedRun);
  StagedRun := nil;
end;

procedure CaptureUnitBase;
begin
  BaseUserSigsN := PUserSigsN;
  BaseValueNamesN := PValueNamesN;
  BaseDefWordsN := PDefWordsN;
  (* The base type table shares its frozen (immutable) method arrays. *)
  BaseTypeTable := Copy(PTypeTable, 0, PTypeTableN);
  BaseAccStack := PAccStack;
  BaseTmplN := TmplArenaN;
  BaseTmplEffN := TmplEffArenaN;
end;

procedure ResetUnitContext;
var k: Integer;
begin
  (* Free the template terms frozen for user declarations past the base, then drop
     the persistent context back to the captured base. The arena capacity is kept;
     only the used counts shrink, so the base terms below the watermark survive. *)
  for k := BaseTmplN to TmplArenaN - 1 do Dispose(TmplArena[k]);
  TmplArenaN := BaseTmplN;
  for k := BaseTmplEffN to TmplEffArenaN - 1 do Dispose(TmplEffArena[k]);
  TmplEffArenaN := BaseTmplEffN;
  PUserSigsN := BaseUserSigsN;
  PValueNamesN := BaseValueNamesN;
  PDefWordsN := BaseDefWordsN;
  SetLength(PTypeTable, Length(BaseTypeTable));
  for k := 0 to High(BaseTypeTable) do PTypeTable[k] := BaseTypeTable[k];
  PTypeTableN := Length(BaseTypeTable);
  PAccStack := BaseAccStack;
  StagedRun := nil;
end;

end.
