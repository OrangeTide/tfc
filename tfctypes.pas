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
  TTermKind = (tkBase, tkElemVar, tkQuot);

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

function FreshElem: PTerm;
begin
  Result := NewTerm;
  Result^.Kind := tkElemVar;
  Result^.VarId := Length(ElemBind);
  SetLength(ElemBind, Length(ElemBind) + 1);
  ElemBind[High(ElemBind)] := nil;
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
begin
  t := Resolve(t);
  case t^.Kind of
    tkBase: Result := False;
    tkElemVar: Result := (t^.VarId = v);
    tkQuot: Result := OccursElemStack(v, t^.QEff^.Inp) or
                      OccursElemStack(v, t^.QEff^.Outp);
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
begin
  t := Resolve(t);
  if t^.Kind = tkQuot then
    Result := OccursRowStack(r, t^.QEff^.Inp) or OccursRowStack(r, t^.QEff^.Outp)
  else
    Result := False;
end;

(* --- unification --- *)

var
  UnifyErr: AnsiString;

function TermStr(t: PTerm): AnsiString; forward;

function UnifyTerm(a, b: PTerm): Boolean; forward;
function UnifyStack(const a, b: TStackType): Boolean; forward;

function UnifyEffect(a, b: PEffect): Boolean;
begin
  Result := UnifyStack(a^.Inp, b^.Inp) and UnifyStack(a^.Outp, b^.Outp);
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
    Exit(UnifyEffect(a^.QEff, b^.QEff));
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

function UnifyStack(const a, b: TStackType): Boolean;
var
  sa, sb: TStackType;
  ma, mb, k, i: Integer;
  extra: array of PTerm;
begin
  sa := NormStack(a);
  sb := NormStack(b);
  ma := Length(sa.Elems);
  mb := Length(sb.Elems);
  k := ma; if mb < k then k := mb;
  (* pair the top k elements *)
  for i := 1 to k do
    if not UnifyTerm(sa.Elems[ma - i], sb.Elems[mb - i]) then Exit(False);
  if ma = mb then
  begin
    if sa.Row = sb.Row then Exit(True);
    Result := BindRow(sa.Row, [], sb.Row);
  end
  else if ma > mb then
  begin
    (* sa has (ma-mb) extra elements at the bottom; sb's row absorbs them *)
    SetLength(extra, ma - mb);
    for i := 0 to (ma - mb) - 1 do extra[i] := sa.Elems[i];
    Result := BindRow(sb.Row, extra, sa.Row);
  end
  else
  begin
    SetLength(extra, mb - ma);
    for i := 0 to (mb - ma) - 1 do extra[i] := sb.Elems[i];
    Result := BindRow(sa.Row, extra, sb.Row);
  end;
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
begin
  case t^.Kind of
    tkBase: Result := MkBase(t^.Base);
    tkElemVar: Result := MapElem(t^.VarId);
    tkQuot: Result := MkQuot(InstEffect(t^.QEff));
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
  TmplElemN, TmplRowN: Integer;

function TNewTerm: PTerm;
begin
  New(Result);
  SetLength(TmplArena, Length(TmplArena) + 1);
  TmplArena[High(TmplArena)] := Result;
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

function TEff(const inp, outp: TStackType): PEffect;
begin
  New(Result);
  SetLength(TmplEffArena, Length(TmplEffArena) + 1);
  TmplEffArena[High(TmplEffArena)] := Result;
  Result^.Inp := inp; Result^.Outp := outp;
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

  (* Arithmetic and comparison are monomorphic over Int here; overloading and
     Real are step 5. Comparisons produce Bool. *)
  AddSig('+',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('-',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('*',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('/',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('MOD',TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btInt)])));
  AddSig('=',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btBool)])));
  AddSig('<',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btBool)])));
  AddSig('>',  TEff(Stk(R, [TBase(btInt), TBase(btInt)]), Stk(R, [TBase(btBool)])));

  TmplRowN := 1;
  TemplatesBuilt := True;
end;

function LookupSig(const name: ShortString): PEffect;
var i: Integer; up: ShortString;
begin
  up := UpperCase(name);
  for i := 0 to High(Sigs) do
    if Sigs[i].Name = up then Exit(Sigs[i].Eff);
  Result := nil;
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
begin
  t := Resolve(t);
  case t^.Kind of
    tkBase: Result := BaseStr(t^.Base);
    tkElemVar: Result := ElemName(t^.VarId);
    tkQuot: Result := '( ' + StackStr(t^.QEff^.Inp) + '-- ' + StackStr(t^.QEff^.Outp) + ')';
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

procedure SplitTokens(const Src: AnsiString; out toks: array of ShortString;
  out n: Integer);
var i: Integer; cur: ShortString;
begin
  n := 0; cur := '';
  for i := 1 to Length(Src) do
  begin
    if Src[i] in [' ', #9, #10, #13] then
    begin
      if cur <> '' then begin if n <= High(toks) then begin toks[n] := cur; Inc(n); end; cur := ''; end;
    end
    else
      cur := cur + Src[i];
  end;
  if (cur <> '') and (n <= High(toks)) then begin toks[n] := cur; Inc(n); end;
end;

function CheckProgram(const Src: AnsiString; out EffStr: AnsiString;
  out ErrMsg: AnsiString): Boolean;
var
  toks: array[0..1023] of ShortString;
  n, i, R: Integer;
  run: PEffect;
  sig, inst: PEffect;
begin
  ResetTypes;
  BuildTemplates;
  EffStr := ''; ErrMsg := ''; UnifyErr := '';
  SplitTokens(Src, toks, n);

  (* running effect starts as identity ( R -- R ) *)
  R := FreshRow;
  run := NewEffect(Stk(R, []), Stk(R, []));

  for i := 0 to n - 1 do
  begin
    if IsIntLiteral(toks[i]) then
      inst := IntLiteralSig
    else
    begin
      sig := LookupSig(toks[i]);
      if sig = nil then
      begin
        ErrMsg := 'unknown word at token ' + IntToStr(i + 1) + ': ' + toks[i];
        Exit(False);
      end;
      inst := Instantiate(sig);
    end;
    if not UnifyStack(run^.Outp, inst^.Inp) then
    begin
      ErrMsg := 'type error at token ' + IntToStr(i + 1) + ' (' + toks[i] + '): ' + UnifyErr;
      Exit(False);
    end;
    run^.Outp := inst^.Outp;
  end;

  EffStr := EffectStr(run);
  Result := True;
end;

end.
