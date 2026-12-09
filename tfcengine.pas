unit tfcengine;

(* The Forth engine: dictionary, dual stacks, byte heap, object store, prelude,
   metacompiler, and the line interpreter. It is a reusable unit so a larger
   Pascal program (an editor, a game, a server) can embed the interpreter; the
   command-line front end in tfc.pas is one such host. The engine writes to the
   standard Output and reads from the standard Input, which a host can reassign
   to redirect or capture I/O. It raises exceptions rather than calling Halt, so
   a host stays in control of its own lifecycle. *)

{$IFDEF FPC}
  {$MODE OBJFPC}
{$ENDIF}

{$H-} (* Ensure shortstring standard compatibility *)

interface

type
  (* Outcome of evaluating one line: clean, a recoverable error, or an unknown
     word (a typo), which aborts a script run. *)
  TRunResult = (rrOk, rrError, rrUnknownWord);

(* Build the dictionary, heap, metacompiler, prelude, and any baked-in user
   library. Call once before evaluating anything. Raises on a fatal prelude or
   baked-library error so the host can decide what to do. *)
procedure InitEngine;

(* Evaluate one line of Forth, reporting and recovering from any error. The
   embedding entry point: an error is reported and contained, never fatal. *)
function RunProtected(const Code: String): TRunResult;

(* Evaluate a source string that may span several lines, protected: each line is
   run in order (so a colon definition may continue across lines), and the first
   line that errors stops the run and returns its result, rrOk when all succeed.
   Lines over 255 characters are truncated, as in the prelude. *)
function Eval(const Source: AnsiString): TRunResult;

(* Load a block of source (for example a library) line by line, raising on the
   first error with the line number, after resetting the engine to a clean
   top-level state so a caught failure leaves it usable. Use Eval instead when
   you want contained, non-raising evaluation. *)
procedure LoadSource(const Source: AnsiString);

(* Read and evaluate lines from a text stream until BYE or end of input.
   ShowPrompt drives the interactive prompt. Returns False if a script run was
   aborted by an unknown word. *)
function RunScriptStream(var F: Text; ShowPrompt: Boolean): Boolean;

(* Run a file as a script, with the same per-line behavior as a piped stream.
   Returns False if an unknown word aborted the run; raises on open failure. *)
function RunScriptFile(const FileName: String): Boolean;

(* Return the engine to its pristine post-InitEngine state: clear the stacks and
   compile state, reset the heap, object store, number base, and metacompiler,
   and drop every user definition (words, vocabularies, variables, object types)
   so a long-running host can start a fresh session. The built-in and prelude
   vocabulary and any baked-in library remain. A small bounded amount of memory
   from the dropped definitions is not individually reclaimed (see the notes on
   FreeWord); the base engine is reclaimed by the OS at process exit. *)
procedure ResetEngine;

(* Tear the engine down when a host is finished with it. Equivalent to
   ResetEngine: user state is released and the base engine stays ready for
   reuse without another InitEngine. *)
procedure ShutdownEngine;

(* Save the user delta (every definition added since InitEngine, plus the byte
   heap they use) to a binary image file, and restore it. LoadImage first resets
   the engine, then rebuilds the saved definitions on top of the pristine base,
   so an image loads into a freshly booted engine of the same build. The image
   is build-locked by a fingerprint of the base dictionary; a mismatched or
   corrupt file is rejected. SaveImage covers colon definitions, CONSTANT,
   VALUE, DEFER, VARIABLE, BUFFER:, and plain CREATE data; it raises (writing
   no file) on a construct it cannot yet serialize faithfully, rather than
   producing a corrupt image. Not yet covered and refused at save time:
   quotations and execution-token literals, CREATE ... DOES>, the object system,
   and user vocabularies. *)
procedure SaveImage(const FileName: String);
procedure LoadImage(const FileName: String);

type
  (* A host assigns this to capture everything the engine prints. It receives
     each chunk of output text as the engine emits it. When nil (the default),
     engine output goes to standard output. Input is not hooked: an embedder
     supplies input by calling RunProtected per line, or RunScriptStream with
     its own text stream. *)
  TTfcOutputHook = procedure(const Chunk: AnsiString);

  (* A host assigns this to supply interactive input: the REPL loop (when run
     with prompts) and the block editors call it for each line. It returns False
     to signal end of input, which ends the loop cleanly. When nil (the
     default), interactive input is read from standard input. File reading
     (INCLUDE, loading a block file) always uses the file, never this hook. *)
  TTfcInputHook = function(out Line: AnsiString): Boolean;

  (* The kind of a value on the data stack, so a host can inspect the top before
     choosing which Pop to call. tvkNone means the stack is empty. The members
     mirror the engine's internal value types. *)
  TTfcValueKind = (tvkNone, tvkInteger, tvkDouble, tvkReal, tvkString,
                   tvkCodeAddr, tvkDataAddr, tvkObject);

var
  TfcOnOutput: TTfcOutputHook = nil;
  TfcOnInput: TTfcInputHook = nil;

(* Run one word by name, as if it had been typed at the interpreter, driving the
   engine so words that redirect execution (EXECUTE, CATCH) behave normally.
   Returns False if no such word exists, running nothing. A runtime error raises
   (division by zero, stack underflow, an explicit THROW with no CATCH), so a
   host wraps the call or uses RunProtected for contained errors. *)
function ExecuteWord(const Name: String): Boolean;

(* Data-stack exchange for a host. The Push calls add a value to the top; the
   Pop calls remove and return it, raising on an empty stack. TfcPopInt takes an
   integer or a double-cell integer (narrowing the latter); TfcPopReal takes any
   numeric cell and converts; TfcPopString returns the display form of whatever
   is on top. *)
procedure TfcPushInt(n: Integer);
procedure TfcPushReal(x: Real);
procedure TfcPushString(const s: String);
function TfcPopInt: Integer;
function TfcPopReal: Real;
function TfcPopString: String;

(* Depth of the data stack, the kind of its top value (tvkNone when empty), and
   a way to discard everything on it (freeing any strings). *)
function TfcStackDepth: Integer;
function TfcTopKind: TTfcValueKind;
procedure TfcClearStack;

implementation

uses
  SysUtils, Math, tfctypes;

var
  (* Engine console output device, forwarded to TfcOnOutput or standard output.
     Declared here so every output site in the unit can reach it; its handler
     functions and setup are defined with InitEngine below. *)
  EngineOut: Text;

(* Fetch one line of interactive input: the TfcOnInput hook when a host set one
   (returning False to end input), otherwise standard input (returning False at
   end of file). File reads use their own handle and never come here. *)
function EngineReadLn(out Line: String): Boolean;
var
  A: AnsiString;
begin
  if Assigned(TfcOnInput) then
  begin
    A := '';
    Result := TfcOnInput(A);
    if Result then Line := A else Line := '';
  end
  else if Eof(Input) then
  begin
    Line := '';
    Result := False;
  end
  else
  begin
    ReadLn(Input, Line);
    Result := True;
  end;
end;

type
  TForthType = (ftInteger, ftDouble, ftReal, ftString, ftCodeAddr, ftDataAddr, ftObject, ftVector);
  TNumOp = (noAdd, noSub, noMul, noDiv, noMod);
  PShortString = ^ShortString;

  (* Typed variant record for stack elements *)
  TForthValue = record
    case VType: TForthType of
      ftInteger:  (IntVal: Integer);
      ftDouble:   (DIntVal: Int64);    (* double-cell integer *)
      ftReal:     (RealVal: Real);
      ftString:   (StrPtr: PShortString);
      ftCodeAddr: (CodeAddr: Pointer);
      ftDataAddr: (DataAddr: Integer);
      ftObject:   (ObjType: Integer; ObjIndex: Integer);  (* handle: type id + base slot *)
      ftVector:   (VecIndex: Integer);  (* handle into VecStore; element type erased *)
  end;
  PForthValue = ^TForthValue;

  PWord = ^TWord;
  PPWord = ^PWord;
  TWordProc = procedure;

  (* Linked list dictionary structure *)
  TWord = record
    Name: ShortString;
    Prev: PWord;
    Code: TWordProc;
    Param: Pointer;       (* Pointer to compiled array of PWord (for colon words) *)
    IsImmediate: Boolean;
    IsTargetMacro: Boolean; (* runs during target compilation to emit target code *)
    BodyLen: Integer;     (* cells in the colon/quotation body at Param, 0 otherwise;
                             the body is self-describing for the image serializer *)
  end;

  PWordList = ^TWordList;
  TWordList = record
    Head: PWord;
    Name: ShortString;
  end;

const
  MAX_STACK = 1024;
  HEAP_SIZE = 65536;
  MAX_COMPILE_BUF = 1024;
  MAX_ORDER = 16;
  MAX_EDITOR_LINES = 256;
  CATCH_MARKER = $43415443; (* Magic Marker 'CATC' *)
  NUMERIC_TYPES = [ftInteger, ftDouble, ftReal];
  (* The free-list allocator (ALLOC/FREE) owns the upper half of the heap.
     The bump allocator (HERE/ALLOT/VARIABLE/BUFFER:) owns the lower half. *)
  GC_BASE = HEAP_SIZE div 2;
  (* Classic 64x16 Forth screen block. *)
  BLOCK_COLS = 64;
  BLOCK_ROWS = 16;
  BLOCK_SIZE = BLOCK_COLS * BLOCK_ROWS; (* 1024 bytes per block *)

  (* Metacompiler: target image size, target VM stack depths, and the
     token-threaded opcode set emitted into the target image. *)
  TARGET_SIZE = 65536;
  TARGET_STACK = 256;
  TARGET_LOOPS = 64;
  TARGET_MAX_STEPS = 10000000;
  TARGET_MAGIC = $54434654;  (* 'TFCT' image signature *)
  TARGET_VERSION = 1;
  TC_MAX = 64;  (* max nesting of target control structures when effect-checking *)
  OBJ_STORE_SIZE = 65536;  (* value cells in the object store *)

  TOP_EXIT    = 0;   (* return from word *)
  TOP_CALL    = 1;   (* +addr: call target colon word *)
  TOP_LIT     = 2;   (* +value: push literal *)
  TOP_ZBRANCH = 3;   (* +addr: pop, branch if zero *)
  TOP_BRANCH  = 4;   (* +addr: branch *)
  TOP_DUP     = 10;
  TOP_DROP    = 11;
  TOP_SWAP    = 12;
  TOP_OVER    = 13;
  TOP_ROT     = 14;  (* ( a b c -- b c a ) *)
  TOP_NIP     = 15;  (* ( a b -- b ) *)
  TOP_TUCK    = 16;  (* ( a b -- b a b ) *)
  TOP_2DUP    = 17;  (* ( a b -- a b a b ) *)
  TOP_ADD     = 20;
  TOP_SUB     = 21;
  TOP_MUL     = 22;
  TOP_DIV     = 23;
  TOP_MOD     = 24;
  TOP_NEGATE  = 25;
  TOP_1PLUS   = 26;
  TOP_1MINUS  = 27;
  TOP_EQ      = 30;
  TOP_LT      = 31;
  TOP_GT      = 32;
  TOP_AND     = 33;
  TOP_OR      = 34;
  TOP_XOR     = 35;
  TOP_DOT     = 40;  (* print top of target stack *)
  TOP_CR      = 41;
  TOP_EMIT    = 42;  (* ( n -- ) print one character *)
  TOP_PRINTSTR = 43; (* +len +bytes: print an inline string literal *)
  TOP_DO      = 50;  (* ( limit index -- ) start counted loop *)
  TOP_LOOP    = 51;  (* +addr: step index, branch back while index < limit *)
  TOP_I       = 52;  (* push current loop index *)
  TOP_J       = 53;  (* push next-outer loop index *)
  TOP_FETCH   = 60;  (* ( addr -- n )  read a target image cell *)
  TOP_STORE   = 61;  (* ( n addr -- )  write a target image cell *)

type
  (* Line buffer used by the built-in text editor. *)
  TEditorBuffer = record
    Lines: array[1..MAX_EDITOR_LINES] of ShortString;
    LineCount: Integer;
  end;

  (* Record of a named heap allocation (VARIABLE / BUFFER:). *)
  PHeapSymbol = ^THeapSymbol;
  THeapSymbol = record
    Name: ShortString;
    Addr: Integer;         (* starting byte offset in Heap *)
    Size: Integer;         (* size allocated in bytes *)
    ElemType: TForthType;  (* element type stored *)
    Prev: PHeapSymbol;     (* linked list chain *)
  end;

  (* In-memory image of one 64x16 Forth screen block. *)
  TBlockData = array[0..BLOCK_SIZE - 1] of Char;

  (* One entry of the target opcode table: mnemonic, opcode, and whether it is
     also exposed as a target dictionary word. *)
  TPrimDef = record
    Mnem: ShortString;
    Opcode: Integer;
    IsWord: Boolean;
    MinIn: Integer;   (* minimum stack depth the word consumes *)
    Delta: Integer;   (* net change in stack depth *)
  end;

  (* A word in the target (cross-compiled) dictionary. *)
  PTargetWord = ^TTargetWord;
  TTargetWord = record
    Name: ShortString;
    IsPrimitive: Boolean;  (* True: compiles to Opcode; False: a colon word at Addr *)
    Opcode: Integer;
    Addr: Integer;         (* target image offset of the word's code *)
    MinIn: Integer;        (* stack-effect inputs (minimum depth consumed) *)
    Delta: Integer;        (* stack-effect net change in depth *)
    EffKnown: Boolean;     (* True once the effect is declared or inferred *)
    Prev: PTargetWord;
  end;

  (* Block header for the free-list allocator. *)
  PBlockHeader = ^TBlockHeader;
  TBlockHeader = record
    Size: Integer;     (* payload size in bytes, excluding header *)
    IsFree: Integer;   (* 1 = free, 0 = allocated *)
  end;

  (* Object system (v1 dynamic): type descriptors, a selector registry that maps
     a method name to a per-type implementation, and a value-cell object store.
     This is the runtime substrate the v2 spec builds its static checker over. *)
  TObjTypeDesc = record
    TName: ShortString;
    Parent: Integer;      (* type id of the single parent, or -1 *)
    SlotCount: Integer;   (* value cells per instance *)
    Sealed: Boolean;
  end;

  TMethodEntry = record
    TypeId: Integer;
    Impl: PWord;          (* field accessor primitive, or a colon method body *)
  end;

  TSelector = record
    SName: ShortString;          (* the dispatching word's name, e.g. .AREA *)
    Entries: array of TMethodEntry;
  end;

  (* A reclaimed run of object-store cells, reusable by a same-size allocation. *)
  TObjFreeBlock = record
    Base: Integer;
    Size: Integer;
  end;

  (* Liveness record for the object-store block that starts at a given cell.
     Gen is a generation counter bumped on every FREE and stamped into the high
     bits of an object handle; comparing it catches a handle to a block that has
     since been freed or reused (use-after-free), which a plain liveness flag
     cannot once the block is handed to a new object. *)
  TObjSlotInfo = record
    Live: Boolean;
    Size: Integer;      (* cells in the live block, for bounds checking *)
    Tid: Integer;       (* type id of the live block *)
    Gen: LongWord;      (* generation of the block at this base *)
  end;

const
  HEADER_SIZE = SizeOf(TBlockHeader);

  (* The one place target opcodes are named.  Drives both the target
     dictionary (IsWord entries become primitives) and the disassembler. *)
  (* MinIn/Delta drive the compile-time stack-effect checker.  They are
     meaningful only for IsWord primitives; the structural opcodes (CALL, LIT,
     branches, DO/LOOP, ." ) carry 0/0 and are handled directly by the target
     compiler, which knows their effect at each emit site. *)
  TARGET_PRIMS: array[0..36] of TPrimDef = (
    (Mnem: 'EXIT';    Opcode: TOP_EXIT;    IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'CALL';    Opcode: TOP_CALL;    IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'LIT';     Opcode: TOP_LIT;     IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'ZBRANCH'; Opcode: TOP_ZBRANCH; IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'BRANCH';  Opcode: TOP_BRANCH;  IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'DUP';     Opcode: TOP_DUP;     IsWord: True;  MinIn: 1; Delta:  1),
    (Mnem: 'DROP';    Opcode: TOP_DROP;    IsWord: True;  MinIn: 1; Delta: -1),
    (Mnem: 'SWAP';    Opcode: TOP_SWAP;    IsWord: True;  MinIn: 2; Delta:  0),
    (Mnem: 'OVER';    Opcode: TOP_OVER;    IsWord: True;  MinIn: 2; Delta:  1),
    (Mnem: 'ROT';     Opcode: TOP_ROT;     IsWord: True;  MinIn: 3; Delta:  0),
    (Mnem: 'NIP';     Opcode: TOP_NIP;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: 'TUCK';    Opcode: TOP_TUCK;    IsWord: True;  MinIn: 2; Delta:  1),
    (Mnem: '2DUP';    Opcode: TOP_2DUP;    IsWord: True;  MinIn: 2; Delta:  2),
    (Mnem: '+';       Opcode: TOP_ADD;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: '-';       Opcode: TOP_SUB;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: '*';       Opcode: TOP_MUL;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: '/';       Opcode: TOP_DIV;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: 'MOD';     Opcode: TOP_MOD;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: 'NEGATE';  Opcode: TOP_NEGATE;  IsWord: True;  MinIn: 1; Delta:  0),
    (Mnem: '1+';      Opcode: TOP_1PLUS;   IsWord: True;  MinIn: 1; Delta:  0),
    (Mnem: '1-';      Opcode: TOP_1MINUS;  IsWord: True;  MinIn: 1; Delta:  0),
    (Mnem: '=';       Opcode: TOP_EQ;      IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: '<';       Opcode: TOP_LT;      IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: '>';       Opcode: TOP_GT;      IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: 'AND';     Opcode: TOP_AND;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: 'OR';      Opcode: TOP_OR;      IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: 'XOR';     Opcode: TOP_XOR;     IsWord: True;  MinIn: 2; Delta: -1),
    (Mnem: '.';       Opcode: TOP_DOT;     IsWord: True;  MinIn: 1; Delta: -1),
    (Mnem: 'CR';      Opcode: TOP_CR;      IsWord: True;  MinIn: 0; Delta:  0),
    (Mnem: 'EMIT';    Opcode: TOP_EMIT;    IsWord: True;  MinIn: 1; Delta: -1),
    (Mnem: '."';      Opcode: TOP_PRINTSTR; IsWord: False; MinIn: 0; Delta: 0),
    (Mnem: '@';       Opcode: TOP_FETCH;   IsWord: True;  MinIn: 1; Delta:  0),
    (Mnem: '!';       Opcode: TOP_STORE;   IsWord: True;  MinIn: 2; Delta: -2),
    (Mnem: 'DO';      Opcode: TOP_DO;      IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'LOOP';    Opcode: TOP_LOOP;    IsWord: False; MinIn: 0; Delta:  0),
    (Mnem: 'I';       Opcode: TOP_I;       IsWord: True;  MinIn: 0; Delta:  1),
    (Mnem: 'J';       Opcode: TOP_J;       IsWord: True;  MinIn: 0; Delta:  1)
  );

var
  (* Dual Stacks *)
  DStack: array[1..MAX_STACK] of TForthValue;
  DSP: Integer = 0;

  RStack: array[1..MAX_STACK] of TForthValue;
  RSP: Integer = 0;

  (* Loop-control stack: the index and limit of each active DO/LOOP, innermost on
     top. Kept separate from the return stack so a user >R inside a loop body
     cannot alias the index: I/J read here, not from RStack. Entries are plain
     integers, so they need no cloning or freeing. *)
  LoopStack: array[0..MAX_STACK - 1] of record Idx, Lim: Integer; end;
  LoopSP: Integer = 0;

  (* Locals frames: named arguments bound on word entry.  LocalsStack holds the
     values; LocalBase is the base of the current frame; LBaseStack saves the
     caller's base so recursion and nested calls each get their own frame. *)
  LocalsStack: array[0..MAX_STACK - 1] of TForthValue;
  LSP: Integer = 0;
  LocalBase: Integer = 0;
  LBaseStack: array[0..MAX_STACK - 1] of Integer;
  LBSP: Integer = 0;

  (* Direct Threading Registers *)
  IP: PPWord = nil;
  W: PWord = nil;
  EngineRunning: Boolean = False;

  (* Dictionary & Vocabularies *)
  ForthWordList: PWordList = nil;
  CurrentWordList: PWordList = nil;
  SearchOrder: array[1..MAX_ORDER] of PWordList;
  SearchOrderCount: Integer = 0;

  (* Heap Memory *)
  Heap: array[0..HEAP_SIZE - 1] of Byte;
  HeapPtr: Integer = 0;

  (* Heap address of the BASE variable (the number radix). Set at startup; -1
     until then, which reads as decimal. *)
  BaseVarAddr: Integer = -1;

  (* Text editor line buffer *)
  EdBuffer: TEditorBuffer;

  (* Chain of named heap allocations, most recent first *)
  HeapSymbols: PHeapSymbol = nil;

  (* Running size of the record currently being described by STRUCT/FIELD. *)
  StructOffset: Integer = 0;

  (* Object system state. *)
  ObjStore: array[0..OBJ_STORE_SIZE - 1] of TForthValue;  (* value-cell heap *)
  ObjSlots: array[0..OBJ_STORE_SIZE - 1] of TObjSlotInfo;  (* per-base liveness *)
  ObjStorePtr: Integer = 0;
  ObjFreeList: array of TObjFreeBlock;  (* reclaimed blocks, reused by size *)
  ObjTypes: array of TObjTypeDesc;    (* type id = index *)
  Selectors: array of TSelector;      (* method-name registry *)
  CurObjType: Integer = -1;           (* type being defined by OBJECT..END-OBJECT *)
  CompilingMethod: Boolean = False;   (* a `;` closes a method, not a word *)
  CompMethodType: Integer = -1;
  CompMethodSel: ShortString = '';

  (* Generic vectors (the Vector a container). Each is a growable array of value
     cells; a vector value on the stack is an index into VecStore. The element
     type is tracked by the checker and erased here, so the cells hold any value.
     Items over-allocates and Len is the logical length, so a run of VEC-PUSH
     stays amortized O(1). Like objects, vectors are handles into a store that is
     dropped wholesale on a full engine reset rather than freed one at a time. *)
  VecStore: array of record Items: array of TForthValue; Len: Integer; end;

  (* Pictured numeric output hold buffer, built right to left by # / #S / HOLD /
     SIGN between <# and #>. *)
  PicBuf: ShortString = '';

  (* Current screen block editor state *)
  CurrentBlockData: TBlockData;
  CurrentBlockNum: Integer = 1;
  BlockFileName: ShortString = 'FORTH.BLK';

  (* Metacompiler target image and dictionary *)
  TargetHeap: array[0..TARGET_SIZE - 1] of Byte;
  TargetHeapPtr: Integer = 0;
  TargetDict: PTargetWord = nil;
  TargetCompiling: Boolean = False;
  TargetDefName: ShortString = '';

  (* Compile-time stack-effect checker for target words.  Active only while
     compiling a word that declared an effect with a ( in -- out ) comment;
     undeclared words compile unchecked, so existing target code is unaffected.
     TCDepth tracks the modelled stack depth as opcodes are emitted; the
     control-flow builders snapshot it in TCStack to verify that both arms of a
     branch and each loop iteration leave the depth balanced. *)
  TCActive: Boolean = False;
  TCDepth: Integer = 0;       (* current modelled stack depth *)
  TCNOut: Integer = 0;        (* declared outputs to verify at T; *)
  TCStack: array[0..TC_MAX - 1] of record
    Entry: Integer;           (* depth on entry to the construct *)
    ThenEnd: Integer;         (* then-arm end depth, for TIF/TELSE/TTHEN *)
    HasElse: Boolean;
  end;
  TCSP: Integer = 0;

  (* Compiler State *)
  State: Integer = 0; (* 0 = Interpret, 1 = Compile *)
  CompileBuffer: array[0..MAX_COMPILE_BUF - 1] of PWord;
  CompilePtr: Integer = 0;
  CompilingWordName: ShortString = '';

  (* v2 static type gate. When enabled, user input is buffered a logical unit at
     a time (a whole colon/method/object definition or one top-level phrase) and
     run through the tfctypes checker before the engine compiles or executes it.
     A type error rejects the unit. V2Accepted holds all source accepted so far
     (the checker re-derives context from it each time); V2Pending is the unit
     being accumulated across lines. The prelude and libraries bypass the gate. *)
  V2GateEnabled: Boolean = False;
  V2Accepted: AnsiString = '';
  V2Pending: AnsiString = '';
  (* The accepted-source context right after boot: the baked library, if any,
     which loads through the gate so its words are checkable. ResetEngine
     restores V2Accepted to this, since the baked library is part of the base. *)
  V2BaseAccepted: AnsiString = '';

  (* Branch and loop target cells hold a buffer index while compiling.
     At ; each listed cell is relocated to point into the final code array. *)
  BranchFixups: array[0..MAX_COMPILE_BUF - 1] of Integer;
  BranchFixupCount: Integer = 0;

  (* Parse area: the tokens of the line currently being processed.
     Parsing words such as ' and VOCABULARY consume the next token from
     here through NextRawToken. *)
  ParseTokens: array of ShortString;
  ParseCount: Integer = 0;
  ParseIndex: Integer = 0;

  (* Internal Primitives *)
  pLit: PWord = nil;
  pStoreToValue: PWord = nil;   (* compiled by TO: store TOS into a VALUE's cell *)
  pBranch: PWord = nil;
  p0Branch: PWord = nil;
  pDo: PWord = nil;
  pLoop: PWord = nil;
  pExit: PWord = nil;
  pCatchSuccess: PWord = nil;
  pRunImm: PWord = nil;    (* POSTPONE of an immediate word: run its semantics *)
  pCompWord: PWord = nil;  (* POSTPONE of a plain word: compile a call to it *)
  pEnterLocals: PWord = nil; (* bind N data-stack items into a new locals frame *)
  pExitLocals: PWord = nil;  (* discard the current locals frame *)
  pPushLocal: PWord = nil;   (* push the value of local #i *)

  (* Baseline captured at the end of InitEngine: the pristine dictionary head,
     the heap and target high-water marks, and the lengths of the growable
     registries. ResetEngine rewinds to these to drop everything a user defined
     afterward, and the image serializer uses them to find the user delta. *)
  BaseForthHead: PWord = nil;
  BaseHeapPtr: Integer = 0;
  BaseHeapSymbols: PHeapSymbol = nil;
  BaseObjTypesLen: Integer = 0;
  BaseSelectorsLen: Integer = 0;
  BaseTargetHead: PTargetWord = nil;
  BaseTargetHeapPtr: Integer = 0;

  (* Names of the locals declared in the word currently being compiled. *)
  CompLocalNames: array[0..63] of ShortString;
  CompLocalCount: Integer = 0;
  UsesLocals: Boolean = False;

  (* The word currently being compiled, created early only if RECURSE needs a
     reference to it, then reused and linked at `;`.  Not in the dictionary
     while compiling, so a name in the body still resolves to any previous
     definition. *)
  pCurrentDef: PWord = nil;

  (* Quotations [: ... ;] compile an anonymous word inside the current buffer,
     then lift it out.  The save stack lets them nest. *)
  QStack: array[0..15] of record
    Start: Integer;        (* buffer index where the quotation body begins *)
    FixCount: Integer;     (* branch-fixup count to restore after lifting *)
    OuterState: Integer;   (* State to resume (0 interpret, 1 compile) *)
    SavedName: ShortString;(* CompilingWordName to restore *)
  end;
  QSP: Integer = 0;

(* --- Memory Management Helpers --- *)

procedure FreeValue(var v: TForthValue);
begin
  if (v.VType = ftString) and (v.StrPtr <> nil) then
  begin
    Dispose(v.StrPtr);
    v.StrPtr := nil;
  end;
end;

function CloneValue(const v: TForthValue): TForthValue;
begin
  Result := v;
  if (v.VType = ftString) and (v.StrPtr <> nil) then
  begin
    New(Result.StrPtr);
    Result.StrPtr^ := v.StrPtr^;
  end;
end;

function MakeInt(val: Integer): TForthValue;
begin
  Result.VType := ftInteger;
  Result.IntVal := val;
end;

(* Allocate a fresh empty vector and return a handle to it. *)
function MakeVector: TForthValue;
begin
  SetLength(VecStore, Length(VecStore) + 1);
  SetLength(VecStore[High(VecStore)].Items, 0);
  VecStore[High(VecStore)].Len := 0;
  Result.VType := ftVector;
  Result.VecIndex := High(VecStore);
end;

function MakeReal(val: Real): TForthValue;
begin
  Result.VType := ftReal;
  Result.RealVal := val;
end;

function MakeDouble(val: Int64): TForthValue;
begin
  Result.VType := ftDouble;
  Result.DIntVal := val;
end;

function MakeString(const s: ShortString): TForthValue;
begin
  Result.VType := ftString;
  New(Result.StrPtr);
  Result.StrPtr^ := s;
end;

function MakeCodeAddr(p: Pointer): TForthValue;
begin
  Result.VType := ftCodeAddr;
  Result.CodeAddr := p;
end;

function MakeDataAddr(addr: Integer): TForthValue;
begin
  Result.VType := ftDataAddr;
  Result.DataAddr := addr;
end;

function MakeObject(typeId, index: Integer): TForthValue;
begin
  Result.VType := ftObject;
  Result.ObjType := typeId;
  Result.ObjIndex := index;
end;

(* An object handle packs the base slot in the low 16 bits of ObjIndex and the
   block's generation in the high 16 bits. The object store is 65536 cells, so a
   base fits in 16 bits. *)
function EncodeObjIndex(base: Integer): Integer;
begin
  Result := Integer((LongWord(base) and $FFFF) or ((ObjSlots[base].Gen and $FFFF) shl 16));
end;

function DecodeObjBase(objIndex: Integer): Integer;
begin
  Result := Integer(LongWord(objIndex) and $FFFF);
end;

(* Validate an object handle before use and return its base slot. A handle whose
   block is no longer live, or whose generation no longer matches the block's,
   is a use-after-free (including a double free, and a stale handle to a slot
   that has since been handed to a new object); it is rejected rather than
   silently reading or corrupting unrelated state. op names the operation for
   the error message. *)
function ValidateObj(const v: TForthValue; const op: ShortString): Integer;
var
  base, genTag: Integer;
begin
  base := DecodeObjBase(v.ObjIndex);
  genTag := Integer((LongWord(v.ObjIndex) shr 16) and $FFFF);
  if (base < 0) or (base >= OBJ_STORE_SIZE) then
    raise Exception.Create(op + ': invalid object handle');
  if (v.ObjType < 0) or (v.ObjType > High(ObjTypes)) then
    raise Exception.Create(op + ': invalid object handle');
  if not ObjSlots[base].Live then
    raise Exception.Create(op + ': use after free (object already freed)');
  if Integer(ObjSlots[base].Gen and $FFFF) <> genTag then
    raise Exception.Create(op + ': use after free (stale object handle)');
  if ObjSlots[base].Tid <> v.ObjType then
    raise Exception.Create(op + ': object handle type mismatch');
  Result := base;
end;

(* --- Stack Operations --- *)

procedure PushD(v: TForthValue);
begin
  if DSP >= MAX_STACK then raise Exception.Create('Data Stack Overflow');
  Inc(DSP);
  DStack[DSP] := v;
end;

function PopD: TForthValue;
begin
  if DSP <= 0 then raise Exception.Create('Data Stack Underflow');
  Result := DStack[DSP];
  Dec(DSP);
end;

procedure PushR(v: TForthValue);
begin
  if RSP >= MAX_STACK then raise Exception.Create('Return Stack Overflow');
  Inc(RSP);
  RStack[RSP] := v;
end;

function PopR: TForthValue;
begin
  if RSP <= 0 then raise Exception.Create('Return Stack Underflow');
  Result := RStack[RSP];
  Dec(RSP);
end;

(* --- Wordlist & Search Order Helpers --- *)

function CreateWordList(const Name: ShortString): PWordList;
begin
  New(Result);
  Result^.Head := nil;
  Result^.Name := Name;
end;

function FindWord(Name: ShortString): PWord;
var
  i: Integer;
  curr: PWord;
begin
  Name := UpperCase(Name);
  for i := 1 to SearchOrderCount do
  begin
    if SearchOrder[i] <> nil then
    begin
      curr := SearchOrder[i]^.Head;
      while curr <> nil do
      begin
        if curr^.Name = Name then Exit(curr);
        curr := curr^.Prev;
      end;
    end;
  end;
  Result := nil;
end;

function AddWord(Name: ShortString; Code: TWordProc; IsImm: Boolean = False): PWord;
var
  w: PWord;
begin
  New(w);
  w^.Name := UpperCase(Name);
  w^.Code := Code;
  w^.Param := nil;
  w^.IsImmediate := IsImm;
  w^.IsTargetMacro := False;
  w^.BodyLen := 0;
  w^.Prev := CurrentWordList^.Head;
  CurrentWordList^.Head := w;
  Result := w;
end;

(* --- Parse Area --- *)

(* Return the next raw token from the line being processed, or '' when the
   line is exhausted.  Parsing words use this to read their argument. *)
function NextRawToken: ShortString;
begin
  if ParseIndex < ParseCount then
  begin
    Result := ParseTokens[ParseIndex];
    Inc(ParseIndex);
  end
  else
    Result := '';
end;

(* A filename argument: a string on the data stack if present, otherwise the
   next token on the line.  Used by SAVE-BUF/LOAD-BUF/BLOCK-FILE/SAVE-TARGET. *)
function FileNameArg: ShortString;
var
  v: TForthValue;
begin
  if (DSP > 0) and (DStack[DSP].VType = ftString) then
  begin
    v := PopD;
    if v.StrPtr <> nil then Result := v.StrPtr^ else Result := '';
    FreeValue(v);
  end
  else
    Result := NextRawToken;
end;

(* --- Direct Threading Engine --- *)

procedure ExecuteEngine;
var
  SavedIP: PPWord;
  SavedRunning: Boolean;
begin
  SavedIP := IP;
  SavedRunning := EngineRunning;
  EngineRunning := True;

  while EngineRunning and (IP <> nil) and (IP^ <> nil) do
  begin
    W := IP^;
    Inc(IP);
    W^.Code();
  end;

  EngineRunning := SavedRunning;
  IP := SavedIP;
end;

procedure OpDoCol;
begin
  PushR(MakeCodeAddr(IP));
  IP := PPWord(W^.Param);
end;

procedure OpExit;
var
  v: TForthValue;
begin
  if RSP > 0 then
  begin
    v := PopR;
    IP := PPWord(v.CodeAddr);
  end
  else
  begin
    IP := nil;
    EngineRunning := False;
  end;
end;

procedure OpLit;
var
  ValPtr: PForthValue;
begin
  ValPtr := PForthValue(IP^);
  Inc(IP);
  PushD(CloneValue(ValPtr^));
end;

procedure OpBranch;
begin
  IP := PPWord(IP^);
end;

procedure Op0Branch;
var
  v: TForthValue;
  Target: PPWord;
  IsFalse: Boolean;
begin
  Target := PPWord(IP^);
  Inc(IP);
  v := PopD;
  IsFalse := False;
  case v.VType of
    ftInteger: IsFalse := (v.IntVal = 0);
    ftDouble:  IsFalse := (v.DIntVal = 0);
    ftReal:    IsFalse := (v.RealVal = 0.0);
    ftString:  IsFalse := (v.StrPtr = nil) or (v.StrPtr^ = '');
    ftCodeAddr:IsFalse := (v.CodeAddr = nil);
    ftDataAddr:IsFalse := (v.DataAddr = 0);
  end;
  FreeValue(v);

  if IsFalse then
    IP := Target;
end;

(* --- Runtime Loop Control --- *)

procedure OpDo;
var
  StartVal, LimitVal: TForthValue;
begin
  StartVal := PopD;
  LimitVal := PopD;
  if LoopSP >= MAX_STACK then raise Exception.Create('Loop Stack Overflow');
  LoopStack[LoopSP].Idx := StartVal.IntVal;
  LoopStack[LoopSP].Lim := LimitVal.IntVal;
  Inc(LoopSP);
end;

procedure OpLoop;
var
  Target: PPWord;
begin
  Target := PPWord(IP^);
  Inc(LoopStack[LoopSP - 1].Idx);

  if LoopStack[LoopSP - 1].Idx < LoopStack[LoopSP - 1].Lim then
    IP := Target        (* jump back to the first cell of the loop body *)
  else
  begin
    Dec(LoopSP);         (* loop done: drop its control entry *)
    Inc(IP);             (* skip the target cell and continue after LOOP *)
  end;
end;

procedure OpI;
begin
  if LoopSP >= 1 then PushD(MakeInt(LoopStack[LoopSP - 1].Idx));
end;

procedure OpJ;
begin
  if LoopSP >= 2 then PushD(MakeInt(LoopStack[LoopSP - 2].Idx));
end;

(* --- Implicit Type Conversion & Math --- *)

(* Promote the lower-ranked of two numeric operands so both share a type.
   Rank order is Integer < Double < Real.  Non-numeric operands are left
   untouched, so the caller can reject them. *)
procedure MatchMathTypes(var v1, v2: TForthValue);

  function Rank(t: TForthType): Integer;
  begin
    case t of
      ftInteger: Result := 0;
      ftDouble:  Result := 1;
      ftReal:    Result := 2;
    else
      Result := -1;
    end;
  end;

  procedure PromoteTo(var v: TForthValue; target: TForthType);
  begin
    if v.VType = target then Exit;
    if target = ftDouble then
    begin
      v.DIntVal := v.IntVal;      (* only reached from ftInteger *)
      v.VType := ftDouble;
    end
    else  (* target = ftReal, from ftInteger or ftDouble *)
    begin
      if v.VType = ftInteger then v.RealVal := v.IntVal
      else v.RealVal := v.DIntVal;
      v.VType := ftReal;
    end;
  end;

var
  r1, r2: Integer;
begin
  r1 := Rank(v1.VType);
  r2 := Rank(v2.VType);
  if (r1 < 0) or (r2 < 0) then Exit;
  if r1 < r2 then PromoteTo(v1, v2.VType)
  else if r2 < r1 then PromoteTo(v2, v1.VType);
end;

(* Render any value as text, used by + (concatenation), >STR, . and .S *)
(* The current number radix, read from the BASE variable and clamped to the
   supported range. Defaults to decimal. *)
function CurrentBase: Integer;
begin
  if BaseVarAddr < 0 then Exit(10);
  Result := PInteger(@Heap[BaseVarAddr])^;
  if (Result < 2) or (Result > 36) then Result := 10;
end;

const
  BASE_DIGITS: array[0..35] of Char = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';

(* Format an unsigned magnitude in the given base (2..36). *)
function UIntToBase(Value: QWord; Base: Integer): ShortString;
begin
  if (Base < 2) or (Base > 36) then Base := 10;
  if Value = 0 then Exit('0');
  Result := '';
  while Value > 0 do
  begin
    Result := BASE_DIGITS[Value mod QWord(Base)] + Result;
    Value := Value div QWord(Base);
  end;
end;

(* Format a signed integer in the given base. Base 10 keeps the standard
   formatting; other bases use uppercase digits with a leading minus. *)
function IntToBase(Value: Int64; Base: Integer): ShortString;
var
  u: QWord;
  neg: Boolean;
begin
  if (Base < 2) or (Base > 36) then Base := 10;
  if Base = 10 then Exit(IntToStr(Value));
  neg := Value < 0;
  u := QWord(Value);
  if neg then u := (not u) + 1;   (* magnitude via two's complement, no overflow *)
  Result := UIntToBase(u, Base);
  if neg then Result := '-' + Result;
end;

(* Defined near the text interpreter; used earlier by >INT. *)
function TryParseIntInBase(const Token: ShortString; Base: Integer; out Val: Int64): Boolean; forward;

function ValueToString(const v: TForthValue): ShortString;
begin
  case v.VType of
    ftInteger:  Result := IntToBase(v.IntVal, CurrentBase);
    ftDouble:   Result := IntToBase(v.DIntVal, CurrentBase);
    ftReal:     Result := FloatToStr(v.RealVal);
    ftString:   if v.StrPtr <> nil then Result := v.StrPtr^ else Result := '';
    ftDataAddr: Result := '$' + IntToHex(v.DataAddr, 4);
    ftCodeAddr: Result := '$' + IntToHex(PtruInt(v.CodeAddr), 8);
    ftObject:   Result := '<obj ' + IntToStr(v.ObjType) + ':' + IntToStr(DecodeObjBase(v.ObjIndex)) + '>';
    ftVector:   Result := '<vector ' + IntToStr(v.VecIndex) + ' len ' + IntToStr(VecStore[v.VecIndex].Len) + '>';
  else
    Result := '';
  end;
end;

(* Apply an arithmetic operator to two values, promoting to a common numeric
   type first.  Raises for non-numeric operands. *)
function NumericBinary(v1, v2: TForthValue; op: TNumOp; const name: ShortString): TForthValue;
begin
  MatchMathTypes(v1, v2);
  case v1.VType of
    ftReal:
      case op of
        noAdd: Result := MakeReal(v1.RealVal + v2.RealVal);
        noSub: Result := MakeReal(v1.RealVal - v2.RealVal);
        noMul: Result := MakeReal(v1.RealVal * v2.RealVal);
        noDiv: Result := MakeReal(v1.RealVal / v2.RealVal);
        noMod: raise Exception.Create('MOD requires integer operands');
      end;
    ftDouble:
      case op of
        noAdd: Result := MakeDouble(v1.DIntVal + v2.DIntVal);
        noSub: Result := MakeDouble(v1.DIntVal - v2.DIntVal);
        noMul: Result := MakeDouble(v1.DIntVal * v2.DIntVal);
        noDiv:
          begin
            if v2.DIntVal = 0 then raise Exception.Create('Division by zero');
            Result := MakeDouble(v1.DIntVal div v2.DIntVal);
          end;
        noMod:
          begin
            if v2.DIntVal = 0 then raise Exception.Create('Division by zero');
            Result := MakeDouble(v1.DIntVal mod v2.DIntVal);
          end;
      end;
    ftInteger:
      case op of
        noAdd: Result := MakeInt(v1.IntVal + v2.IntVal);
        noSub: Result := MakeInt(v1.IntVal - v2.IntVal);
        noMul: Result := MakeInt(v1.IntVal * v2.IntVal);
        noDiv:
          begin
            if v2.IntVal = 0 then raise Exception.Create('Division by zero');
            Result := MakeInt(v1.IntVal div v2.IntVal);
          end;
        noMod:
          begin
            if v2.IntVal = 0 then raise Exception.Create('Division by zero');
            Result := MakeInt(v1.IntVal mod v2.IntVal);
          end;
      end;
  else
    raise Exception.Create('Incompatible types for ' + name);
  end;
end;

(* Three-way numeric comparison: -1, 0, or 1.  Operands must be numeric. *)
function NumericCompare(v1, v2: TForthValue): Integer;
begin
  MatchMathTypes(v1, v2);
  case v1.VType of
    ftReal:
      if v1.RealVal < v2.RealVal then Result := -1
      else if v1.RealVal > v2.RealVal then Result := 1 else Result := 0;
    ftDouble:
      if v1.DIntVal < v2.DIntVal then Result := -1
      else if v1.DIntVal > v2.DIntVal then Result := 1 else Result := 0;
  else
    if v1.IntVal < v2.IntVal then Result := -1
    else if v1.IntVal > v2.IntVal then Result := 1 else Result := 0;
  end;
end;

procedure PushBool(b: Boolean);
begin
  if b then PushD(MakeInt(-1)) else PushD(MakeInt(0));
end;

procedure OpAdd;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;

  (* If either operand is a string, + concatenates. *)
  if (v1.VType = ftString) or (v2.VType = ftString) then
  begin
    PushD(MakeString(ValueToString(v1) + ValueToString(v2)));
    FreeValue(v1); FreeValue(v2);
    Exit;
  end;

  (* Address arithmetic: an address plus an integer offset is an address.
     Offsets are in bytes; step by element with CELL+ or a record FIELD. *)
  if (v1.VType = ftDataAddr) and (v2.VType = ftInteger) then
  begin
    PushD(MakeDataAddr(v1.DataAddr + v2.IntVal));
    Exit;
  end;
  if (v1.VType = ftInteger) and (v2.VType = ftDataAddr) then
  begin
    PushD(MakeDataAddr(v2.DataAddr + v1.IntVal));
    Exit;
  end;

  PushD(NumericBinary(v1, v2, noAdd, '+'));
end;

procedure OpSub;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;

  (* Address minus integer is an address; address minus address is the byte
     distance between them. *)
  if (v1.VType = ftDataAddr) and (v2.VType = ftInteger) then
  begin
    PushD(MakeDataAddr(v1.DataAddr - v2.IntVal));
    Exit;
  end;
  if (v1.VType = ftDataAddr) and (v2.VType = ftDataAddr) then
  begin
    PushD(MakeInt(v1.DataAddr - v2.DataAddr));
    Exit;
  end;

  PushD(NumericBinary(v1, v2, noSub, '-'));
end;

procedure OpMul;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;
  PushD(NumericBinary(v1, v2, noMul, '*'));
end;

procedure OpDiv;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;
  PushD(NumericBinary(v1, v2, noDiv, '/'));
end;

procedure OpMod;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;
  PushD(NumericBinary(v1, v2, noMod, 'MOD'));
end;

procedure OpEqual;
var
  v1, v2: TForthValue;
  eq: Boolean;
begin
  v2 := PopD; v1 := PopD;
  if (v1.VType = ftString) and (v2.VType = ftString) then
    eq := (v1.StrPtr^ = v2.StrPtr^)
  else if (v1.VType in NUMERIC_TYPES) and (v2.VType in NUMERIC_TYPES) then
    eq := (NumericCompare(v1, v2) = 0)
  else if (v1.VType = ftObject) and (v2.VType = ftObject) then
    (* Object identity: the same instance, including the generation, so a stale
       handle and a live one to a reused slot are not equal. *)
    eq := (v1.ObjType = v2.ObjType) and (v1.ObjIndex = v2.ObjIndex)
  else if (v1.VType = ftVector) and (v2.VType = ftVector) then
    eq := (v1.VecIndex = v2.VecIndex)   (* vector identity: the same handle *)
  else
    eq := False;
  FreeValue(v1); FreeValue(v2);
  PushBool(eq);
end;

procedure OpLessThan;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;
  if (v1.VType in NUMERIC_TYPES) and (v2.VType in NUMERIC_TYPES) then
    PushBool(NumericCompare(v1, v2) < 0)
  else
    PushBool(False);
  FreeValue(v1); FreeValue(v2);
end;

procedure OpGreaterThan;
var
  v1, v2: TForthValue;
begin
  v2 := PopD; v1 := PopD;
  if (v1.VType in NUMERIC_TYPES) and (v2.VType in NUMERIC_TYPES) then
    PushBool(NumericCompare(v1, v2) > 0)
  else
    PushBool(False);
  FreeValue(v1); FreeValue(v2);
end;

(* Logical bit shifts.  Both take the value below the shift count:
   LSHIFT ( x u -- x<<u ) and RSHIFT ( x u -- x>>u ), with a zero-filled
   right shift.  The count is unsigned; a count of 32 or more yields 0, as
   in gforth, so callers need not special-case wide shifts.  Operands must
   be integers. *)
procedure OpLShift;
var
  v1, v2: TForthValue;
  x, n: Integer;
begin
  v2 := PopD; v1 := PopD;
  if (v1.VType <> ftInteger) or (v2.VType <> ftInteger) then
    raise Exception.Create('LSHIFT requires integer arguments');
  x := v1.IntVal; n := v2.IntVal;
  FreeValue(v1); FreeValue(v2);
  if (n >= 32) or (n < 0) then
    PushD(MakeInt(0))
  else
    PushD(MakeInt(Integer(LongWord(x) shl n)));
end;

procedure OpRShift;
var
  v1, v2: TForthValue;
  x, n: Integer;
begin
  v2 := PopD; v1 := PopD;
  if (v1.VType <> ftInteger) or (v2.VType <> ftInteger) then
    raise Exception.Create('RSHIFT requires integer arguments');
  x := v1.IntVal; n := v2.IntVal;
  FreeValue(v1); FreeValue(v2);
  if (n >= 32) or (n < 0) then
    PushD(MakeInt(0))
  else
    PushD(MakeInt(Integer(LongWord(x) shr n)));
end;

(* --- Advanced Math Primitives --- *)

(* Coerce a numeric value to Real for transcendental math.  Accepts all three
   numeric types; raises for anything else. *)
function AsReal(const v: TForthValue; const op: ShortString): Real;
begin
  case v.VType of
    ftInteger: Result := v.IntVal;
    ftDouble:  Result := v.DIntVal;
    ftReal:    Result := v.RealVal;
  else
    raise Exception.Create(op + ' requires a numeric argument');
  end;
end;

procedure OpSin;
var
  v: TForthValue;
begin
  v := PopD;
  PushD(MakeReal(Sin(AsReal(v, 'SIN'))));
end;

procedure OpCos;
var
  v: TForthValue;
begin
  v := PopD;
  PushD(MakeReal(Cos(AsReal(v, 'COS'))));
end;

procedure OpSqrt;
var
  v: TForthValue;
  r: Real;
begin
  v := PopD;
  r := AsReal(v, 'SQRT');
  if r < 0 then raise Exception.Create('SQRT argument cannot be negative');
  PushD(MakeReal(Sqrt(r)));
end;

procedure OpPow;
var
  vBase, vExp: TForthValue;
begin
  vExp := PopD; vBase := PopD;
  PushD(MakeReal(Power(AsReal(vBase, 'POW'), AsReal(vExp, 'POW'))));
end;

(* --- Stack Operations --- *)

procedure OpDrop;
var
  v: TForthValue;
begin
  v := PopD;
  FreeValue(v);
end;

procedure OpDup;
begin
  if DSP <= 0 then raise Exception.Create('Stack Underflow');
  PushD(CloneValue(DStack[DSP]));
end;

procedure OpSwap;
var
  tmp: TForthValue;
begin
  if DSP < 2 then raise Exception.Create('Stack Underflow');
  tmp := DStack[DSP];
  DStack[DSP] := DStack[DSP - 1];
  DStack[DSP - 1] := tmp;
end;

procedure OpOver;
begin
  if DSP < 2 then raise Exception.Create('Stack Underflow');
  PushD(CloneValue(DStack[DSP - 1]));
end;

procedure OpPick;
var
  nVal: TForthValue;
  idx: Integer;
begin
  nVal := PopD;
  idx := DSP - nVal.IntVal;
  if (idx < 1) or (idx > DSP) then raise Exception.Create('PICK index out of bounds');
  PushD(CloneValue(DStack[idx]));
end;

procedure OpRoll;
var
  nVal, tmp: TForthValue;
  n, i, idx: Integer;
begin
  nVal := PopD;
  n := nVal.IntVal;
  if n = 0 then Exit;
  idx := DSP - n;
  if (idx < 1) or (idx > DSP) then raise Exception.Create('ROLL index out of bounds');
  tmp := DStack[idx];
  for i := idx to DSP - 1 do DStack[i] := DStack[i + 1];
  DStack[DSP] := tmp;
end;

procedure OpToR;
begin
  PushR(PopD);
end;

procedure OpRFrom;
begin
  PushD(PopR);
end;

procedure OpRFetch;
begin
  if RSP <= 0 then raise Exception.Create('Return Stack Underflow');
  PushD(CloneValue(RStack[RSP]));
end;

(* --- Explicit Type Conversions & Strings --- *)

procedure OpToInt;
var
  v: TForthValue;
  res: Integer;
  parsed: Int64;
begin
  v := PopD; res := 0;
  case v.VType of
    ftInteger: res := v.IntVal;
    ftDouble:  res := Integer(v.DIntVal);
    ftReal:    res := Trunc(v.RealVal);
    (* Parse a string in the current BASE, like the literal reader, so HEX
       "FF" >INT is 255 and >STR / >INT round-trip. Unparseable text is 0. *)
    ftString:  if (v.StrPtr <> nil) and TryParseIntInBase(v.StrPtr^, CurrentBase, parsed)
                 then res := Integer(parsed);
    ftCodeAddr:res := PtruInt(v.CodeAddr);
    ftDataAddr:res := v.DataAddr;
  end;
  FreeValue(v);
  PushD(MakeInt(res));
end;

procedure OpToReal;
var
  v: TForthValue;
  res: Real;
begin
  v := PopD; res := 0.0;
  case v.VType of
    ftInteger: res := v.IntVal;
    ftDouble:  res := v.DIntVal;
    ftReal:    res := v.RealVal;
    ftString:  if v.StrPtr <> nil then res := StrToFloatDef(v.StrPtr^, 0.0);
  end;
  FreeValue(v);
  PushD(MakeReal(res));
end;

procedure OpToStr;
var
  v: TForthValue;
  res: ShortString;
begin
  v := PopD;
  res := ValueToString(v);
  FreeValue(v);
  PushD(MakeString(res));
end;

procedure OpStrLen;
var
  v: TForthValue;
  len: Integer;
begin
  v := PopD;
  if v.VType <> ftString then raise Exception.Create('STRLEN requires string');
  if v.StrPtr <> nil then len := Length(v.StrPtr^) else len := 0;
  FreeValue(v);
  PushD(MakeInt(len));
end;

procedure OpConcat;
var
  v1, v2: TForthValue;
  res: ShortString;
begin
  v2 := PopD; v1 := PopD;
  if (v1.VType <> ftString) or (v2.VType <> ftString) then raise Exception.Create('CONCAT requires strings');
  res := v1.StrPtr^ + v2.StrPtr^;
  FreeValue(v1); FreeValue(v2);
  PushD(MakeString(res));
end;

procedure OpSubstr;
var
  vStr, vStart, vLen: TForthValue;
  sub: ShortString;
begin
  vLen := PopD; vStart := PopD; vStr := PopD;
  if (vStr.VType <> ftString) or (vStart.VType <> ftInteger) or (vLen.VType <> ftInteger) then
    raise Exception.Create('SUBSTR needs: string start len');
  sub := Copy(vStr.StrPtr^, vStart.IntVal, vLen.IntVal);
  FreeValue(vStr);
  PushD(MakeString(sub));
end;

(* --- Printing --- *)

procedure OpPrint;
var
  v: TForthValue;
begin
  v := PopD;
  case v.VType of
    ftInteger: Write(EngineOut, IntToBase(v.IntVal, CurrentBase), ' ');
    ftDouble:  Write(EngineOut, IntToBase(v.DIntVal, CurrentBase), ' ');
    ftReal:    Write(EngineOut, v.RealVal:0:4, ' ');
    ftString:  begin if v.StrPtr <> nil then Write(EngineOut, v.StrPtr^); Write(EngineOut, ' '); end;
    ftCodeAddr:Write(EngineOut, '<code:', PtruInt(v.CodeAddr), '> ');
    ftDataAddr:Write(EngineOut, '<data:', v.DataAddr, '> ');
  end;
  FreeValue(v);
end;

procedure OpCR;
begin
  WriteLn(EngineOut);
end;

(* Pad a formatted number on the left to at least Width columns and print it,
   with no trailing space. Shared by .R and U.R. *)
procedure WritePadded(const s: ShortString; Width: Integer);
var
  pad: ShortString;
begin
  pad := '';
  while Length(pad) + Length(s) < Width do pad := pad + ' ';
  Write(EngineOut, pad, s);
end;

procedure OpDotR; (* ( n width -- ) signed, right-justified in the current base *)
var
  vW, vN: TForthValue;
  s: ShortString;
begin
  vW := PopD; vN := PopD;
  if vW.VType <> ftInteger then
  begin
    FreeValue(vN); FreeValue(vW);
    raise Exception.Create('.R requires an integer width');
  end;
  case vN.VType of
    ftInteger: s := IntToBase(vN.IntVal, CurrentBase);
    ftDouble:  s := IntToBase(vN.DIntVal, CurrentBase);
  else
    begin
      FreeValue(vN); FreeValue(vW);
      raise Exception.Create('.R requires an integer value');
    end;
  end;
  WritePadded(s, vW.IntVal);
  FreeValue(vN); FreeValue(vW);
end;

procedure OpUDotR; (* ( u width -- ) unsigned, right-justified in the current base *)
var
  vW, vN: TForthValue;
  s: ShortString;
  u: QWord;
begin
  vW := PopD; vN := PopD;
  if vW.VType <> ftInteger then
  begin
    FreeValue(vN); FreeValue(vW);
    raise Exception.Create('U.R requires an integer width');
  end;
  case vN.VType of
    ftInteger: u := QWord(Cardinal(vN.IntVal));   (* 32-bit value, unsigned *)
    ftDouble:  u := QWord(vN.DIntVal);
  else
    begin
      FreeValue(vN); FreeValue(vW);
      raise Exception.Create('U.R requires an integer value');
    end;
  end;
  s := UIntToBase(u, CurrentBase);
  WritePadded(s, vW.IntVal);
  FreeValue(vN); FreeValue(vW);
end;

(* --- Pictured numeric output: <# # #S HOLD SIGN #> --- *)

(* Pull a numeric value off the stack as an Int64, for the pictured-output
   words. Accepts a single or double cell. *)
function PopPicNum(const op: ShortString): Int64;
var v: TForthValue;
begin
  v := PopD;
  case v.VType of
    ftInteger: Result := v.IntVal;
    ftDouble:  Result := v.DIntVal;
  else
    FreeValue(v);
    raise Exception.Create(op + ' requires an integer');
  end;
end;

procedure OpPicStart; (* <# ( -- ) begin a pictured conversion *)
begin
  PicBuf := '';
end;

(* # ( n -- n' ) convert one least-significant digit of the magnitude into the
   buffer, in the current base, and leave the remaining quotient. *)
procedure OpPicDigit;
var
  n: Int64;
  u: QWord;
  base: Integer;
begin
  n := PopPicNum('#');
  base := CurrentBase;
  u := QWord(n);
  PicBuf := BASE_DIGITS[u mod QWord(base)] + PicBuf;
  PushD(MakeDouble(Int64(u div QWord(base))));
end;

(* #S ( n -- 0 ) convert all remaining digits (at least one). *)
procedure OpPicDigits;
var
  u: QWord;
  base: Integer;
begin
  u := QWord(PopPicNum('#S'));
  base := CurrentBase;
  repeat
    PicBuf := BASE_DIGITS[u mod QWord(base)] + PicBuf;
    u := u div QWord(base);
  until u = 0;
  PushD(MakeInt(0));
end;

(* HOLD ( char -- ) insert a character into the buffer. *)
procedure OpHold;
var c: Int64;
begin
  c := PopPicNum('HOLD');
  if (c >= 0) and (c <= 255) then PicBuf := Chr(c) + PicBuf;
end;

(* SIGN ( n -- ) prepend a minus sign when n is negative; drop n. Give it the
   original signed value (saved before converting the magnitude). *)
procedure OpSign;
var n: Int64;
begin
  n := PopPicNum('SIGN');
  if n < 0 then PicBuf := '-' + PicBuf;
end;

(* #> ( n -- str ) end the conversion: drop the number and push the buffer as a
   string. tfc strings are first-class, so this yields a string rather than the
   standard address/length pair. *)
procedure OpPicEnd;
begin
  PopPicNum('#>');
  PushD(MakeString(PicBuf));
end;

procedure OpDepth; (* DEPTH ( -- n ) number of items on the data stack *)
begin
  PushD(MakeInt(DSP));
end;

procedure OpDotS;
var
  i: Integer;
begin
  Write(EngineOut, '<', DSP, '> ');
  for i := 1 to DSP do
  begin
    case DStack[i].VType of
      ftInteger: Write(EngineOut, DStack[i].IntVal, ' ');
      ftDouble:  Write(EngineOut, DStack[i].DIntVal, ' ');
      ftReal:    Write(EngineOut, DStack[i].RealVal:0:2, ' ');
      ftString:  Write(EngineOut, '"', DStack[i].StrPtr^, '" ');
      ftCodeAddr:Write(EngineOut, '<C:', PtruInt(DStack[i].CodeAddr), '> ');
      ftDataAddr:Write(EngineOut, '<D:', DStack[i].DataAddr, '> ');
    end;
  end;
  WriteLn(EngineOut);
end;

(* --- Memory & Heap --- *)

procedure OpHere;
begin
  PushD(MakeDataAddr(HeapPtr));
end;

procedure OpAllot;
var
  v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftInteger then raise Exception.Create('ALLOT requires integer size');
  if HeapPtr + v.IntVal > GC_BASE then raise Exception.Create('ALLOT exceeds bump heap region');
  Inc(HeapPtr, v.IntVal);
end;

procedure CheckHeapRange(addr, size: Integer);
begin
  if (addr < 0) or (addr + size > HEAP_SIZE) then
    raise Exception.Create('Heap address out of bounds');
end;

procedure OpStore; (* ! *)
var
  vAddr, vVal: TForthValue;
  addr: Integer;
begin
  vAddr := PopD; vVal := PopD;
  addr := vAddr.DataAddr;
  CheckHeapRange(addr, SizeOf(Integer));
  PInteger(@Heap[addr])^ := vVal.IntVal;
end;

procedure OpFetch; (* @ *)
var
  vAddr: TForthValue;
  val: Integer;
begin
  vAddr := PopD;
  CheckHeapRange(vAddr.DataAddr, SizeOf(Integer));
  val := PInteger(@Heap[vAddr.DataAddr])^;
  PushD(MakeInt(val));
end;

procedure OpCStore; (* C! *)
var
  vAddr, vVal: TForthValue;
begin
  vAddr := PopD; vVal := PopD;
  CheckHeapRange(vAddr.DataAddr, 1);
  Heap[vAddr.DataAddr] := Byte(vVal.IntVal);
end;

procedure OpCFetch; (* C@ *)
var
  vAddr: TForthValue;
begin
  vAddr := PopD;
  CheckHeapRange(vAddr.DataAddr, 1);
  PushD(MakeInt(Heap[vAddr.DataAddr]));
end;

(* Real (8-byte) access to the byte heap, for numeric arrays. `!`/`@` store
   integers, so vectors and matrices of reals use these. *)
procedure OpFStore; (* F! ( r addr -- ) *)
var
  vAddr, vVal: TForthValue;
  addr: Integer;
begin
  vAddr := PopD; vVal := PopD;
  addr := vAddr.DataAddr;
  CheckHeapRange(addr, SizeOf(Double));
  PDouble(@Heap[addr])^ := AsReal(vVal, 'F!');
end;

procedure OpFFetch; (* F@ ( addr -- r ) *)
var
  vAddr: TForthValue;
begin
  vAddr := PopD;
  CheckHeapRange(vAddr.DataAddr, SizeOf(Double));
  PushD(MakeReal(PDouble(@Heap[vAddr.DataAddr])^));
end;

(* --- File I/O & Script Parsing --- *)

type
  (* Raised when a token is neither a known word nor a number. Distinguished
     from other errors so a script run can abort on a typo while still
     recovering from intentional, caught errors. *)
  EUnknownWord = class(Exception);

procedure ProcessLine(Line: String); forward;
procedure RegisterMethod(TypeId: Integer; const Sel: ShortString; Impl: PWord); forward;
procedure OpFieldGet; forward;
procedure OpFieldSet; forward;
procedure OpDispatch; forward;

(* Read and evaluate a source file line by line. Shared by the INCLUDE word
   and by file arguments on the command line. *)
procedure RunFile(const FileName: String);
var
  F: TextFile;
  Line: String;
begin
  if not FileExists(FileName) then raise Exception.Create('File not found: ' + FileName);

  AssignFile(F, FileName);
  {$I-} Reset(F); {$I+}
  if IOResult <> 0 then raise Exception.Create('Failed to open file: ' + FileName);

  try
    while not Eof(F) do
    begin
      ReadLn(F, Line);
      Line := Trim(Line);
      if (Line <> '') and (Copy(Line, 1, 1) <> '\') then
        ProcessLine(Line);
    end;
  finally
    CloseFile(F);
  end;
end;

procedure OpInclude;
var
  v: TForthValue;
  FileName: ShortString;
begin
  v := PopD;
  if v.VType <> ftString then raise Exception.Create('INCLUDE requires a string filename');

  if (v.StrPtr = nil) or (v.StrPtr^ = '') then
  begin
    FreeValue(v);
    raise Exception.Create('Filename cannot be empty');
  end;

  FileName := v.StrPtr^;
  FreeValue(v);

  RunFile(FileName);
end;

procedure OpOpenFile; (* ( filename-str mode-int -- handle-int ) *)
var
  vMode, vName: TForthValue;
  F: ^TextFile;
begin
  vMode := PopD; vName := PopD;
  if (vName.VType <> ftString) or (vMode.VType <> ftInteger) then
    raise Exception.Create('OPEN-FILE needs: "filename" mode');

  New(F);
  AssignFile(F^, vName.StrPtr^);
  case vMode.IntVal of
    0: Reset(F^);
    1: Rewrite(F^);
    2: Append(F^);
  else
    begin
      Dispose(F);
      FreeValue(vName); FreeValue(vMode);
      raise Exception.Create('Invalid file mode');
    end;
  end;
  FreeValue(vName); FreeValue(vMode);
  PushD(MakeInt(PtruInt(F)));
end;

procedure OpCloseFile; (* ( handle-int -- ) *)
var
  vHandle: TForthValue;
  F: ^TextFile;
begin
  vHandle := PopD;
  if vHandle.VType <> ftInteger then raise Exception.Create('CLOSE-FILE requires file handle');
  F := Pointer(vHandle.IntVal);
  if F <> nil then
  begin
    CloseFile(F^);
    Dispose(F);
  end;
end;

procedure OpReadLine; (* ( handle-int -- line-str eof-flag ) *)
var
  vHandle: TForthValue;
  F: ^TextFile;
  Line: String;
  IsEof: Integer;
begin
  vHandle := PopD;
  if vHandle.VType <> ftInteger then raise Exception.Create('READ-LINE requires file handle');

  F := Pointer(vHandle.IntVal);
  Line := ''; IsEof := 0;

  if (F <> nil) and not Eof(F^) then
    ReadLn(F^, Line)
  else
    IsEof := -1;

  PushD(MakeString(Line));
  PushD(MakeInt(IsEof));
end;

procedure OpWriteLine; (* ( str handle-int -- ) *)
var
  vHandle, vStr: TForthValue;
  F: ^TextFile;
begin
  vHandle := PopD; vStr := PopD;
  if (vStr.VType <> ftString) or (vHandle.VType <> ftInteger) then
    raise Exception.Create('WRITE-LINE needs: "text" handle');

  F := Pointer(vHandle.IntVal);
  if F <> nil then WriteLn(F^, vStr.StrPtr^);
  FreeValue(vStr);
end;

(* --- Exception Handling (CATCH / THROW) --- *)

procedure OpCatchSuccess;
var
  vThread, vSavedIP: TForthValue;
begin
  PopR;                 (* discard CATCH marker *)
  vThread := PopR;
  vSavedIP := PopR;
  PopR;                 (* discard saved DSP: success keeps the stack *)
  if vThread.CodeAddr <> nil then FreeMem(vThread.CodeAddr, 2 * SizeOf(PWord));
  IP := PPWord(vSavedIP.CodeAddr);
  PushD(MakeInt(0));
end;

procedure OpCatch; (* ( xt -- exception-code | 0 ) *)
var
  vXT: TForthValue;
  xt: PWord;
  CatchThread: PPWord;
begin
  vXT := PopD;
  if vXT.VType <> ftCodeAddr then
  begin
    FreeValue(vXT);
    raise Exception.Create('CATCH requires code address (xt)');
  end;

  xt := PWord(vXT.CodeAddr);
  FreeValue(vXT);
  if xt = nil then raise Exception.Create('Invalid execution token');

  GetMem(CatchThread, 2 * SizeOf(PWord));
  PPWord(PByte(CatchThread) + 0 * SizeOf(PWord))^ := xt;
  PPWord(PByte(CatchThread) + 1 * SizeOf(PWord))^ := pCatchSuccess;

  PushR(MakeInt(DSP));
  PushR(MakeCodeAddr(IP));
  PushR(MakeCodeAddr(CatchThread));
  PushR(MakeInt(CATCH_MARKER));

  IP := CatchThread;
end;

procedure OpThrow; (* ( error-code -- ) *)
var
  vCode, vThread, vSavedIP, vSavedDSP: TForthValue;
  ErrCode: Integer;
  FoundFrame: Boolean;
begin
  vCode := PopD;
  if vCode.VType <> ftInteger then
  begin
    FreeValue(vCode);
    Exit;
  end;

  ErrCode := vCode.IntVal;
  FreeValue(vCode);
  if ErrCode = 0 then Exit;

  FoundFrame := False;
  while RSP > 0 do
  begin
    if (RStack[RSP].VType = ftInteger) and (RStack[RSP].IntVal = CATCH_MARKER) then
    begin
      FoundFrame := True;
      Break;
    end;
    FreeValue(RStack[RSP]);
    Dec(RSP);
  end;

  if FoundFrame then
  begin
    PopR;                 (* discard CATCH marker *)
    vThread := PopR;
    vSavedIP := PopR;
    vSavedDSP := PopR;
    if vThread.CodeAddr <> nil then FreeMem(vThread.CodeAddr, 2 * SizeOf(PWord));

    while DSP > vSavedDSP.IntVal do OpDrop;

    DSP := vSavedDSP.IntVal;
    IP := PPWord(vSavedIP.CodeAddr);
    PushD(MakeInt(ErrCode));
  end
  else
  begin
    WriteLn(EngineOut, 'Unhandled Exception: ', ErrCode);
    DSP := 0; RSP := 0; IP := nil;
    EngineRunning := False;
  end;
end;

procedure OpTick; (* ( "name" -- xt ) *)
var
  WordName: ShortString;
  w: PWord;
begin
  WordName := NextRawToken;
  if WordName = '' then raise Exception.Create('Tick (''): expected a word name');
  w := FindWord(WordName);
  if w = nil then raise Exception.Create('Word not found: ' + WordName);
  PushD(MakeCodeAddr(w));
end;

procedure OpBracketTick; (* ['] <name> ( -- xt ) ; compiles the xt as a literal *)
var
  WordName: ShortString;
  w: PWord;
  p: PForthValue;
begin
  WordName := NextRawToken;
  if WordName = '' then raise Exception.Create('['']: expected a word name');
  w := FindWord(WordName);
  if w = nil then raise Exception.Create('Word not found: ' + WordName);
  if State = 0 then
    PushD(MakeCodeAddr(w))
  else
  begin
    New(p);
    p^ := MakeCodeAddr(w);
    CompileBuffer[CompilePtr] := pLit; Inc(CompilePtr);
    CompileBuffer[CompilePtr] := PWord(p); Inc(CompilePtr);
  end;
end;

procedure OpExecute; (* ( xt -- ) *)
var
  vXT: TForthValue;
  w: PWord;
begin
  vXT := PopD;
  if vXT.VType <> ftCodeAddr then
  begin
    FreeValue(vXT);
    raise Exception.Create('EXECUTE requires code address');
  end;

  w := PWord(vXT.CodeAddr);
  FreeValue(vXT);

  if w <> nil then
  begin
    if w^.Code = @OpDoCol then
    begin
      PushR(MakeCodeAddr(IP));
      IP := PPWord(w^.Param);
    end
    else
    begin
      W := w;
      w^.Code();
    end;
  end;
end;

(* Run an execution token to completion in a contained sub-thread, so the whole
   run is bracketed for a caller that wants to wrap it (see OpRecover). A two-cell
   thread [xt, nil] threads xt and then stops when IP reaches the nil cell. IP and
   the running flag are saved and restored, so an exception raised inside xt
   propagates to the caller with the outer execution state intact. *)
procedure RunXtContained(xt: PWord);
var
  thread: array[0..1] of PWord;
  SavedIP: PPWord;
  SavedRunning: Boolean;
begin
  if xt = nil then Exit;
  thread[0] := xt;
  thread[1] := nil;
  SavedIP := IP;
  SavedRunning := EngineRunning;
  IP := @thread[0];
  try
    ExecuteEngine;
  finally
    IP := SavedIP;
    EngineRunning := SavedRunning;
  end;
end;

(* RECOVER ( prot handler -- ... ) : run the protected quotation; if it raises a
   built-in engine error, restore the data and return stacks to their state
   before the run and run the handler instead. Both quotations have the same
   stack effect, so success and failure leave the same result. The data stack is
   snapshotted (strings cloned) so the handler sees the same inputs the protected
   quotation consumed; on success the snapshot is discarded. Unlike v1 CATCH,
   which only caught an explicit THROW, this catches the engine's own errors
   (division by zero, use-after-free, and the like). *)
procedure OpRecover;
var
  vHandler, vProt: TForthValue;
  protXt, handlerXt: PWord;
  snap: array of TForthValue;
  snapDSP, snapRSP, snapLoopSP, i: Integer;
begin
  vHandler := PopD;
  vProt := PopD;
  if (vHandler.VType <> ftCodeAddr) or (vProt.VType <> ftCodeAddr) then
  begin
    FreeValue(vHandler);
    FreeValue(vProt);
    raise Exception.Create('RECOVER requires two quotations');
  end;
  handlerXt := PWord(vHandler.CodeAddr);
  protXt := PWord(vProt.CodeAddr);
  FreeValue(vHandler);
  FreeValue(vProt);

  snapDSP := DSP;
  snapRSP := RSP;
  snapLoopSP := LoopSP;
  SetLength(snap, snapDSP);
  for i := 1 to snapDSP do snap[i - 1] := CloneValue(DStack[i]);

  try
    RunXtContained(protXt);
    for i := 0 to snapDSP - 1 do FreeValue(snap[i]);   (* success: snapshot unused *)
  except
    on E: Exception do
    begin
      while DSP > 0 do begin FreeValue(DStack[DSP]); Dec(DSP); end;
      while RSP > snapRSP do begin FreeValue(RStack[RSP]); Dec(RSP); end;
      LoopSP := snapLoopSP;    (* drop control entries of loops abandoned mid-fault *)
      for i := 1 to snapDSP do DStack[i] := snap[i - 1];   (* ownership transfers *)
      DSP := snapDSP;
      RunXtContained(handlerXt);
    end;
  end;
end;

(* RECOVER-WHY ( R (R -- S) (R String -- S) -- S ) : like RECOVER, but push the
   error message onto the restored stack before running the handler, so the
   handler can inspect or report the reason. The message is the same text an
   uncaught error would show, whether it came from ABORT, ?ABORT, or a built-in
   fault. *)
procedure OpRecoverWhy;
var
  vHandler, vProt: TForthValue;
  protXt, handlerXt: PWord;
  snap: array of TForthValue;
  snapDSP, snapRSP, snapLoopSP, i: Integer;
begin
  vHandler := PopD;
  vProt := PopD;
  if (vHandler.VType <> ftCodeAddr) or (vProt.VType <> ftCodeAddr) then
  begin
    FreeValue(vHandler);
    FreeValue(vProt);
    raise Exception.Create('RECOVER-WHY requires two quotations');
  end;
  handlerXt := PWord(vHandler.CodeAddr);
  protXt := PWord(vProt.CodeAddr);
  FreeValue(vHandler);
  FreeValue(vProt);

  snapDSP := DSP;
  snapRSP := RSP;
  snapLoopSP := LoopSP;
  SetLength(snap, snapDSP);
  for i := 1 to snapDSP do snap[i - 1] := CloneValue(DStack[i]);

  try
    RunXtContained(protXt);
    for i := 0 to snapDSP - 1 do FreeValue(snap[i]);   (* success: snapshot unused *)
  except
    on E: Exception do
    begin
      while DSP > 0 do begin FreeValue(DStack[DSP]); Dec(DSP); end;
      while RSP > snapRSP do begin FreeValue(RStack[RSP]); Dec(RSP); end;
      LoopSP := snapLoopSP;
      for i := 1 to snapDSP do DStack[i] := snap[i - 1];   (* ownership transfers *)
      DSP := snapDSP;
      PushD(MakeString(E.Message));    (* the reason, on top for the handler *)
      RunXtContained(handlerXt);
    end;
  end;
end;

(* ABORT ( -- ) : raise a catchable error unconditionally. Diverges, so it never
   returns to its caller; the checker types it with an arbitrary output stack.
   A RECOVER guarding the call runs its handler; with no guard it is reported at
   the top level like any built-in error. Use `flag IF ABORT THEN` to abort on a
   condition. *)
procedure OpAbort;
begin
  raise Exception.Create('aborted');
end;

(* ?ABORT ( flag String -- ) : abort with the given message when the flag is
   true, otherwise drop both and continue. The message is a first-class string,
   so it can be built at run time, unlike Forth's literal-only ABORT". A
   surrounding RECOVER catches it; with no guard it is reported at the top level.
   The v2 flag is an Int-coded Bool (nonzero is true). *)
procedure OpQAbort;
var
  vMsg, vFlag: TForthValue;
  msg: ShortString;
  fire: Boolean;
begin
  vMsg := PopD;                 (* message on top *)
  vFlag := PopD;                (* flag below *)
  if vMsg.VType <> ftString then
  begin
    FreeValue(vMsg);
    FreeValue(vFlag);
    raise Exception.Create('?ABORT requires a string message');
  end;
  fire := vFlag.IntVal <> 0;
  if vMsg.StrPtr <> nil then msg := vMsg.StrPtr^ else msg := '';
  FreeValue(vMsg);
  FreeValue(vFlag);
  if fire then raise Exception.Create(msg);
end;

(* TYPE ( String -- ) : print the string exactly, with no trailing space. `.`
   prints any value followed by a space, number style; TYPE is the string-exact
   counterpart, the tfc equivalent of Forth's `."`. *)
procedure OpType;
var v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftString then
  begin
    FreeValue(v);
    raise Exception.Create('TYPE requires a string');
  end;
  if v.StrPtr <> nil then Write(EngineOut, v.StrPtr^);
  FreeValue(v);
end;

(* --- Vocabularies & Search Order Primitives --- *)

procedure OpWordList; (* ( -- wid ) *)
var
  wl: PWordList;
begin
  wl := CreateWordList('UNNAMED');
  PushD(MakeDataAddr(PtruInt(wl)));
end;

procedure OpGetCurrent; (* ( -- wid ) *)
begin
  PushD(MakeDataAddr(PtruInt(CurrentWordList)));
end;

procedure OpSetCurrent; (* ( wid -- ) *)
var
  v: TForthValue;
begin
  v := PopD;
  CurrentWordList := PWordList(v.DataAddr);
end;

procedure OpDefinitions;
begin
  if SearchOrderCount > 0 then CurrentWordList := SearchOrder[1];
end;

procedure OpAlso;
var
  i: Integer;
begin
  if SearchOrderCount >= MAX_ORDER then raise Exception.Create('Search order overflow');
  for i := SearchOrderCount downto 1 do SearchOrder[i + 1] := SearchOrder[i];
  Inc(SearchOrderCount);
end;

procedure OpOnly;
begin
  SearchOrderCount := 1;
  SearchOrder[1] := ForthWordList;
  CurrentWordList := ForthWordList;
end;

procedure OpForth;
begin
  if SearchOrderCount = 0 then Inc(SearchOrderCount);
  SearchOrder[1] := ForthWordList;
end;

procedure OpGetOrder;
var
  i: Integer;
begin
  for i := SearchOrderCount downto 1 do PushD(MakeDataAddr(PtruInt(SearchOrder[i])));
  PushD(MakeInt(SearchOrderCount));
end;

procedure OpSetOrder;
var
  vCount, vWid: TForthValue;
  n, i: Integer;
begin
  vCount := PopD; n := vCount.IntVal;
  if n = -1 then begin OpOnly; Exit; end;
  if (n < 0) or (n > MAX_ORDER) then raise Exception.Create('Invalid search order count');

  SearchOrderCount := n;
  for i := 1 to n do
  begin
    vWid := PopD;
    SearchOrder[i] := PWordList(vWid.DataAddr);
  end;
end;

procedure OpOrder;
var
  i: Integer;
begin
  Write(EngineOut, 'Context: ');
  for i := 1 to SearchOrderCount do
    if SearchOrder[i] <> nil then Write(EngineOut, SearchOrder[i]^.Name, ' ');
  WriteLn(EngineOut);
  WriteLn(EngineOut, 'Current: ', CurrentWordList^.Name);
end;

procedure OpVocabRuntime;
begin
  SearchOrder[1] := PWordList(W^.Param);
end;

procedure OpVocabulary;
var
  VocabName: ShortString;
  wl: PWordList;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('VOCABULARY cannot be used in compile mode');
  VocabName := NextRawToken;
  if VocabName = '' then raise Exception.Create('VOCABULARY: expected a name');
  wl := CreateWordList(VocabName);
  w := AddWord(VocabName, @OpVocabRuntime);
  w^.Param := wl;
end;

(* --- Colon Compiler & Control Structure Immediates --- *)

(* Lay down a branch/loop target cell holding a buffer index, and record it
   so OpSemicolon can relocate it into the final code array. *)
procedure EmitBranchTarget(TargetIndex: Integer);
begin
  BranchFixups[BranchFixupCount] := CompilePtr;
  Inc(BranchFixupCount);
  CompileBuffer[CompilePtr] := PWord(PtrInt(TargetIndex));
  Inc(CompilePtr);
end;

(* --- Locals (named arguments) --- *)

(* (ENTER-LOCALS): the next cell holds N.  Pop N values off the data stack into
   a fresh frame so the first-named local gets the deepest argument. *)
procedure OpEnterLocals;
var
  n, i, newBase: Integer;
begin
  n := PtrInt(IP^); Inc(IP);
  newBase := LSP;
  for i := n - 1 downto 0 do
    LocalsStack[newBase + i] := PopD;
  LSP := LSP + n;
  LBaseStack[LBSP] := LocalBase; Inc(LBSP);
  LocalBase := newBase;
end;

(* (EXIT-LOCALS): free and discard the current frame, restoring the caller's. *)
procedure OpExitLocals;
var
  i: Integer;
begin
  for i := LocalBase to LSP - 1 do
    FreeValue(LocalsStack[i]);
  LSP := LocalBase;
  Dec(LBSP);
  LocalBase := LBaseStack[LBSP];
end;

(* (PUSH-LOCAL): the next cell holds i; push a copy of local #i. *)
procedure OpPushLocal;
var
  i: Integer;
begin
  i := PtrInt(IP^); Inc(IP);
  PushD(CloneValue(LocalsStack[LocalBase + i]));
end;

(* Return the index of a local by name in the word being compiled, or -1. *)
function FindLocal(const Name: ShortString): Integer;
var
  i: Integer;
  U: ShortString;
begin
  U := UpperCase(Name);
  for i := 0 to CompLocalCount - 1 do
    if CompLocalNames[i] = U then Exit(i);
  Result := -1;
end;

(* { name1 name2 ... } : declare named arguments at the head of a definition.
   Bound right to left from the data stack, then referenced by name. *)
procedure OpLocalsStart;
var
  nm: ShortString;
begin
  if State <> 1 then raise Exception.Create('{ only allowed in compilation mode');
  CompLocalCount := 0;
  repeat
    nm := NextRawToken;
    if (nm = '') or (nm = '}') then Break;
    if CompLocalCount > High(CompLocalNames) then
      raise Exception.Create('too many locals');
    CompLocalNames[CompLocalCount] := UpperCase(nm);
    Inc(CompLocalCount);
  until False;
  CompileBuffer[CompilePtr] := pEnterLocals; Inc(CompilePtr);
  CompileBuffer[CompilePtr] := PWord(PtrInt(CompLocalCount)); Inc(CompilePtr);
  UsesLocals := True;
end;

procedure OpColon;
begin
  State := 1;
  CompilePtr := 0;
  BranchFixupCount := 0;
  CompilingWordName := '';
  CompLocalCount := 0;
  UsesLocals := False;
  pCurrentDef := nil;
  CompilingMethod := False;
end;

procedure OpSemicolon;
var
  NewW: PWord;
  CodeArray: PPWord;
  i, f, idx: Integer;
begin
  (* Tear down the locals frame (if any) before returning. *)
  if UsesLocals then
  begin
    CompileBuffer[CompilePtr] := pExitLocals;
    Inc(CompilePtr);
  end;
  CompileBuffer[CompilePtr] := pExit;
  Inc(CompilePtr);

  GetMem(CodeArray, CompilePtr * SizeOf(PWord));
  for i := 0 to CompilePtr - 1 do
    PPWord(PByte(CodeArray) + i * SizeOf(PWord))^ := CompileBuffer[i];

  (* Relocate branch/loop targets from buffer indices to code-array cells. *)
  for i := 0 to BranchFixupCount - 1 do
  begin
    f := BranchFixups[i];
    idx := PtrInt(PPWord(PByte(CodeArray) + f * SizeOf(PWord))^);
    PPWord(PByte(CodeArray) + f * SizeOf(PWord))^ :=
      PWord(PByte(CodeArray) + idx * SizeOf(PWord));
  end;

  if CompilingMethod then
  begin
    (* A method body: wrap it as an unlinked colon word and register it in the
       selector table for its type, rather than adding it to the dictionary. *)
    New(NewW);
    NewW^.Name := CompMethodSel;
    NewW^.Code := @OpDoCol;
    NewW^.Param := CodeArray;
    NewW^.IsImmediate := False;
    NewW^.IsTargetMacro := False;
    NewW^.BodyLen := CompilePtr;
    NewW^.Prev := nil;
    RegisterMethod(CompMethodType, CompMethodSel, NewW);
    CompilingMethod := False;
  end
  else if pCurrentDef <> nil then
  begin
    (* RECURSE already created and referenced this word; finish and link it. *)
    pCurrentDef^.Name := UpperCase(CompilingWordName);
    pCurrentDef^.Param := CodeArray;
    pCurrentDef^.BodyLen := CompilePtr;
    pCurrentDef^.Prev := CurrentWordList^.Head;
    CurrentWordList^.Head := pCurrentDef;
    pCurrentDef := nil;
  end
  else
  begin
    NewW := AddWord(CompilingWordName, @OpDoCol);
    NewW^.Param := CodeArray;
    NewW^.BodyLen := CompilePtr;
  end;

  State := 0;
end;

(* RECURSE: compile a call to the word currently being defined.  The word is
   created (but not linked) on first use, so a name in the body still refers to
   an earlier definition; this is the only way to call the new word itself. *)
procedure OpRecurse;
begin
  if State <> 1 then raise Exception.Create('RECURSE only allowed in compilation mode');
  if CompilingWordName = '' then raise Exception.Create('RECURSE: no word being defined');
  if pCurrentDef = nil then
  begin
    New(pCurrentDef);
    pCurrentDef^.Name := UpperCase(CompilingWordName);
    pCurrentDef^.Code := @OpDoCol;
    pCurrentDef^.Param := nil;
    pCurrentDef^.IsImmediate := False;
    pCurrentDef^.IsTargetMacro := False;
    pCurrentDef^.BodyLen := 0;
    pCurrentDef^.Prev := nil;
  end;
  CompileBuffer[CompilePtr] := pCurrentDef; Inc(CompilePtr);
end;

(* --- Quotations [: ... ;] --- *)

(* Lift the quotation body in CompileBuffer[startIdx .. CompilePtr) out into a
   standalone anonymous colon word, relocating its own branch targets with a
   -startIdx shift.  Returns the word; it is not linked into any vocabulary. *)
function FinishQuotation(startIdx: Integer): PWord;
var
  CodeArray: PPWord;
  i, f, idx, len: Integer;
  w: PWord;
begin
  CompileBuffer[CompilePtr] := pExit;
  Inc(CompilePtr);
  len := CompilePtr - startIdx;

  GetMem(CodeArray, len * SizeOf(PWord));
  for i := 0 to len - 1 do
    PPWord(PByte(CodeArray) + i * SizeOf(PWord))^ := CompileBuffer[startIdx + i];

  (* Relocate only this quotation's fixups (buffer index >= startIdx). *)
  for i := 0 to BranchFixupCount - 1 do
  begin
    f := BranchFixups[i];
    if f >= startIdx then
    begin
      idx := PtrInt(PPWord(PByte(CodeArray) + (f - startIdx) * SizeOf(PWord))^);
      PPWord(PByte(CodeArray) + (f - startIdx) * SizeOf(PWord))^ :=
        PWord(PByte(CodeArray) + (idx - startIdx) * SizeOf(PWord));
    end;
  end;

  New(w);
  w^.Name := '[:]';
  w^.Code := @OpDoCol;
  w^.Param := CodeArray;
  w^.IsImmediate := False;
  w^.IsTargetMacro := False;
  w^.BodyLen := len;
  w^.Prev := nil;
  Result := w;
end;

(* [: begin an anonymous quotation.  Works in compile or interpret mode. *)
procedure OpQuoteStart;
begin
  if QSP > High(QStack) then raise Exception.Create('quotations nested too deep');
  QStack[QSP].FixCount := BranchFixupCount;
  QStack[QSP].OuterState := State;
  QStack[QSP].SavedName := CompilingWordName;
  if State = 1 then
    QStack[QSP].Start := CompilePtr
  else
  begin
    (* Top-level quotation: start a fresh buffer and compile into it. *)
    QStack[QSP].Start := 0;
    CompilePtr := 0;
    BranchFixupCount := 0;
    State := 1;
    CompilingWordName := '[:]';  (* non-empty: skip the colon name-capture *)
  end;
  Inc(QSP);
end;

(* ;] end the quotation: lift it out and either compile a push of its xt (in a
   definition) or push the xt now (at the top level). *)
procedure OpQuoteEnd;
var
  anon: PWord;
  startIdx: Integer;
  ValPtr: PForthValue;
begin
  if QSP = 0 then raise Exception.Create(';] without [:');
  Dec(QSP);
  startIdx := QStack[QSP].Start;
  anon := FinishQuotation(startIdx);
  BranchFixupCount := QStack[QSP].FixCount;
  CompilePtr := startIdx;
  State := QStack[QSP].OuterState;
  CompilingWordName := QStack[QSP].SavedName;
  if State = 1 then
  begin
    New(ValPtr);
    ValPtr^ := MakeCodeAddr(anon);
    CompileBuffer[CompilePtr] := pLit; Inc(CompilePtr);
    CompileBuffer[CompilePtr] := PWord(ValPtr); Inc(CompilePtr);
  end
  else
    PushD(MakeCodeAddr(anon));
end;

(* Control-flow marks live on the data stack, which is free during compilation.
   This lets CASE/OF/ENDOF (immediate colon words) run IF/ELSE/THEN semantics
   via POSTPONE: their marks must survive the colon word's own return, and the
   return stack is in use by the engine for that. *)
procedure OpIf;
begin
  if State <> 1 then raise Exception.Create('IF only allowed in compilation mode');
  CompileBuffer[CompilePtr] := p0Branch; Inc(CompilePtr);
  PushD(MakeInt(CompilePtr));   (* remember the target cell to patch *)
  EmitBranchTarget(0);          (* placeholder, resolved by ELSE/THEN *)
end;

procedure OpElse;
var
  v: TForthValue;
  IfCell: Integer;
begin
  if State <> 1 then raise Exception.Create('ELSE only allowed in compilation mode');
  CompileBuffer[CompilePtr] := pBranch; Inc(CompilePtr);
  v := PopD; IfCell := v.IntVal;
  PushD(MakeInt(CompilePtr));   (* the ELSE branch cell, patched by THEN *)
  EmitBranchTarget(0);
  (* IF's false branch lands at the start of the ELSE part *)
  CompileBuffer[IfCell] := PWord(PtrInt(CompilePtr));
end;

procedure OpThen;
var
  v: TForthValue;
begin
  if State <> 1 then raise Exception.Create('THEN only allowed in compilation mode');
  v := PopD;
  CompileBuffer[v.IntVal] := PWord(PtrInt(CompilePtr));
end;

(* BEGIN ... WHILE ... REPEAT: a pre-test loop.  Marks live on the data stack,
   like IF/ELSE/THEN. *)
procedure OpBegin;
begin
  if State <> 1 then raise Exception.Create('BEGIN only allowed in compilation mode');
  PushD(MakeInt(CompilePtr));   (* loop top *)
end;

procedure OpWhile;
begin
  if State <> 1 then raise Exception.Create('WHILE only allowed in compilation mode');
  CompileBuffer[CompilePtr] := p0Branch; Inc(CompilePtr);
  PushD(MakeInt(CompilePtr));   (* forward ref to the loop exit, kept above top *)
  EmitBranchTarget(0);
end;

procedure OpRepeat;
var
  fref, top: Integer;
begin
  if State <> 1 then raise Exception.Create('REPEAT only allowed in compilation mode');
  CompileBuffer[CompilePtr] := pBranch; Inc(CompilePtr);
  fref := PopD.IntVal;          (* WHILE's exit cell *)
  top := PopD.IntVal;           (* BEGIN's loop top *)
  EmitBranchTarget(top);        (* branch back to the top *)
  CompileBuffer[fref] := PWord(PtrInt(CompilePtr)); (* WHILE exits to here *)
end;

(* BEGIN ... flag UNTIL : the post-test loop. UNTIL compiles a conditional
   backward branch, so control loops to BEGIN's top while the flag is false and
   falls through when it is true. *)
procedure OpUntil;
var
  top: Integer;
begin
  if State <> 1 then raise Exception.Create('UNTIL only allowed in compilation mode');
  CompileBuffer[CompilePtr] := p0Branch; Inc(CompilePtr);
  top := PopD.IntVal;           (* BEGIN's loop top *)
  EmitBranchTarget(top);
end;

(* IMMEDIATE: mark the most recently defined word so it runs during
   compilation rather than being compiled as a call. *)
procedure OpImmediate;
begin
  if CurrentWordList^.Head <> nil then
    CurrentWordList^.Head^.IsImmediate := True;
end;

(* TMACRO: mark the most recently defined word as a target macro, so it runs
   during target compilation (inside T: ... ;) to emit target code, instead of
   being rejected as an unknown target word. *)
procedure OpTargetMacro;
begin
  if CurrentWordList^.Head <> nil then
    CurrentWordList^.Head^.IsTargetMacro := True;
end;

(* (RUN-IMM): the compiled behaviour of POSTPONE for an immediate word.  The
   next cell holds the target word; run its compilation semantics now. *)
procedure OpRunImm;
var
  tw: PWord;
begin
  tw := PWord(IP^); Inc(IP);
  W := tw;
  tw^.Code();
end;

(* (COMP-WORD): the compiled behaviour of POSTPONE for a plain word.  The next
   cell holds the target word; append a call to it to the current definition. *)
procedure OpCompWord;
var
  tw: PWord;
begin
  tw := PWord(IP^); Inc(IP);
  CompileBuffer[CompilePtr] := tw; Inc(CompilePtr);
end;

(* POSTPONE <name>: defer <name>'s compilation.  For an immediate word, emit
   (RUN-IMM) + the word so its semantics run when the enclosing word executes;
   for a plain word, emit (COMP-WORD) + the word so a call is compiled then. *)
procedure OpPostpone;
var
  nm: ShortString;
  w: PWord;
begin
  if State <> 1 then raise Exception.Create('POSTPONE only allowed in compilation mode');
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('POSTPONE requires a word name');
  w := FindWord(nm);
  if w = nil then raise Exception.Create('POSTPONE: unknown word ' + nm);
  if w^.IsImmediate then
    CompileBuffer[CompilePtr] := pRunImm
  else
    CompileBuffer[CompilePtr] := pCompWord;
  Inc(CompilePtr);
  CompileBuffer[CompilePtr] := w; Inc(CompilePtr);
end;

procedure OpCompDo;
begin
  if State <> 1 then raise Exception.Create('DO only allowed in compilation mode');
  CompileBuffer[CompilePtr] := pDo; Inc(CompilePtr);
  PushR(MakeInt(CompilePtr));   (* loop top: first cell of the body *)
end;

procedure OpCompLoop;
var
  v: TForthValue;
begin
  if State <> 1 then raise Exception.Create('LOOP only allowed in compilation mode');
  CompileBuffer[CompilePtr] := pLoop; Inc(CompilePtr);
  v := PopR;
  EmitBranchTarget(v.IntVal);   (* branch back to the loop top *)
end;

(* --- Debugging & Inspection --- *)

procedure OpInspectStack; (* .TYPES ( -- ) *)
var
  i: Integer;
  TypeName: ShortString;
begin
  WriteLn(EngineOut, '--- DATA STACK INSPECTION ---');
  WriteLn(EngineOut, 'Depth (DSP): ', DSP);

  if DSP = 0 then
  begin
    WriteLn(EngineOut, '<empty>');
    Exit;
  end;

  for i := DSP downto 1 do
  begin
    case DStack[i].VType of
      ftInteger:  TypeName := 'ftInteger ';
      ftDouble:   TypeName := 'ftDouble  ';
      ftReal:     TypeName := 'ftReal    ';
      ftString:   TypeName := 'ftString  ';
      ftCodeAddr: TypeName := 'ftCodeAddr';
      ftDataAddr: TypeName := 'ftDataAddr';
    else
      TypeName := 'ftUnknown ';
    end;

    Write(EngineOut, 'Slot [', i:2, '] @ $', IntToHex(PtruInt(@DStack[i]), 8),
          ' | Type: ', TypeName, ' | Value: ');

    case DStack[i].VType of
      ftInteger:  WriteLn(EngineOut, DStack[i].IntVal);
      ftDouble:   WriteLn(EngineOut, DStack[i].DIntVal);
      ftReal:     WriteLn(EngineOut, DStack[i].RealVal:0:4);
      ftString:
        if DStack[i].StrPtr <> nil then
          WriteLn(EngineOut, '"', DStack[i].StrPtr^, '" (Ptr: $', IntToHex(PtruInt(DStack[i].StrPtr), 8), ')')
        else
          WriteLn(EngineOut, '<nil>');
      ftCodeAddr: WriteLn(EngineOut, 'CodePtr: $', IntToHex(PtruInt(DStack[i].CodeAddr), 8));
      ftDataAddr: WriteLn(EngineOut, 'HeapOffset: $', IntToHex(DStack[i].DataAddr, 4));
    end;
  end;
  WriteLn(EngineOut, '-----------------------------');
end;

procedure OpWords; (* WORDS ( "prefix" -- )  prefix is optional *)
var
  i, WordCount, ListCount: Integer;
  curr: PWord;
  wl: PWordList;
  FilterPrefix: ShortString;
  MatchesFilter: Boolean;
begin
  WordCount := 0;
  ListCount := 0;

  (* An optional prefix token following WORDS restricts the listing. *)
  FilterPrefix := UpperCase(NextRawToken);

  WriteLn(EngineOut, '=== SEARCH ORDER DICTIONARY DUMP ===');
  if FilterPrefix <> '' then
    WriteLn(EngineOut, 'Filter: Words starting with "', FilterPrefix, '"')
  else
    WriteLn(EngineOut, 'Filter: None (All words)');

  for i := 1 to SearchOrderCount do
  begin
    wl := SearchOrder[i];
    if wl <> nil then
    begin
      Inc(ListCount);
      WriteLn(EngineOut);
      WriteLn(EngineOut, '[Wordlist: ', wl^.Name, ']');

      curr := wl^.Head;
      if curr = nil then
        WriteLn(EngineOut, '  <empty>')
      else
      begin
        Write(EngineOut, '  ');
        while curr <> nil do
        begin
          MatchesFilter := (FilterPrefix = '') or
                           (Copy(curr^.Name, 1, Length(FilterPrefix)) = FilterPrefix);
          if MatchesFilter then
          begin
            Inc(WordCount);
            if curr^.IsImmediate then
              Write(EngineOut, curr^.Name, '[imm] ')
            else
              Write(EngineOut, curr^.Name, ' ');
          end;
          curr := curr^.Prev;
        end;
        WriteLn(EngineOut);
      end;
    end;
  end;

  WriteLn(EngineOut);
  WriteLn(EngineOut, 'Total: ', WordCount, ' matching words across ', ListCount, ' wordlists.');
  WriteLn(EngineOut, '====================================');
end;

(* Print Count bytes starting at StartAddr of the byte array at Base as a
   16-byte-aligned hex-and-ASCII grid.  Shared by DUMP and .THEAP. *)
procedure HexDump(Base: PByte; StartAddr, Count: Integer);
var
  EndAddr, RowStart, i: Integer;
  b: Byte;
  AsciiStr: ShortString;
begin
  if Count <= 0 then Exit;
  EndAddr := StartAddr + Count;
  RowStart := StartAddr - (StartAddr mod 16);
  while RowStart < EndAddr do
  begin
    Write(EngineOut, '$', IntToHex(RowStart, 4), ': ');
    AsciiStr := '';
    for i := 0 to 15 do
    begin
      if (RowStart + i >= StartAddr) and (RowStart + i < EndAddr) then
      begin
        b := Base[RowStart + i];
        Write(EngineOut, IntToHex(b, 2), ' ');
        if (b >= 32) and (b <= 126) then
          AsciiStr := AsciiStr + Char(b)
        else
          AsciiStr := AsciiStr + '.';
      end
      else
      begin
        Write(EngineOut, '   ');
        AsciiStr := AsciiStr + ' ';
      end;
      if i = 7 then Write(EngineOut, ' ');
    end;
    WriteLn(EngineOut, '| ', AsciiStr);
    Inc(RowStart, 16);
  end;
end;

procedure OpDump; (* DUMP ( addr count -- ) *)
var
  vCount, vAddr: TForthValue;
  StartAddr, Count: Integer;
begin
  vCount := PopD;
  vAddr := PopD;

  if vCount.VType <> ftInteger then
  begin
    FreeValue(vCount); FreeValue(vAddr);
    raise Exception.Create('DUMP requires integer byte count');
  end;

  if vAddr.VType = ftDataAddr then
    StartAddr := vAddr.DataAddr
  else if vAddr.VType = ftInteger then
    StartAddr := vAddr.IntVal
  else
  begin
    FreeValue(vCount); FreeValue(vAddr);
    raise Exception.Create('DUMP requires DataAddr or integer offset');
  end;

  Count := vCount.IntVal;
  FreeValue(vCount);
  FreeValue(vAddr);

  if (StartAddr < 0) or (StartAddr >= HEAP_SIZE) then
    raise Exception.Create('Heap address out of bounds');

  if StartAddr + Count > HEAP_SIZE then
    Count := HEAP_SIZE - StartAddr;

  WriteLn(EngineOut, '=== HEAP DUMP ($', IntToHex(StartAddr, 4), ' - ', Count, ' bytes) ===');
  HexDump(@Heap[0], StartAddr, Count);
  WriteLn(EngineOut, '=========================================');
end;

procedure OpInspectReturnStack; (* .RTYPES ( -- ) *)
var
  i: Integer;
  TypeName: ShortString;
  RawAddr: PtruInt;
begin
  WriteLn(EngineOut, '=== RETURN STACK INSPECTION ===');
  WriteLn(EngineOut, 'R-Depth (RSP): ', RSP);

  if RSP = 0 then
  begin
    WriteLn(EngineOut, '<empty>');
    WriteLn(EngineOut, '===============================');
    Exit;
  end;

  for i := RSP downto 1 do
  begin
    RawAddr := PtruInt(@RStack[i]);

    case RStack[i].VType of
      ftInteger:
        if RStack[i].IntVal = CATCH_MARKER then
          TypeName := '[CATCH FRAME]'
        else
          TypeName := 'ftInteger   ';
      ftCodeAddr: TypeName := 'ftCodeAddr  ';
      ftDataAddr: TypeName := 'ftDataAddr  ';
    else
      TypeName := 'ftUnknown   ';
    end;

    Write(EngineOut, 'RSlot [', i:2, '] @ $', IntToHex(RawAddr, 8), ' | Type: ', TypeName, ' | Value: ');

    case RStack[i].VType of
      ftInteger:
        if RStack[i].IntVal = CATCH_MARKER then
          WriteLn(EngineOut, 'Sentinel [CATCH Active]')
        else
          WriteLn(EngineOut, RStack[i].IntVal);
      ftCodeAddr: WriteLn(EngineOut, 'CodePtr: $', IntToHex(PtruInt(RStack[i].CodeAddr), 8));
      ftDataAddr: WriteLn(EngineOut, 'HeapOffset: $', IntToHex(RStack[i].DataAddr, 4));
    else
      WriteLn(EngineOut, '<raw value>');
    end;
  end;
  WriteLn(EngineOut, '===============================');
end;

(* --- Comments --- *)

procedure OpLineComment; (* \ ... end of line *)
begin
  ParseIndex := ParseCount;
end;

procedure OpParenComment; (* ( ... ) with balanced nesting *)
var
  Token: ShortString;
  depth, k: Integer;
begin
  (* The opening ( was already consumed, so start one level deep and track nesting
     so a compound type comment like ( ( Addr a ) Int -- a ) is skipped whole,
     not cut off at the first inner ). Paren characters are counted wherever they
     fall in a token, so both spaced and glued forms balance. *)
  depth := 1;
  repeat
    Token := NextRawToken;
    if Token = '' then Break;
    for k := 1 to Length(Token) do
      if Token[k] = '(' then Inc(depth)
      else if Token[k] = ')' then Dec(depth);
  until depth <= 0;
end;

(* --- Text Editor --- *)

procedure OpEditClear; (* CLEAR ( -- ) *)
var
  i: Integer;
begin
  for i := 1 to MAX_EDITOR_LINES do
    EdBuffer.Lines[i] := '';
  EdBuffer.LineCount := 0;
  WriteLn(EngineOut, 'Editor buffer cleared.');
end;

procedure OpEditAppend; (* APPEND ( text-str -- ) *)
var
  v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftString then
  begin
    FreeValue(v);
    raise Exception.Create('APPEND requires a string argument');
  end;

  if EdBuffer.LineCount >= MAX_EDITOR_LINES then
  begin
    FreeValue(v);
    raise Exception.Create('Editor buffer full');
  end;

  Inc(EdBuffer.LineCount);
  if v.StrPtr <> nil then
    EdBuffer.Lines[EdBuffer.LineCount] := v.StrPtr^
  else
    EdBuffer.Lines[EdBuffer.LineCount] := '';

  FreeValue(v);
end;

procedure OpEditList; (* LIST ( -- ) *)
var
  i: Integer;
begin
  WriteLn(EngineOut, '=== EDITOR BUFFER (', EdBuffer.LineCount, ' lines) ===');
  if EdBuffer.LineCount = 0 then
    WriteLn(EngineOut, '<empty>')
  else
    for i := 1 to EdBuffer.LineCount do
      WriteLn(EngineOut, i:3, ': ', EdBuffer.Lines[i]);
  WriteLn(EngineOut, '================================');
end;

procedure OpEditDelete; (* DELETE-LINE ( line-num -- ) *)
var
  v: TForthValue;
  TargetLine, i: Integer;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('DELETE-LINE requires line number');
  end;

  TargetLine := v.IntVal;
  FreeValue(v);

  if (TargetLine < 1) or (TargetLine > EdBuffer.LineCount) then
    raise Exception.Create('Line number out of range');

  for i := TargetLine to EdBuffer.LineCount - 1 do
    EdBuffer.Lines[i] := EdBuffer.Lines[i + 1];

  EdBuffer.Lines[EdBuffer.LineCount] := '';
  Dec(EdBuffer.LineCount);
  WriteLn(EngineOut, 'Line ', TargetLine, ' deleted.');
end;

procedure OpEditInsert; (* INSERT-LINE ( line-num text-str -- ) *)
var
  vText, vLine: TForthValue;
  TargetLine, i: Integer;
  InsertText: ShortString;
begin
  vText := PopD;
  vLine := PopD;

  if vLine.VType <> ftInteger then
  begin
    FreeValue(vText); FreeValue(vLine);
    raise Exception.Create('INSERT-LINE requires integer line number first');
  end;

  TargetLine := vLine.IntVal;
  FreeValue(vLine);

  if vText.VType = ftString then
  begin
    if vText.StrPtr <> nil then InsertText := vText.StrPtr^ else InsertText := '';
    FreeValue(vText);
  end
  else
  begin
    FreeValue(vText);
    raise Exception.Create('INSERT-LINE requires string content');
  end;

  if EdBuffer.LineCount >= MAX_EDITOR_LINES then
    raise Exception.Create('Editor buffer full');

  if (TargetLine < 1) or (TargetLine > EdBuffer.LineCount + 1) then
    raise Exception.Create('Target line number out of valid range');

  (* Shift existing lines down to make room, then place the new line. *)
  for i := EdBuffer.LineCount downto TargetLine do
    EdBuffer.Lines[i + 1] := EdBuffer.Lines[i];

  EdBuffer.Lines[TargetLine] := InsertText;
  Inc(EdBuffer.LineCount);

  WriteLn(EngineOut, 'Inserted line at position ', TargetLine, '.');
end;

procedure OpEditRun; (* RUN ( -- )  compile and execute the buffer *)
var
  i: Integer;
begin
  if EdBuffer.LineCount = 0 then
  begin
    WriteLn(EngineOut, 'Nothing to run: buffer empty.');
    Exit;
  end;

  WriteLn(EngineOut, '--- Executing Buffer ---');
  for i := 1 to EdBuffer.LineCount do
    if Trim(EdBuffer.Lines[i]) <> '' then
      ProcessLine(EdBuffer.Lines[i]);
  WriteLn(EngineOut, '--- Execution Complete ---');
end;

procedure OpEditSave; (* SAVE-BUF ( filename-str -- ) or SAVE-BUF <name> *)
var
  FileName: ShortString;
  F: TextFile;
  i: Integer;
begin
  FileName := FileNameArg;
  if Trim(FileName) = '' then
    raise Exception.Create('SAVE-BUF requires a filename');

  AssignFile(F, FileName);
  {$I-} Rewrite(F); {$I+}
  if IOResult <> 0 then
    raise Exception.Create('Failed to create file: ' + FileName);

  try
    for i := 1 to EdBuffer.LineCount do
      WriteLn(F, EdBuffer.Lines[i]);
  finally
    CloseFile(F);
  end;

  WriteLn(EngineOut, 'Saved ', EdBuffer.LineCount, ' line(s) to "', FileName, '".');
end;

procedure OpEditLoad; (* LOAD-BUF ( filename-str -- ) or LOAD-BUF <name> *)
var
  FileName: ShortString;
  F: TextFile;
  LineStr: String;
  i: Integer;
begin
  FileName := FileNameArg;
  if Trim(FileName) = '' then
    raise Exception.Create('LOAD-BUF requires a filename');

  if not FileExists(FileName) then
    raise Exception.Create('File not found: ' + FileName);

  AssignFile(F, FileName);
  {$I-} Reset(F); {$I+}
  if IOResult <> 0 then
    raise Exception.Create('Failed to open file: ' + FileName);

  for i := 1 to MAX_EDITOR_LINES do
    EdBuffer.Lines[i] := '';
  EdBuffer.LineCount := 0;

  try
    while not Eof(F) and (EdBuffer.LineCount < MAX_EDITOR_LINES) do
    begin
      ReadLn(F, LineStr);
      Inc(EdBuffer.LineCount);
      EdBuffer.Lines[EdBuffer.LineCount] := LineStr;
    end;
  finally
    CloseFile(F);
  end;

  WriteLn(EngineOut, 'Loaded ', EdBuffer.LineCount, ' line(s) from "', FileName, '".');
end;

procedure OpEditFindReplace; (* FIND-REPLACE ( old-str new-str -- ) *)
var
  vOld, vNew: TForthValue;
  OldStr, NewStr: ShortString;
  i, MatchCount: Integer;

  (* Replace every occurrence of OldSub in S with NewSub, counting matches.
     A single forward pass avoids rescanning text just inserted. *)
  function StringReplaceAll(const S, OldSub, NewSub: ShortString): ShortString;
  var
    Res: String;
    j: Integer;
  begin
    Res := '';
    j := 1;
    while j <= Length(S) do
    begin
      if (OldSub <> '') and (Copy(S, j, Length(OldSub)) = OldSub) then
      begin
        Res := Res + NewSub;
        Inc(j, Length(OldSub));
        Inc(MatchCount);
      end
      else
      begin
        Res := Res + S[j];
        Inc(j);
      end;
    end;
    Result := Copy(Res, 1, 255);
  end;

begin
  vNew := PopD;
  vOld := PopD;

  if (vOld.VType <> ftString) or (vNew.VType <> ftString) then
  begin
    FreeValue(vOld); FreeValue(vNew);
    raise Exception.Create('FIND-REPLACE requires two string arguments');
  end;

  if vOld.StrPtr <> nil then OldStr := vOld.StrPtr^ else OldStr := '';
  if vNew.StrPtr <> nil then NewStr := vNew.StrPtr^ else NewStr := '';
  FreeValue(vOld);
  FreeValue(vNew);

  if OldStr = '' then
    raise Exception.Create('Search target string cannot be empty');

  MatchCount := 0;
  for i := 1 to EdBuffer.LineCount do
    EdBuffer.Lines[i] := StringReplaceAll(EdBuffer.Lines[i], OldStr, NewStr);

  WriteLn(EngineOut, 'Replaced ', MatchCount, ' occurrence(s) of "', OldStr, '" with "', NewStr, '".');
end;

procedure OpEditMode; (* EDIT ( -- )  interactive multi-line entry *)
var
  LineInput: String;
begin
  WriteLn(EngineOut, '--- Interactive Text Editor ---');
  WriteLn(EngineOut, 'Type lines of Forth code. Type END on a new line to finish.');
  WriteLn(EngineOut);

  while True do
  begin
    Write(EngineOut, EdBuffer.LineCount + 1:3, ': ');
    if not EngineReadLn(LineInput) then Break;
    if UpperCase(Trim(LineInput)) = 'END' then Break;

    if EdBuffer.LineCount < MAX_EDITOR_LINES then
    begin
      Inc(EdBuffer.LineCount);
      EdBuffer.Lines[EdBuffer.LineCount] := LineInput;
    end
    else
    begin
      WriteLn(EngineOut, 'Buffer full!');
      Break;
    end;
  end;
  WriteLn(EngineOut, 'Exited editor mode. Current total lines: ', EdBuffer.LineCount);
end;

(* --- Named Heap Variables --- *)

procedure RegisterHeapSymbol(const Name: ShortString; Addr, Size: Integer; ElemType: TForthType);
var
  sym: PHeapSymbol;
begin
  New(sym);
  sym^.Name := UpperCase(Name);
  sym^.Addr := Addr;
  sym^.Size := Size;
  sym^.ElemType := ElemType;
  sym^.Prev := HeapSymbols;
  HeapSymbols := sym;
end;

(* Runtime for a VARIABLE/BUFFER: word: push the address of its storage. *)
procedure OpVarRuntime;
begin
  PushD(MakeDataAddr(Integer(PtrUInt(W^.Param))));
end;

procedure OpVariable; (* VARIABLE <name> ( -- ) *)
var
  Name: ShortString;
  addr: Integer;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('VARIABLE cannot be used in compile mode');
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('VARIABLE: expected a name');

  addr := HeapPtr;
  if addr + SizeOf(Integer) > GC_BASE then
    raise Exception.Create('Out of heap for VARIABLE');
  Inc(HeapPtr, SizeOf(Integer));
  PInteger(@Heap[addr])^ := 0;

  w := AddWord(Name, @OpVarRuntime);
  w^.Param := Pointer(PtrUInt(addr));
  RegisterHeapSymbol(Name, addr, SizeOf(Integer), ftInteger);
end;

procedure OpBuffer; (* BUFFER: ( size -- ) <name> *)
var
  v: TForthValue;
  Name: ShortString;
  sz, addr: Integer;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('BUFFER: cannot be used in compile mode');
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('BUFFER: requires integer size');
  end;
  sz := v.IntVal;
  FreeValue(v);
  if sz <= 0 then raise Exception.Create('BUFFER: size must be positive');

  Name := NextRawToken;
  if Name = '' then raise Exception.Create('BUFFER: expected a name');

  addr := HeapPtr;
  if addr + sz > GC_BASE then
    raise Exception.Create('Out of heap for BUFFER:');
  Inc(HeapPtr, sz);

  w := AddWord(Name, @OpVarRuntime);
  w^.Param := Pointer(PtrUInt(addr));
  RegisterHeapSymbol(Name, addr, sz, ftInteger);
end;

(* --- Records (STRUCT / FIELD / END-STRUCT) --- *)

(* Runtime for a FIELD word: add the field's byte offset to a base address.
   ( addr -- addr+offset ).  Accepts a data address or a plain integer base. *)
procedure OpFieldRuntime;
var
  v: TForthValue;
  base: Integer;
begin
  v := PopD;
  if v.VType = ftDataAddr then base := v.DataAddr
  else if v.VType = ftInteger then base := v.IntVal
  else
  begin
    FreeValue(v);
    raise Exception.Create('field accessor requires an address');
  end;
  PushD(MakeDataAddr(base + Integer(PtrUInt(W^.Param))));
end;

(* Runtime for the END-STRUCT size word: push the record's total byte size. *)
procedure OpStructSizeRuntime;
begin
  PushD(MakeInt(Integer(PtrUInt(W^.Param))));
end;

(* STRUCT ( -- ) begin describing a record; fields start at offset 0. *)
procedure OpStruct;
begin
  if State = 1 then raise Exception.Create('STRUCT cannot be used in compile mode');
  StructOffset := 0;
end;

(* FIELD <name> ( -- ) declare a field in the aggregate currently being
   defined.  Inside OBJECT..END-OBJECT it adds an object slot and generates a
   dispatching getter .name and setter .name!.  Otherwise it is the byte-offset
   record accessor used by STRUCT..END-STRUCT. *)
procedure OpField;
var
  Name, UName: ShortString;
  w, getter, setter: PWord;
  slot: Integer;
begin
  if State = 1 then raise Exception.Create('FIELD cannot be used in compile mode');
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('FIELD: expected a name');

  if CurObjType >= 0 then
  begin
    (* Object field: slot in the value-cell store, exposed as getter/setter
       methods that dispatch on the receiver type. *)
    UName := UpperCase(Name);
    slot := ObjTypes[CurObjType].SlotCount;
    Inc(ObjTypes[CurObjType].SlotCount);

    New(getter);
    getter^.Name := UName;
    getter^.Code := @OpFieldGet;
    getter^.Param := Pointer(PtrUInt(slot));
    getter^.IsImmediate := False;
    getter^.IsTargetMacro := False;
    getter^.Prev := nil;
    RegisterMethod(CurObjType, UName, getter);

    New(setter);
    setter^.Name := UName + '!';
    setter^.Code := @OpFieldSet;
    setter^.Param := Pointer(PtrUInt(slot));
    setter^.IsImmediate := False;
    setter^.IsTargetMacro := False;
    setter^.Prev := nil;
    RegisterMethod(CurObjType, UName + '!', setter);
    Exit;
  end;

  w := AddWord(Name, @OpFieldRuntime);
  w^.Param := Pointer(PtrUInt(StructOffset));
  Inc(StructOffset, SizeOf(Integer));
end;

(* END-STRUCT <name> ( -- ) define <name> as a constant pushing the record
   size, for use with ALLOC. *)
procedure OpEndStruct;
var
  Name: ShortString;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('END-STRUCT cannot be used in compile mode');
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('END-STRUCT: expected a name');
  w := AddWord(Name, @OpStructSizeRuntime);
  w^.Param := Pointer(PtrUInt(StructOffset));
end;

(* --- Object system (v1 dynamic) --- *)

function FindObjType(const Name: ShortString): Integer;
var
  i: Integer;
  U: ShortString;
begin
  U := UpperCase(Name);
  for i := 0 to High(ObjTypes) do
    if ObjTypes[i].TName = U then Exit(i);
  Result := -1;
end;

function FindSelectorIndex(const Name: ShortString): Integer;
var
  i: Integer;
  U: ShortString;
begin
  U := UpperCase(Name);
  for i := 0 to High(Selectors) do
    if Selectors[i].SName = U then Exit(i);
  Result := -1;
end;

(* Find a selector by name, creating it (and its single dispatching dictionary
   word) if it does not exist yet.  Returns the selector index. *)
function EnsureSelector(const Name: ShortString): Integer;
var
  idx: Integer;
  w: PWord;
begin
  idx := FindSelectorIndex(Name);
  if idx >= 0 then Exit(idx);
  idx := Length(Selectors);
  SetLength(Selectors, idx + 1);
  Selectors[idx].SName := UpperCase(Name);
  SetLength(Selectors[idx].Entries, 0);
  w := AddWord(Name, @OpDispatch);
  w^.Param := Pointer(PtrUInt(idx));
  Result := idx;
end;

(* Attach Impl as the implementation of Sel for TypeId, replacing any existing
   entry for that exact type. *)
procedure RegisterMethod(TypeId: Integer; const Sel: ShortString; Impl: PWord);
var
  sidx, i, n: Integer;
begin
  sidx := EnsureSelector(Sel);
  for i := 0 to High(Selectors[sidx].Entries) do
    if Selectors[sidx].Entries[i].TypeId = TypeId then
    begin
      Selectors[sidx].Entries[i].Impl := Impl;
      Exit;
    end;
  n := Length(Selectors[sidx].Entries);
  SetLength(Selectors[sidx].Entries, n + 1);
  Selectors[sidx].Entries[n].TypeId := TypeId;
  Selectors[sidx].Entries[n].Impl := Impl;
end;

(* Resolve a selector for a type, walking up the parent chain. *)
function FindMethod(SelIdx, TypeId: Integer): PWord;
var
  i, t: Integer;
begin
  t := TypeId;
  while t >= 0 do
  begin
    for i := 0 to High(Selectors[SelIdx].Entries) do
      if Selectors[SelIdx].Entries[i].TypeId = t then
        Exit(Selectors[SelIdx].Entries[i].Impl);
    t := ObjTypes[t].Parent;
  end;
  Result := nil;
end;

(* Run a resolved method implementation, the same way EXECUTE runs an xt: a
   colon body threads through the engine, a primitive is called directly. *)
procedure RunMethodImpl(Impl: PWord);
begin
  if Impl^.Code = @OpDoCol then
  begin
    PushR(MakeCodeAddr(IP));
    IP := PPWord(Impl^.Param);
  end
  else
  begin
    W := Impl;
    Impl^.Code();
  end;
end;

(* Field getter primitive: ( obj -- value ).  Slot index is in W^.Param. *)
procedure OpFieldGet;
var
  obj: TForthValue;
  base, offset: Integer;
begin
  obj := PopD;
  if obj.VType <> ftObject then raise Exception.Create('field read: receiver is not an object');
  base := ValidateObj(obj, 'field read');
  offset := Integer(PtrUInt(W^.Param));
  if (offset < 0) or (offset >= ObjSlots[base].Size) then
    raise Exception.Create('field read: field out of range');
  PushD(CloneValue(ObjStore[base + offset]));
end;

(* Field setter primitive: ( value obj -- ). *)
procedure OpFieldSet;
var
  obj, val: TForthValue;
  base, offset: Integer;
begin
  obj := PopD;
  val := PopD;
  if obj.VType <> ftObject then
  begin
    FreeValue(val);
    raise Exception.Create('field write: receiver is not an object');
  end;
  try
    base := ValidateObj(obj, 'field write');
    offset := Integer(PtrUInt(W^.Param));
    if (offset < 0) or (offset >= ObjSlots[base].Size) then
      raise Exception.Create('field write: field out of range');
  except
    FreeValue(val);
    raise;
  end;
  FreeValue(ObjStore[base + offset]);
  ObjStore[base + offset] := CloneValue(val);
  FreeValue(val);
end;

(* Runtime for a type name word: push the type id so NEW can consume it. *)
procedure OpTypeRuntime;
begin
  PushD(MakeInt(Integer(PtrUInt(W^.Param))));
end;

(* Dispatch a selector on the top-of-stack object. *)
procedure OpDispatch;
var
  sidx, tid: Integer;
  impl: PWord;
begin
  sidx := Integer(PtrUInt(W^.Param));
  if DSP < 1 then raise Exception.Create('method ' + Selectors[sidx].SName + ': empty stack');
  if DStack[DSP].VType <> ftObject then
    raise Exception.Create('method ' + Selectors[sidx].SName + ': receiver is not an object');
  ValidateObj(DStack[DSP], 'method ' + Selectors[sidx].SName);
  tid := DStack[DSP].ObjType;
  impl := FindMethod(sidx, tid);
  if impl = nil then
    raise Exception.Create('no method ' + Selectors[sidx].SName + ' for ' + ObjTypes[tid].TName);
  RunMethodImpl(impl);
end;

(* --- Generic vectors (Vector a) --- *)

(* Pop a vector handle and return its store index, checking it is really a vector
   and the handle is in range. The checker already guarantees the type, so this
   only guards against a corrupt handle. *)
function PopVec(const op: ShortString): Integer;
var v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftVector then raise Exception.Create(op + ': not a vector');
  if (v.VecIndex < 0) or (v.VecIndex > High(VecStore)) then
    raise Exception.Create(op + ': bad vector handle');
  Result := v.VecIndex;
end;

procedure OpVecNew; (* VEC-NEW ( -- vec ) *)
begin
  PushD(MakeVector);
end;

procedure OpVecPush; (* VEC-PUSH ( a vec -- ) *)
var vi: Integer; val: TForthValue;
begin
  vi := PopVec('VEC-PUSH');
  val := PopD;                 (* ownership moves into the vector *)
  with VecStore[vi] do
  begin
    if Len >= Length(Items) then SetLength(Items, 8 + Length(Items) * 2);
    Items[Len] := val;
    Inc(Len);
  end;
end;

procedure OpVecAt; (* VEC-AT ( vec Int -- a ) *)
var vi, idx: Integer; iv: TForthValue;
begin
  iv := PopD;                  (* index on top *)
  vi := PopVec('VEC-AT');
  idx := iv.IntVal;
  with VecStore[vi] do
  begin
    if (idx < 0) or (idx >= Len) then raise Exception.Create('VEC-AT: index out of range');
    PushD(CloneValue(Items[idx]));
  end;
end;

procedure OpVecSet; (* VEC-SET ( vec Int a -- ) *)
var vi, idx: Integer; val, iv: TForthValue;
begin
  val := PopD;                 (* value on top *)
  iv := PopD;                  (* then index *)
  vi := PopVec('VEC-SET');
  idx := iv.IntVal;
  with VecStore[vi] do
  begin
    if (idx < 0) or (idx >= Len) then
    begin
      FreeValue(val);
      raise Exception.Create('VEC-SET: index out of range');
    end;
    FreeValue(Items[idx]);
    Items[idx] := val;         (* ownership moves in *)
  end;
end;

procedure OpVecLen; (* VEC-LEN ( vec -- Int ) *)
var vi: Integer;
begin
  vi := PopVec('VEC-LEN');
  PushD(MakeInt(VecStore[vi].Len));
end;

procedure OpVecPop; (* VEC-POP ( vec -- a ) *)
var vi: Integer; r: TForthValue;
begin
  vi := PopVec('VEC-POP');
  with VecStore[vi] do
  begin
    if Len <= 0 then raise Exception.Create('VEC-POP: empty vector');
    Dec(Len);
    r := Items[Len];             (* ownership moves out to the stack *)
    Items[Len] := MakeInt(0);    (* clear slot so a later VEC-PUSH won't leak *)
    PushD(r);
  end;
end;

procedure OpVecEach; (* VEC-EACH ( vec quot -- ) : run quot once per element *)
var vq: TForthValue; q: PWord; vi, i: Integer;
begin
  vq := PopD;                    (* quotation on top *)
  if vq.VType <> ftCodeAddr then
    raise Exception.Create('VEC-EACH: not a quotation');
  vi := PopVec('VEC-EACH');
  q := PWord(vq.CodeAddr);
  for i := 0 to VecStore[vi].Len - 1 do
  begin
    PushD(CloneValue(VecStore[vi].Items[i]));
    RunXtContained(q);
  end;
end;

(* SUPER <selector> : inside a method body, compile a direct call to the parent
   type's implementation of <selector>, bypassing this type's override. Static,
   like Smalltalk super: it binds to the parent of the type being defined, not
   the receiver's dynamic type, and resolves at compile time. *)
procedure OpSuper;
var
  sel: ShortString;
  sidx, parent, tid: Integer;
  impl: PWord;
begin
  if (State <> 1) or not CompilingMethod then
    raise Exception.Create('SUPER is only valid in a method body');
  tid := CompMethodType;
  parent := ObjTypes[tid].Parent;
  if parent < 0 then
    raise Exception.Create('SUPER in ' + ObjTypes[tid].TName + ': type has no parent');
  sel := NextRawToken;
  if sel = '' then raise Exception.Create('SUPER requires a selector');
  sidx := FindSelectorIndex(sel);
  if sidx < 0 then
    raise Exception.Create('SUPER: unknown selector ' + sel);
  impl := FindMethod(sidx, parent);
  if impl = nil then
    raise Exception.Create('SUPER: parent ' + ObjTypes[parent].TName + ' has no method ' + sel);
  CompileBuffer[CompilePtr] := impl; Inc(CompilePtr);
end;

(* OBJECT <name> [EXTENDS <parent>] ( -- ) begin a type; also defines <name> as
   a word pushing the type id, for NEW.  A child's slots start after the
   parent's, so parent fields keep their offsets in a child instance and a child
   handle is valid wherever a parent is expected. *)
procedure OpObjectDef;
var
  nm, t, pn: ShortString;
  w: PWord;
  tid, parent: Integer;
begin
  if State = 1 then raise Exception.Create('OBJECT cannot be used in compile mode');
  if CurObjType >= 0 then raise Exception.Create('OBJECT: already defining a type');
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('OBJECT requires a name');
  tid := Length(ObjTypes);
  SetLength(ObjTypes, tid + 1);
  ObjTypes[tid].TName := UpperCase(nm);
  ObjTypes[tid].Parent := -1;
  ObjTypes[tid].SlotCount := 0;
  ObjTypes[tid].Sealed := False;

  t := NextRawToken;
  if UpperCase(t) = 'EXTENDS' then
  begin
    pn := NextRawToken;
    if pn = '' then raise Exception.Create('OBJECT: EXTENDS requires a parent type');
    parent := FindObjType(pn);
    if parent < 0 then raise Exception.Create('OBJECT: unknown parent type ' + pn);
    ObjTypes[tid].Parent := parent;
    ObjTypes[tid].SlotCount := ObjTypes[parent].SlotCount;  (* child fields follow *)
  end
  else if t <> '' then
    Dec(ParseIndex);  (* not EXTENDS: put the token back for normal processing *)

  w := AddWord(nm, @OpTypeRuntime);
  w^.Param := Pointer(PtrUInt(tid));
  CurObjType := tid;
end;

(* END-OBJECT ( -- ) close the current type. *)
procedure OpEndObject;
begin
  if CurObjType < 0 then raise Exception.Create('END-OBJECT without OBJECT');
  CurObjType := -1;
end;

(* Allocate a run of `slots` cells, reusing a reclaimed block of the same size
   if one is on the free list, otherwise extending the store. *)
function AllocObjBlock(slots, tid: Integer): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := 0 to High(ObjFreeList) do
    if ObjFreeList[i].Size = slots then
    begin
      Result := ObjFreeList[i].Base;
      ObjFreeList[i] := ObjFreeList[High(ObjFreeList)];
      SetLength(ObjFreeList, Length(ObjFreeList) - 1);
      Break;
    end;
  if Result < 0 then
  begin
    if ObjStorePtr + slots > OBJ_STORE_SIZE then raise Exception.Create('object store full');
    Result := ObjStorePtr;
    Inc(ObjStorePtr, slots);
  end;
  (* Mark the block live. Gen carries over from any prior life of this base, so
     an old handle to it no longer validates. *)
  ObjSlots[Result].Live := True;
  ObjSlots[Result].Size := slots;
  ObjSlots[Result].Tid := tid;
end;

(* NEW ( typeid -- obj ) allocate a zeroed instance in the object store.  If the
   type (or an ancestor) defines an .init method, run it as ( args ... obj -- obj )
   so a constructor can take arguments from below the new object. *)
procedure OpNew;
var
  v: TForthValue;
  tid, base, i, slots, sidx: Integer;
  impl: PWord;
begin
  v := PopD;
  if v.VType <> ftInteger then raise Exception.Create('NEW requires a type');
  tid := v.IntVal;
  if (tid < 0) or (tid > High(ObjTypes)) then raise Exception.Create('NEW: unknown type');
  slots := ObjTypes[tid].SlotCount;
  base := AllocObjBlock(slots, tid);
  for i := 0 to slots - 1 do ObjStore[base + i] := MakeInt(0);
  PushD(MakeObject(tid, EncodeObjIndex(base)));

  sidx := FindSelectorIndex('.INIT');
  if sidx >= 0 then
  begin
    impl := FindMethod(sidx, tid);
    if impl <> nil then RunMethodImpl(impl);
  end;
end;

(* COPY ( obj -- obj2 ) make a fresh instance of the same type and clone each
   slot into it.  One level deep: string fields are copied, but a field holding
   another object is copied by handle (the two instances then share it). *)
procedure OpCopy;
var
  v: TForthValue;
  tid, base, newBase, i, slots: Integer;
begin
  v := PopD;
  if v.VType <> ftObject then
  begin
    FreeValue(v);
    raise Exception.Create('COPY requires an object');
  end;
  base := ValidateObj(v, 'COPY');
  tid := v.ObjType;
  slots := ObjTypes[tid].SlotCount;
  newBase := AllocObjBlock(slots, tid);
  for i := 0 to slots - 1 do
    ObjStore[newBase + i] := CloneValue(ObjStore[base + i]);
  PushD(MakeObject(tid, EncodeObjIndex(newBase)));
end;

(* DEEP-COPY ( obj -- obj2 ) clone an instance and, recursively, every object it
   holds in a field, so the result shares no mutable instance with the original.
   A visited map keyed by source base makes shared substructure stay shared in
   the copy and terminates cycles: a field that (directly or indirectly) points
   back at an instance already being copied gets the same new handle. String
   fields are duplicated; non-object fields are cloned as values. *)
procedure OpDeepCopy;
var
  visOld: array of Integer;
  visNew: array of TForthValue;
  visN: Integer;

  function DeepCopy(const src: TForthValue): TForthValue;
  var
    base, newBase, slots, tid, i, k: Integer;
    cell: TForthValue;
  begin
    base := ValidateObj(src, 'DEEP-COPY');
    for k := 0 to visN - 1 do
      if visOld[k] = base then Exit(visNew[k]);
    tid := src.ObjType;
    slots := ObjTypes[tid].SlotCount;
    newBase := AllocObjBlock(slots, tid);
    Result := MakeObject(tid, EncodeObjIndex(newBase));
    (* Record before recursing so a cycle resolves to this new handle. *)
    if visN > High(visOld) then
    begin
      SetLength(visOld, (visN + 1) * 2);
      SetLength(visNew, (visN + 1) * 2);
    end;
    visOld[visN] := base;
    visNew[visN] := Result;
    Inc(visN);
    for i := 0 to slots - 1 do
    begin
      cell := ObjStore[base + i];
      if cell.VType = ftObject then
        ObjStore[newBase + i] := DeepCopy(cell)
      else
        ObjStore[newBase + i] := CloneValue(cell);
    end;
  end;

var
  v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftObject then
  begin
    FreeValue(v);
    raise Exception.Create('DEEP-COPY requires an object');
  end;
  visN := 0;
  SetLength(visOld, 8);
  SetLength(visNew, 8);
  PushD(DeepCopy(v));
end;

(* SEALED <TYPE> ( -- ) forbid further method attachment to a type. *)
procedure OpSealed;
var
  nm: ShortString;
  tid: Integer;
begin
  if State = 1 then raise Exception.Create('SEALED cannot be used in compile mode');
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('SEALED requires a type name');
  tid := FindObjType(nm);
  if tid < 0 then raise Exception.Create('SEALED: unknown type ' + nm);
  ObjTypes[tid].Sealed := True;
end;

(* M: <TYPE> <selector> ... ; define and attach a method. *)
procedure OpMethodDef;
var
  tn, sel: ShortString;
  tid: Integer;
begin
  if State = 1 then raise Exception.Create('M: cannot be nested in a definition');
  tn := NextRawToken;
  if tn = '' then raise Exception.Create('M: requires a type name');
  tid := FindObjType(tn);
  if tid < 0 then raise Exception.Create('M: unknown type ' + tn);
  if ObjTypes[tid].Sealed then raise Exception.Create('M: type ' + tn + ' is sealed');
  sel := NextRawToken;
  if sel = '' then raise Exception.Create('M: requires a selector');
  CompilingMethod := True;
  CompMethodType := tid;
  CompMethodSel := UpperCase(sel);
  State := 1;
  CompilePtr := 0;
  BranchFixupCount := 0;
  CompilingWordName := UpperCase(sel);
  CompLocalCount := 0;
  UsesLocals := False;
  pCurrentDef := nil;
end;

procedure OpVars; (* .VARS ( -- ) *)
var
  sym: PHeapSymbol;
begin
  WriteLn(EngineOut, '=== NAMED HEAP VARIABLES ===');
  sym := HeapSymbols;
  if sym = nil then
    WriteLn(EngineOut, '  <none>')
  else
    while sym <> nil do
    begin
      WriteLn(EngineOut, '  ', sym^.Name, ' @ $', IntToHex(sym^.Addr, 4),
              ' | ', sym^.Size, ' bytes');
      sym := sym^.Prev;
    end;
  WriteLn(EngineOut, '============================');
end;

(* --- Free-List Heap Allocator --- *)

(* Format the free-list region as one large free block. *)
procedure InitHeap;
var
  FirstBlock: PBlockHeader;
begin
  FirstBlock := PBlockHeader(@Heap[GC_BASE]);
  FirstBlock^.Size := HEAP_SIZE - GC_BASE - HEADER_SIZE;
  FirstBlock^.IsFree := 1;
end;

(* Merge contiguous free blocks across the free-list region. *)
procedure CoalesceHeap;
var
  Offset: Integer;
  Curr, Next: PBlockHeader;
begin
  Offset := GC_BASE;
  while Offset < HEAP_SIZE do
  begin
    Curr := PBlockHeader(@Heap[Offset]);
    if Offset + HEADER_SIZE + Curr^.Size < HEAP_SIZE then
    begin
      Next := PBlockHeader(@Heap[Offset + HEADER_SIZE + Curr^.Size]);
      if (Curr^.IsFree = 1) and (Next^.IsFree = 1) then
      begin
        Curr^.Size := Curr^.Size + HEADER_SIZE + Next^.Size;
        Continue; (* retry coalescing from the current block *)
      end;
    end;
    Offset := Offset + HEADER_SIZE + Curr^.Size;
  end;
end;

procedure OpAlloc; (* ALLOC ( bytes -- addr )  first-fit *)
var
  vSize: TForthValue;
  RequestedSize, Offset, FoundAddr: Integer;
  Curr, NewBlock: PBlockHeader;
begin
  vSize := PopD;
  if vSize.VType <> ftInteger then
  begin
    FreeValue(vSize);
    raise Exception.Create('ALLOC requires integer size');
  end;

  RequestedSize := vSize.IntVal;
  FreeValue(vSize);
  if RequestedSize <= 0 then
    raise Exception.Create('Allocation size must be positive');

  (* Align to 4 bytes. *)
  if (RequestedSize mod 4) <> 0 then
    RequestedSize := RequestedSize + (4 - (RequestedSize mod 4));

  Offset := GC_BASE;
  FoundAddr := -1;
  while Offset < HEAP_SIZE do
  begin
    Curr := PBlockHeader(@Heap[Offset]);
    if (Curr^.IsFree = 1) and (Curr^.Size >= RequestedSize) then
    begin
      (* Split if there is room for another header plus payload. *)
      if Curr^.Size >= RequestedSize + HEADER_SIZE + 8 then
      begin
        NewBlock := PBlockHeader(@Heap[Offset + HEADER_SIZE + RequestedSize]);
        NewBlock^.Size := Curr^.Size - RequestedSize - HEADER_SIZE;
        NewBlock^.IsFree := 1;
        Curr^.Size := RequestedSize;
      end;
      Curr^.IsFree := 0;
      FoundAddr := Offset + HEADER_SIZE;
      Break;
    end;
    Offset := Offset + HEADER_SIZE + Curr^.Size;
  end;

  if FoundAddr = -1 then
    raise Exception.Create('Out of Heap Memory (Allocation Failed)');

  PushD(MakeDataAddr(FoundAddr));
end;

procedure OpFree; (* FREE ( addr -- )  or  ( obj -- ) *)
var
  vAddr: TForthValue;
  PayloadAddr, HeaderAddr: Integer;
  Header: PBlockHeader;
  slots, base, i, n: Integer;
begin
  vAddr := PopD;

  (* An object: free its slots (releasing any string values) and return the
     block to the object free list for reuse.  Lifetime is manual, but a stale
     handle is caught: the generation bumped here makes any surviving handle to
     this base fail ValidateObj, so a use-after-free raises instead of silently
     touching reused state. *)
  if vAddr.VType = ftObject then
  begin
    base := ValidateObj(vAddr, 'FREE');
    slots := ObjSlots[base].Size;
    for i := 0 to slots - 1 do
    begin
      FreeValue(ObjStore[base + i]);
      ObjStore[base + i] := MakeInt(0);
    end;
    (* Mark dead and bump the generation so any surviving handle to this base,
       including one to a future object that reuses it, fails validation. *)
    ObjSlots[base].Live := False;
    ObjSlots[base].Gen := ObjSlots[base].Gen + 1;
    n := Length(ObjFreeList);
    SetLength(ObjFreeList, n + 1);
    ObjFreeList[n].Base := base;
    ObjFreeList[n].Size := slots;
    Exit;
  end;

  if vAddr.VType <> ftDataAddr then
  begin
    FreeValue(vAddr);
    raise Exception.Create('FREE requires DataAddr');
  end;

  PayloadAddr := vAddr.DataAddr;
  HeaderAddr := PayloadAddr - HEADER_SIZE;

  if (HeaderAddr < GC_BASE) or (HeaderAddr >= HEAP_SIZE) then
    raise Exception.Create('Invalid heap pointer passed to FREE');

  Header := PBlockHeader(@Heap[HeaderAddr]);
  if Header^.IsFree = 1 then
    raise Exception.Create('Double free detected');

  Header^.IsFree := 1;
  CoalesceHeap;
end;

procedure OpHeapMap; (* .HEAPMAP ( -- ) *)
var
  Offset, BlockIdx: Integer;
  Curr: PBlockHeader;
  StatusStr: ShortString;
begin
  WriteLn(EngineOut, '=== HEAP FREE-LIST BLOCK MAP ===');
  Offset := GC_BASE;
  BlockIdx := 1;
  while Offset < HEAP_SIZE do
  begin
    Curr := PBlockHeader(@Heap[Offset]);
    if Curr^.IsFree = 1 then StatusStr := 'FREE     ' else StatusStr := 'ALLOCATED';
    WriteLn(EngineOut, 'Block #', BlockIdx:3, ' | Addr: $', IntToHex(Offset, 4),
            ' | Payload: ', Curr^.Size:5, ' bytes | Status: ', StatusStr);
    Offset := Offset + HEADER_SIZE + Curr^.Size;
    Inc(BlockIdx);
  end;
  WriteLn(EngineOut, '================================');
end;

(* --- 64x16 Block Editor --- *)

function BlockOffset(Row, Col: Integer): Integer;
begin
  Result := (Row * BLOCK_COLS) + Col;
end;

function GetBlockLine(Row: Integer): ShortString;
var
  c: Integer;
  S: ShortString;
begin
  S := '';
  for c := 0 to BLOCK_COLS - 1 do
    S := S + CurrentBlockData[BlockOffset(Row, c)];
  Result := S;
end;

procedure SetBlockLine(Row: Integer; const S: ShortString);
var
  c, Len: Integer;
begin
  Len := Length(S);
  for c := 0 to BLOCK_COLS - 1 do
  begin
    if c < Len then
      CurrentBlockData[BlockOffset(Row, c)] := S[c + 1]
    else
      CurrentBlockData[BlockOffset(Row, c)] := ' ';
  end;
end;

procedure OpBlockFile; (* BLOCK-FILE ( filename-str -- ) or BLOCK-FILE <name> *)
var
  nm: ShortString;
begin
  nm := FileNameArg;
  if nm <> '' then BlockFileName := nm;
  WriteLn(EngineOut, 'Block file target set to: ', BlockFileName);
end;

procedure OpLoadBlock; (* LOAD-BLOCK ( block-num -- ) *)
var
  v: TForthValue;
  F: File;
  TargetNum, ReadBytes: Integer;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('LOAD-BLOCK requires integer block number');
  end;

  TargetNum := v.IntVal;
  FreeValue(v);

  if not FileExists(BlockFileName) then
  begin
    FillChar(CurrentBlockData, BLOCK_SIZE, ' ');
    CurrentBlockNum := TargetNum;
    Exit;
  end;

  AssignFile(F, BlockFileName);
  {$I-} Reset(F, 1); {$I+}
  if IOResult <> 0 then
    raise Exception.Create('Failed to open block file');

  try
    Seek(F, (TargetNum - 1) * BLOCK_SIZE);
    BlockRead(F, CurrentBlockData, BLOCK_SIZE, ReadBytes);
    if ReadBytes < BLOCK_SIZE then
      FillChar(CurrentBlockData[ReadBytes], BLOCK_SIZE - ReadBytes, ' ');
  finally
    CloseFile(F);
  end;

  CurrentBlockNum := TargetNum;
end;

procedure OpSaveBlock; (* SAVE-BLOCK ( block-num -- ) *)
var
  v: TForthValue;
  F: File;
  TargetNum: Integer;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('SAVE-BLOCK requires integer block number');
  end;

  TargetNum := v.IntVal;
  FreeValue(v);

  AssignFile(F, BlockFileName);
  if FileExists(BlockFileName) then
    {$I-} Reset(F, 1) {$I+}
  else
    {$I-} Rewrite(F, 1) {$I+};

  if IOResult <> 0 then
    raise Exception.Create('Failed to write block file');

  try
    Seek(F, (TargetNum - 1) * BLOCK_SIZE);
    BlockWrite(F, CurrentBlockData, BLOCK_SIZE);
  finally
    CloseFile(F);
  end;

  WriteLn(EngineOut, 'Saved Block #', TargetNum, ' to "', BlockFileName, '".');
end;

procedure OpListBlock; (* LIST-BLOCK ( block-num -- ) *)
var
  v: TForthValue;
  TargetNum, r: Integer;
begin
  if (DSP > 0) and (DStack[DSP].VType = ftInteger) then
  begin
    v := PopD;
    TargetNum := v.IntVal;
    FreeValue(v);
    PushD(MakeInt(TargetNum));
    OpLoadBlock;
  end
  else
    TargetNum := CurrentBlockNum;

  WriteLn(EngineOut, '=== FORTH BLOCK #', TargetNum:3, ' (64x16) ===');
  for r := 0 to BLOCK_ROWS - 1 do
    WriteLn(EngineOut, r:2, ': |', GetBlockLine(r), '|');
  WriteLn(EngineOut, '==================================================================');
end;

procedure OpEditBlock; (* EDIT-BLOCK ( block-num -- )  interactive *)
var
  v: TForthValue;
  TargetNum, r: Integer;
  InputLine: String;
begin
  if (DSP > 0) and (DStack[DSP].VType = ftInteger) then
  begin
    v := PopD;
    TargetNum := v.IntVal;
    FreeValue(v);
    PushD(MakeInt(TargetNum));
    OpLoadBlock;
  end
  else
    TargetNum := CurrentBlockNum;

  WriteLn(EngineOut, #27'[2J'#27'[H'); (* clear screen via ANSI escapes *)
  WriteLn(EngineOut, '=================== VISUAL BLOCK EDITOR (BLOCK #', TargetNum:3, ') ===================');
  WriteLn(EngineOut, 'Commands: <line 0-15> <text>, or SAVE, LIST, QUIT.');
  WriteLn(EngineOut, '------------------------------------------------------------------');

  while True do
  begin
    for r := 0 to BLOCK_ROWS - 1 do
      WriteLn(EngineOut, r:2, ': |', GetBlockLine(r), '|');
    WriteLn(EngineOut, '------------------------------------------------------------------');
    Write(EngineOut, 'Block #', TargetNum, ' > ');
    if not EngineReadLn(InputLine) then Break;

    InputLine := Trim(InputLine);
    if UpperCase(InputLine) = 'QUIT' then Break;

    if UpperCase(InputLine) = 'SAVE' then
    begin
      PushD(MakeInt(TargetNum));
      OpSaveBlock;
      Continue;
    end;

    if UpperCase(InputLine) = 'LIST' then
    begin
      WriteLn(EngineOut, #27'[2J'#27'[H');
      Continue;
    end;

    if (Length(InputLine) > 0) and (InputLine[1] in ['0'..'9']) then
    begin
      r := StrToIntDef(Copy(InputLine, 1, Pos(' ', InputLine + ' ') - 1), -1);
      if (r >= 0) and (r < BLOCK_ROWS) then
      begin
        SetBlockLine(r, Copy(InputLine, Pos(' ', InputLine) + 1, 64));
        WriteLn(EngineOut, #27'[2J'#27'[H');
      end
      else
        WriteLn(EngineOut, 'Line number must be between 0 and 15.');
    end;
  end;
end;

procedure OpEvaluateBlock; (* EVAL-BLOCK ( block-num -- ) *)
var
  v: TForthValue;
  TargetNum, r: Integer;
  LineStr: ShortString;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('EVAL-BLOCK requires integer block number');
  end;

  TargetNum := v.IntVal;
  FreeValue(v);

  PushD(MakeInt(TargetNum));
  OpLoadBlock;

  WriteLn(EngineOut, '--- Evaluating Block #', TargetNum, ' ---');
  for r := 0 to BLOCK_ROWS - 1 do
  begin
    LineStr := Trim(GetBlockLine(r));
    if LineStr <> '' then
      ProcessLine(LineStr);
  end;
  WriteLn(EngineOut, '--- Block #', TargetNum, ' Evaluation Complete ---');
end;

(* --- Metacompiler (cross-compiler) --- *)

(* The metacompiler compiles Forth source into a separate token-threaded
   target image, independent of the host dictionary and stacks.  T: starts a
   target definition; while compiling, ProcessToken routes each token here so
   ordinary words (DUP, +, ...) are emitted as target opcodes and target
   colon words as calls.  RUN-TARGET executes a compiled word in the target VM
   below, seeding it from and returning results to the host data stack. *)

procedure EmitTargetCell(Val: Integer);
begin
  if TargetHeapPtr + SizeOf(Integer) > TARGET_SIZE then
    raise Exception.Create('Target image full');
  PInteger(@TargetHeap[TargetHeapPtr])^ := Val;
  Inc(TargetHeapPtr, SizeOf(Integer));
end;

procedure PatchTargetCell(Addr, Val: Integer);
begin
  if (Addr < 0) or (Addr + SizeOf(Integer) > TARGET_SIZE) then
    raise Exception.Create('Target patch address out of range');
  PInteger(@TargetHeap[Addr])^ := Val;
end;

function ReadTargetCell(Addr: Integer): Integer;
begin
  Result := PInteger(@TargetHeap[Addr])^;
end;

(* Emit a print-string instruction: opcode, length cell, the bytes, padded to
   the next cell boundary so execution resumes cell-aligned. *)
procedure EmitTargetString(const s: ShortString);
var
  i: Integer;
begin
  EmitTargetCell(TOP_PRINTSTR);
  EmitTargetCell(Length(s));
  for i := 1 to Length(s) do
  begin
    if TargetHeapPtr >= TARGET_SIZE then raise Exception.Create('Target image full');
    TargetHeap[TargetHeapPtr] := Byte(s[i]);
    Inc(TargetHeapPtr);
  end;
  while (TargetHeapPtr mod SizeOf(Integer)) <> 0 do
  begin
    if TargetHeapPtr >= TARGET_SIZE then raise Exception.Create('Target image full');
    TargetHeap[TargetHeapPtr] := 0;
    Inc(TargetHeapPtr);
  end;
end;

function FindTargetWord(const Name: ShortString): PTargetWord;
var
  curr: PTargetWord;
  U: ShortString;
begin
  U := UpperCase(Name);
  curr := TargetDict;
  while curr <> nil do
  begin
    if curr^.Name = U then Exit(curr);
    curr := curr^.Prev;
  end;
  Result := nil;
end;

procedure AddTargetPrim(const Name: ShortString; Opcode, MinIn, Delta: Integer);
var
  sym: PTargetWord;
begin
  New(sym);
  sym^.Name := UpperCase(Name);
  sym^.IsPrimitive := True;
  sym^.Opcode := Opcode;
  sym^.Addr := 0;
  sym^.MinIn := MinIn;
  sym^.Delta := Delta;
  sym^.EffKnown := True;      (* primitives always have a known effect *)
  sym^.Prev := TargetDict;
  TargetDict := sym;
end;

function AddTargetColon(const Name: ShortString; Addr: Integer): PTargetWord;
begin
  New(Result);
  Result^.Name := UpperCase(Name);
  Result^.IsPrimitive := False;
  Result^.Opcode := 0;
  Result^.Addr := Addr;
  Result^.MinIn := 0;
  Result^.Delta := 0;
  Result^.EffKnown := False;  (* inferred at T; or declared with ( -- ) *)
  Result^.Prev := TargetDict;
  TargetDict := Result;
end;

procedure InitTargetDict;
var
  i: Integer;
begin
  for i := Low(TARGET_PRIMS) to High(TARGET_PRIMS) do
    if TARGET_PRIMS[i].IsWord then
      AddTargetPrim(TARGET_PRIMS[i].Mnem, TARGET_PRIMS[i].Opcode,
                    TARGET_PRIMS[i].MinIn, TARGET_PRIMS[i].Delta);
end;

(* Apply one opcode's stack effect to the compile-time model.  A no-op unless
   the current word declared an effect.  Raises on underflow. *)
procedure TCUse(MinIn, Delta: Integer);
begin
  if not TCActive then Exit;
  if TCDepth < MinIn then
    raise Exception.Create('Target stack underflow while checking ' + TargetDefName);
  TCDepth := TCDepth + Delta;
end;

(* Compile one token into the current target definition. *)
procedure CompileTargetToken(Token: ShortString);
var
  w: PTargetWord;
  hw: PWord;
  U, nm, t: ShortString;
  n, p, nin, nout: Integer;
  seenDash: Boolean;
  mCode: array[0..1] of PWord;
  mSavedIP: PPWord;
begin
  (* A "..." literal compiles a print-string (case preserved). *)
  if (Length(Token) >= 2) and (Token[1] = '"') and (Token[Length(Token)] = '"') then
  begin
    EmitTargetString(Copy(Token, 2, Length(Token) - 2));
    Exit;  (* prints only: no effect on the modelled stack *)
  end;

  U := UpperCase(Token);

  (* "( in -- out )" declares the stack effect and turns on checking; a "( ... )"
     without -- is an ordinary comment that is skipped. *)
  if U = '(' then
  begin
    nin := 0; nout := 0; seenDash := False;
    repeat
      t := NextRawToken;
      if (t = '') or (t = ')') then Break;
      if t = '--' then seenDash := True
      else if seenDash then Inc(nout) else Inc(nin);
    until False;
    if seenDash then
    begin
      w := TargetDict;  (* the word T: just created is the dictionary head *)
      if w <> nil then
      begin
        w^.MinIn := nin;
        w^.Delta := nout - nin;
        w^.EffKnown := True;
      end;
      TCActive := True;
      TCDepth := nin;
      TCNOut := nout;
      TCSP := 0;
    end;
    Exit;
  end;

  (* Target definition terminator *)
  if U = 'T;' then
  begin
    EmitTargetCell(TOP_EXIT);
    TargetCompiling := False;
    if TCActive then
    begin
      if TCSP <> 0 then
        raise Exception.Create('Unbalanced control structure in ' + TargetDefName);
      if TCDepth <> TCNOut then
        raise Exception.Create('Body of ' + TargetDefName +
          ' does not match its declared stack effect');
      TCActive := False;
    end;
    WriteLn(EngineOut, 'Target word ', TargetDefName, ' compiled at target address: $',
            IntToHex(FindTargetWord(TargetDefName)^.Addr, 4));
    Exit;
  end;

  (* Control-flow builders patch with absolute target addresses, using the
     idle host data stack to hold unresolved locations. *)
  if U = 'TIF' then
  begin
    EmitTargetCell(TOP_ZBRANCH);
    PushD(MakeInt(TargetHeapPtr));  (* cell to patch *)
    EmitTargetCell(0);
    if TCActive then
    begin
      TCUse(1, -1);                 (* pop the branch flag *)
      if TCSP >= TC_MAX then
        raise Exception.Create('Control nesting too deep in ' + TargetDefName);
      TCStack[TCSP].Entry := TCDepth;
      TCStack[TCSP].ThenEnd := 0;
      TCStack[TCSP].HasElse := False;
      Inc(TCSP);
    end;
    Exit;
  end;
  if U = 'TELSE' then
  begin
    EmitTargetCell(TOP_BRANCH);
    p := PopD.IntVal;               (* the TIF cell *)
    PushD(MakeInt(TargetHeapPtr));  (* the TELSE cell, patched by TTHEN *)
    EmitTargetCell(0);
    PatchTargetCell(p, TargetHeapPtr);
    if TCActive then
    begin
      TCStack[TCSP - 1].ThenEnd := TCDepth;   (* record then-arm result *)
      TCStack[TCSP - 1].HasElse := True;
      TCDepth := TCStack[TCSP - 1].Entry;     (* else arm restarts from entry *)
    end;
    Exit;
  end;
  if U = 'TTHEN' then
  begin
    p := PopD.IntVal;
    PatchTargetCell(p, TargetHeapPtr);
    if TCActive then
    begin
      Dec(TCSP);
      if TCStack[TCSP].HasElse then
      begin
        if TCDepth <> TCStack[TCSP].ThenEnd then
          raise Exception.Create('TIF and TELSE arms leave different depths in ' +
            TargetDefName);
      end
      else if TCDepth <> TCStack[TCSP].Entry then
        raise Exception.Create('TIF without TELSE must be stack-neutral in ' +
          TargetDefName);
    end;
    Exit;
  end;
  if U = 'TBEGIN' then
  begin
    PushD(MakeInt(TargetHeapPtr));  (* loop destination *)
    if TCActive then
    begin
      if TCSP >= TC_MAX then
        raise Exception.Create('Control nesting too deep in ' + TargetDefName);
      TCStack[TCSP].Entry := TCDepth;
      TCStack[TCSP].HasElse := False;
      Inc(TCSP);
    end;
    Exit;
  end;
  if U = 'TUNTIL' then
  begin
    EmitTargetCell(TOP_ZBRANCH);
    EmitTargetCell(PopD.IntVal);    (* branch back if false *)
    if TCActive then
    begin
      TCUse(1, -1);                 (* pop the loop flag *)
      Dec(TCSP);
      if TCDepth <> TCStack[TCSP].Entry then
        raise Exception.Create('TBEGIN/TUNTIL body not stack-neutral in ' +
          TargetDefName);
    end;
    Exit;
  end;
  if U = 'TAGAIN' then
  begin
    EmitTargetCell(TOP_BRANCH);
    EmitTargetCell(PopD.IntVal);
    if TCActive then
    begin
      Dec(TCSP);
      if TCDepth <> TCStack[TCSP].Entry then
        raise Exception.Create('TBEGIN/TAGAIN body not stack-neutral in ' +
          TargetDefName);
    end;
    Exit;
  end;
  if U = 'TDO' then
  begin
    EmitTargetCell(TOP_DO);
    PushD(MakeInt(TargetHeapPtr));  (* loop top *)
    if TCActive then
    begin
      TCUse(2, -2);                 (* consume limit and index *)
      if TCSP >= TC_MAX then
        raise Exception.Create('Control nesting too deep in ' + TargetDefName);
      TCStack[TCSP].Entry := TCDepth;
      TCStack[TCSP].HasElse := False;
      Inc(TCSP);
    end;
    Exit;
  end;
  if U = 'TLOOP' then
  begin
    EmitTargetCell(TOP_LOOP);
    EmitTargetCell(PopD.IntVal);
    if TCActive then
    begin
      Dec(TCSP);
      if TCDepth <> TCStack[TCSP].Entry then
        raise Exception.Create('TDO/TLOOP body not stack-neutral in ' +
          TargetDefName);
    end;
    Exit;
  end;
  if U = 'TPOSTPONE' then
  begin
    nm := NextRawToken;
    w := FindTargetWord(nm);
    if w = nil then raise Exception.Create('TPOSTPONE: target word not found: ' + nm);
    if w^.IsPrimitive then EmitTargetCell(w^.Opcode)
    else begin EmitTargetCell(TOP_CALL); EmitTargetCell(w^.Addr); end;
    if TCActive then
    begin
      if (not w^.IsPrimitive) and (not w^.EffKnown) then
        raise Exception.Create(TargetDefName + ' calls ' + w^.Name +
          ' which has no declared effect');
      TCUse(w^.MinIn, w^.Delta);
    end;
    Exit;
  end;

  (* Ordinary target word: primitive opcode or a call to a colon word. *)
  w := FindTargetWord(U);
  if w <> nil then
  begin
    if w^.IsPrimitive then
      EmitTargetCell(w^.Opcode)
    else
    begin
      EmitTargetCell(TOP_CALL);
      EmitTargetCell(w^.Addr);
    end;
    if TCActive then
    begin
      if (not w^.IsPrimitive) and (not w^.EffKnown) then
        raise Exception.Create(TargetDefName + ' calls ' + w^.Name +
          ' which has no declared effect');
      TCUse(w^.MinIn, w^.Delta);
    end;
    Exit;
  end;

  (* Integer literal. *)
  if TryStrToInt(Token, n) then
  begin
    EmitTargetCell(TOP_LIT);
    EmitTargetCell(n);
    TCUse(0, 1);
    Exit;
  end;

  (* User target macro: a host word that emits target code during compilation,
     extending the target compiler without Pascal changes.  It runs now, using
     the exposed primitives (T, / T! / TOPCODE / THERE), and keeps its own
     patch marks on the host data stack, like the built-in TIF/TTHEN. *)
  hw := FindWord(U);
  if (hw <> nil) and hw^.IsTargetMacro then
  begin
    if TCActive then
      raise Exception.Create('target macro ' + hw^.Name +
        ' cannot be used in an effect-checked word');
    mSavedIP := IP;
    mCode[0] := hw;
    mCode[1] := nil;
    IP := @mCode[0];
    ExecuteEngine;
    IP := mSavedIP;
    Exit;
  end;

  raise Exception.Create('Unknown target word: ' + Token);
end;

procedure OpTargetColon; (* T: <name> ( -- ) begin a target definition *)
var
  nm: ShortString;
begin
  if TargetCompiling then raise Exception.Create('T: already compiling a target word');
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('T: requires a word name');
  AddTargetColon(nm, TargetHeapPtr);
  TargetDefName := UpperCase(nm);
  TargetCompiling := True;
  TCActive := False;  (* checking stays off unless a ( -- ) effect is declared *)
  TCSP := 0;
end;

procedure OpTargetCreate; (* TCREATE <name> ( -- ) header pointing at THERE *)
var
  nm: ShortString;
begin
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('TCREATE requires a word name');
  AddTargetColon(nm, TargetHeapPtr);
end;

procedure OpTargetHere; (* THERE ( -- taddr ) *)
begin
  PushD(MakeDataAddr(TargetHeapPtr));
end;

(* TVARIABLE <name>: reserve a cell of target data and define a word that
   pushes its address, so target @ and ! can read and write it. *)
procedure OpTargetVariable;
var
  nm: ShortString;
  dataAddr, wordAddr: Integer;
begin
  if TargetCompiling then raise Exception.Create('TVARIABLE cannot be used while compiling a target word');
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('TVARIABLE requires a name');

  dataAddr := TargetHeapPtr;
  EmitTargetCell(0);                 (* the variable's storage *)
  wordAddr := TargetHeapPtr;
  EmitTargetCell(TOP_LIT);
  EmitTargetCell(dataAddr);
  EmitTargetCell(TOP_EXIT);
  AddTargetColon(nm, wordAddr);
end;

(* TCONSTANT <name> ( n -- ): define a target word that pushes n. *)
procedure OpTargetConstant;
var
  v: TForthValue;
  nm: ShortString;
  wordAddr, n: Integer;
begin
  if TargetCompiling then raise Exception.Create('TCONSTANT cannot be used while compiling a target word');
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('TCONSTANT requires an integer value');
  end;
  n := v.IntVal;
  FreeValue(v);

  nm := NextRawToken;
  if nm = '' then raise Exception.Create('TCONSTANT requires a name');

  wordAddr := TargetHeapPtr;
  EmitTargetCell(TOP_LIT);
  EmitTargetCell(n);
  EmitTargetCell(TOP_EXIT);
  AddTargetColon(nm, wordAddr);
end;

procedure OpTargetAllot; (* TALLOT ( n -- ) *)
var
  v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('TALLOT requires integer byte count');
  end;
  if TargetHeapPtr + v.IntVal > TARGET_SIZE then
    raise Exception.Create('TALLOT exceeds target image');
  Inc(TargetHeapPtr, v.IntVal);
end;

procedure OpTargetComma; (* T, ( n -- ) emit a 32-bit cell *)
var
  v: TForthValue;
  Val: Integer;
begin
  v := PopD;
  case v.VType of
    ftInteger:  Val := v.IntVal;
    ftDataAddr: Val := v.DataAddr;
  else
    FreeValue(v);
    raise Exception.Create('T, requires an integer or address');
  end;
  FreeValue(v);
  EmitTargetCell(Val);
end;

procedure OpTargetCComma; (* TC, ( byte -- ) emit one byte *)
var
  v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('TC, requires an integer');
  end;
  if TargetHeapPtr >= TARGET_SIZE then
    raise Exception.Create('Target image full');
  TargetHeap[TargetHeapPtr] := Byte(v.IntVal);
  Inc(TargetHeapPtr);
  FreeValue(v);
end;

(* Read an address off the data stack, accepting a data address or integer. *)
function PopTargetAddr(const Who: ShortString): Integer;
var
  v: TForthValue;
begin
  v := PopD;
  if v.VType = ftDataAddr then Result := v.DataAddr
  else if v.VType = ftInteger then Result := v.IntVal
  else
  begin
    FreeValue(v);
    raise Exception.Create(Who + ' requires a target address');
  end;
  FreeValue(v);
end;

procedure OpTargetFetch; (* T@ ( taddr -- n ) read a target image cell *)
var
  addr: Integer;
begin
  addr := PopTargetAddr('T@');
  if (addr < 0) or (addr + SizeOf(Integer) > TARGET_SIZE) then
    raise Exception.Create('T@ address out of range');
  PushD(MakeInt(ReadTargetCell(addr)));
end;

procedure OpTargetStore; (* T! ( n taddr -- ) patch a target image cell *)
var
  addr, val: Integer;
  v: TForthValue;
begin
  addr := PopTargetAddr('T!');
  v := PopD;
  case v.VType of
    ftInteger:  val := v.IntVal;
    ftDataAddr: val := v.DataAddr;
  else
    FreeValue(v);
    raise Exception.Create('T! requires an integer or address value');
  end;
  FreeValue(v);
  PatchTargetCell(addr, val);
end;

(* TOPCODE <name> ( -- opcode ): the target opcode number for a mnemonic, drawn
   from the one TARGET_PRIMS table.  Lets host code hand-assemble target words
   and roll new control flow with T, and T! instead of needing Pascal.
   Immediate and State-aware so it also works inside a colon definition (a
   target macro's body): there it compiles the number as a literal, like [']. *)
procedure OpTargetOpcode;
var
  nm, U: ShortString;
  i, op: Integer;
  ValPtr: PForthValue;
begin
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('TOPCODE requires an opcode name');
  U := UpperCase(nm);
  op := -1;
  for i := Low(TARGET_PRIMS) to High(TARGET_PRIMS) do
    if UpperCase(TARGET_PRIMS[i].Mnem) = U then
    begin
      op := TARGET_PRIMS[i].Opcode;
      Break;
    end;
  if op < 0 then raise Exception.Create('Unknown target opcode: ' + nm);
  if State = 1 then
  begin
    New(ValPtr);
    ValPtr^ := MakeInt(op);
    CompileBuffer[CompilePtr] := pLit; Inc(CompilePtr);
    CompileBuffer[CompilePtr] := PWord(ValPtr); Inc(CompilePtr);
  end
  else
    PushD(MakeInt(op));
end;

procedure OpTargetTick; (* T' <name> ( -- target-xt ) *)
var
  nm: ShortString;
  w: PTargetWord;
begin
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('T'' requires a target word name');
  w := FindTargetWord(nm);
  if w = nil then raise Exception.Create('Target word not found: ' + nm);
  if w^.IsPrimitive then raise Exception.Create('T'' needs a colon word, not a primitive');
  PushD(MakeDataAddr(w^.Addr));
end;

(* The target virtual machine: a token-threaded interpreter over TargetHeap. *)
procedure ExecuteTargetWord(StartAddr, ArgCount: Integer);
var
  IP, Op, Steps, base: Integer;
  DS: array[1..TARGET_STACK] of Integer;
  DSPt: Integer;
  CS: array[1..TARGET_STACK] of Integer;
  CSPt: Integer;
  LLimit, LIndex: array[1..TARGET_LOOPS] of Integer;
  LSPt: Integer;
  a, b, c: Integer;
  Running: Boolean;

  procedure DPush(v: Integer);
  begin
    if DSPt >= TARGET_STACK then raise Exception.Create('Target data stack overflow');
    Inc(DSPt); DS[DSPt] := v;
  end;

  function DPop: Integer;
  begin
    if DSPt <= 0 then raise Exception.Create('Target data stack underflow');
    Result := DS[DSPt]; Dec(DSPt);
  end;

begin
  DSPt := 0; CSPt := 0; LSPt := 0; Steps := 0;
  FillChar(CS, SizeOf(CS), 0);

  (* Seed the target stack from the top ArgCount host values (integers only),
     leaving anything deeper on the host stack untouched. *)
  if (ArgCount < 0) or (ArgCount > DSP) then
    raise Exception.Create('RUN-TARGET: not enough arguments on the stack');
  if ArgCount > TARGET_STACK then raise Exception.Create('Too many target arguments');
  base := DSP - ArgCount;
  for IP := base + 1 to DSP do
  begin
    case DStack[IP].VType of
      ftInteger: DPush(DStack[IP].IntVal);
      ftDouble:  DPush(Integer(DStack[IP].DIntVal));
    else
      raise Exception.Create('RUN-TARGET: integer arguments only');
    end;
  end;
  DSP := base;

  IP := StartAddr;
  Running := True;
  while Running do
  begin
    Inc(Steps);
    if Steps > TARGET_MAX_STEPS then raise Exception.Create('Target execution runaway');
    if (IP < 0) or (IP + SizeOf(Integer) > TargetHeapPtr) then
      raise Exception.Create('Target IP out of range');

    Op := ReadTargetCell(IP);
    Inc(IP, SizeOf(Integer));

    case Op of
      TOP_EXIT:
        if CSPt > 0 then begin IP := CS[CSPt]; Dec(CSPt); end
        else Running := False;
      TOP_CALL:
        begin
          a := ReadTargetCell(IP); Inc(IP, SizeOf(Integer));
          if CSPt >= TARGET_STACK then raise Exception.Create('Target return stack overflow');
          Inc(CSPt); CS[CSPt] := IP;
          IP := a;
        end;
      TOP_LIT:
        begin
          a := ReadTargetCell(IP); Inc(IP, SizeOf(Integer));
          DPush(a);
        end;
      TOP_ZBRANCH:
        begin
          a := ReadTargetCell(IP); Inc(IP, SizeOf(Integer));
          if DPop = 0 then IP := a;
        end;
      TOP_BRANCH:
        IP := ReadTargetCell(IP);
      TOP_DUP:  begin a := DPop; DPush(a); DPush(a); end;
      TOP_DROP: DPop;
      TOP_SWAP: begin a := DPop; b := DPop; DPush(a); DPush(b); end;
      TOP_OVER: begin a := DPop; b := DPop; DPush(b); DPush(a); DPush(b); end;
      TOP_ROT:  begin c := DPop; b := DPop; a := DPop; DPush(b); DPush(c); DPush(a); end;
      TOP_NIP:  begin b := DPop; DPop; DPush(b); end;
      TOP_TUCK: begin b := DPop; a := DPop; DPush(b); DPush(a); DPush(b); end;
      TOP_2DUP: begin b := DPop; a := DPop; DPush(a); DPush(b); DPush(a); DPush(b); end;
      TOP_ADD:  begin a := DPop; b := DPop; DPush(b + a); end;
      TOP_SUB:  begin a := DPop; b := DPop; DPush(b - a); end;
      TOP_MUL:  begin a := DPop; b := DPop; DPush(b * a); end;
      TOP_DIV:
        begin
          a := DPop; b := DPop;
          if a = 0 then raise Exception.Create('Target division by zero');
          DPush(b div a);
        end;
      TOP_MOD:
        begin
          a := DPop; b := DPop;
          if a = 0 then raise Exception.Create('Target division by zero');
          DPush(b mod a);
        end;
      TOP_NEGATE: DPush(-DPop);
      TOP_1PLUS:  DPush(DPop + 1);
      TOP_1MINUS: DPush(DPop - 1);
      TOP_EQ:  begin a := DPop; b := DPop; if b = a then DPush(-1) else DPush(0); end;
      TOP_LT:  begin a := DPop; b := DPop; if b < a then DPush(-1) else DPush(0); end;
      TOP_GT:  begin a := DPop; b := DPop; if b > a then DPush(-1) else DPush(0); end;
      TOP_AND: begin a := DPop; b := DPop; DPush(b and a); end;
      TOP_OR:  begin a := DPop; b := DPop; DPush(b or a); end;
      TOP_XOR: begin a := DPop; b := DPop; DPush(b xor a); end;
      TOP_FETCH:
        begin
          a := DPop;
          if (a < 0) or (a + SizeOf(Integer) > TARGET_SIZE) then
            raise Exception.Create('Target @ address out of range');
          DPush(ReadTargetCell(a));
        end;
      TOP_STORE:
        begin
          a := DPop; b := DPop;
          if (a < 0) or (a + SizeOf(Integer) > TARGET_SIZE) then
            raise Exception.Create('Target ! address out of range');
          PatchTargetCell(a, b);
        end;
      TOP_DOT:  Write(EngineOut, DPop, ' ');
      TOP_CR:   WriteLn(EngineOut);
      TOP_EMIT: Write(EngineOut, Char(DPop));
      TOP_PRINTSTR:
        begin
          a := ReadTargetCell(IP); Inc(IP, SizeOf(Integer));  (* length *)
          for b := 0 to a - 1 do Write(EngineOut, Char(TargetHeap[IP + b]));
          Inc(IP, ((a + 3) div SizeOf(Integer)) * SizeOf(Integer));
        end;
      TOP_DO:
        begin
          if LSPt >= TARGET_LOOPS then raise Exception.Create('Target loop stack overflow');
          Inc(LSPt);
          LIndex[LSPt] := DPop;   (* index on top *)
          LLimit[LSPt] := DPop;
        end;
      TOP_LOOP:
        begin
          a := ReadTargetCell(IP); Inc(IP, SizeOf(Integer));
          if LSPt <= 0 then raise Exception.Create('Target LOOP without DO');
          Inc(LIndex[LSPt]);
          if LIndex[LSPt] < LLimit[LSPt] then IP := a
          else Dec(LSPt);
        end;
      TOP_I:
        begin
          if LSPt <= 0 then raise Exception.Create('Target I outside loop');
          DPush(LIndex[LSPt]);
        end;
      TOP_J:
        begin
          if LSPt <= 1 then raise Exception.Create('Target J needs two nested loops');
          DPush(LIndex[LSPt - 1]);
        end;
    else
      raise Exception.Create('Unknown target opcode: ' + IntToStr(Op));
    end;
  end;

  (* Return the target data stack to the host. *)
  for IP := 1 to DSPt do
    PushD(MakeInt(DS[IP]));
end;

procedure OpRunTarget; (* RUN-TARGET ( args... n target-xt -- results... ) *)
var
  vXt, vN: TForthValue;
  addr, n: Integer;
begin
  vXt := PopD;
  if (vXt.VType <> ftDataAddr) and (vXt.VType <> ftInteger) then
  begin
    FreeValue(vXt);
    raise Exception.Create('RUN-TARGET requires a target execution token');
  end;
  if vXt.VType = ftDataAddr then addr := vXt.DataAddr else addr := vXt.IntVal;

  vN := PopD;
  if vN.VType <> ftInteger then
  begin
    FreeValue(vN);
    raise Exception.Create('RUN-TARGET requires an argument count');
  end;
  n := vN.IntVal;
  ExecuteTargetWord(addr, n);
end;

procedure OpTargetWords; (* TWORDS ( -- ) list the target dictionary *)
var
  curr: PTargetWord;
begin
  WriteLn(EngineOut, '=== TARGET DICTIONARY ===');
  curr := TargetDict;
  while curr <> nil do
  begin
    if curr^.IsPrimitive then
      WriteLn(EngineOut, '  ', curr^.Name, '  (primitive op ', curr^.Opcode, ')')
    else
      WriteLn(EngineOut, '  ', curr^.Name, '  @ $', IntToHex(curr^.Addr, 4));
    curr := curr^.Prev;
  end;
  WriteLn(EngineOut, '=========================');
end;

(* Image file layout (little-endian 32-bit cells):
     magic, version, codeSize, symCount,
     <codeSize bytes of TargetHeap>,
     then symCount colon-word entries: nameLen byte, name bytes, addr cell.
   Primitives are not stored; they are rebuilt by InitTargetDict on load. *)
procedure OpSaveTargetImage; (* SAVE-TARGET ( filename-str -- ) or SAVE-TARGET <name> *)
var
  FileName: ShortString;
  F: File;
  curr: PTargetWord;
  magic, ver, codeSize, symCount, addr: Integer;
  nameLen: Byte;
begin
  FileName := FileNameArg;
  if FileName = '' then FileName := 'TARGET.BIN';

  symCount := 0;
  curr := TargetDict;
  while curr <> nil do
  begin
    if not curr^.IsPrimitive then Inc(symCount);
    curr := curr^.Prev;
  end;

  AssignFile(F, FileName);
  {$I-} Rewrite(F, 1); {$I+}
  if IOResult <> 0 then
    raise Exception.Create('Failed to create target image file');

  try
    magic := TARGET_MAGIC;   BlockWrite(F, magic, SizeOf(Integer));
    ver := TARGET_VERSION;   BlockWrite(F, ver, SizeOf(Integer));
    codeSize := TargetHeapPtr; BlockWrite(F, codeSize, SizeOf(Integer));
    BlockWrite(F, symCount, SizeOf(Integer));
    if codeSize > 0 then BlockWrite(F, TargetHeap, codeSize);

    curr := TargetDict;
    while curr <> nil do
    begin
      if not curr^.IsPrimitive then
      begin
        nameLen := Length(curr^.Name);
        BlockWrite(F, nameLen, 1);
        if nameLen > 0 then BlockWrite(F, curr^.Name[1], nameLen);
        addr := curr^.Addr;
        BlockWrite(F, addr, SizeOf(Integer));
      end;
      curr := curr^.Prev;
    end;
  finally
    CloseFile(F);
  end;

  WriteLn(EngineOut, 'Saved ', TargetHeapPtr, ' bytes and ', symCount, ' symbol(s) to "', FileName, '".');
end;

procedure OpLoadTargetImage; (* LOAD-TARGET ( filename-str -- ) or LOAD-TARGET <name> *)
var
  FileName, nm: ShortString;
  F: File;
  magic, ver, codeSize, symCount, addr, i, got: Integer;
  nameLen: Byte;
  tmp: PTargetWord;
begin
  FileName := FileNameArg;
  if Trim(FileName) = '' then raise Exception.Create('LOAD-TARGET requires a filename');
  if not FileExists(FileName) then raise Exception.Create('File not found: ' + FileName);

  AssignFile(F, FileName);
  {$I-} Reset(F, 1); {$I+}
  if IOResult <> 0 then raise Exception.Create('Failed to open target image file');

  try
    BlockRead(F, magic, SizeOf(Integer), got);
    if (got <> SizeOf(Integer)) or (magic <> TARGET_MAGIC) then
      raise Exception.Create('Not a TFC target image: ' + FileName);
    BlockRead(F, ver, SizeOf(Integer));
    if ver <> TARGET_VERSION then
      raise Exception.Create('Unsupported target image version');
    BlockRead(F, codeSize, SizeOf(Integer));
    BlockRead(F, symCount, SizeOf(Integer));
    if (codeSize < 0) or (codeSize > TARGET_SIZE) then
      raise Exception.Create('Corrupt target image (bad code size)');

    if codeSize > 0 then BlockRead(F, TargetHeap, codeSize, got);
    TargetHeapPtr := codeSize;

    (* Replace the target dictionary: discard the old one, rebuild the
       primitives, then add the saved colon words. *)
    while TargetDict <> nil do
    begin
      tmp := TargetDict;
      TargetDict := TargetDict^.Prev;
      Dispose(tmp);
    end;
    InitTargetDict;

    for i := 1 to symCount do
    begin
      BlockRead(F, nameLen, 1);
      SetLength(nm, nameLen);
      if nameLen > 0 then BlockRead(F, nm[1], nameLen);
      BlockRead(F, addr, SizeOf(Integer));
      AddTargetColon(nm, addr);
    end;
  finally
    CloseFile(F);
  end;

  WriteLn(EngineOut, 'Loaded ', codeSize, ' bytes and ', symCount, ' symbol(s) from "', FileName, '".');
end;

procedure OpTargetHeapDump; (* .THEAP ( taddr len -- ) *)
var
  vLen, vAddr: TForthValue;
  StartAddr, LengthVal, EndAddr: Integer;
begin
  vLen := PopD;
  vAddr := PopD;

  if (vAddr.VType <> ftInteger) and (vAddr.VType <> ftDataAddr) then
  begin
    FreeValue(vLen); FreeValue(vAddr);
    raise Exception.Create('.THEAP requires a target address');
  end;
  if vLen.VType <> ftInteger then
  begin
    FreeValue(vLen); FreeValue(vAddr);
    raise Exception.Create('.THEAP requires integer length');
  end;

  if vAddr.VType = ftDataAddr then StartAddr := vAddr.DataAddr
  else StartAddr := vAddr.IntVal;
  LengthVal := vLen.IntVal;
  FreeValue(vLen);
  FreeValue(vAddr);

  if (StartAddr < 0) or (StartAddr >= TARGET_SIZE) then
    raise Exception.Create('Target heap address out of bounds');

  EndAddr := StartAddr + LengthVal;
  if EndAddr > TARGET_SIZE then EndAddr := TARGET_SIZE;

  WriteLn(EngineOut, '=== TARGET HEAP DUMP ($', IntToHex(StartAddr, 4), ' to $', IntToHex(EndAddr - 1, 4), ') ===');
  HexDump(@TargetHeap[0], StartAddr, EndAddr - StartAddr);
  WriteLn(EngineOut, '===================================================');
end;

function OpcodeName(op: Integer): ShortString;
var
  i: Integer;
begin
  for i := Low(TARGET_PRIMS) to High(TARGET_PRIMS) do
    if TARGET_PRIMS[i].Opcode = op then Exit(TARGET_PRIMS[i].Mnem);
  Result := '?' + IntToStr(op);
end;

(* Name of the colon word whose code begins at addr, or '' if none. *)
function TargetNameAt(addr: Integer): ShortString;
var
  curr: PTargetWord;
begin
  curr := TargetDict;
  while curr <> nil do
  begin
    if (not curr^.IsPrimitive) and (curr^.Addr = addr) then Exit(curr^.Name);
    curr := curr^.Prev;
  end;
  Result := '';
end;

procedure OpTargetSee; (* TSEE <name> ( -- )  disassemble a target word *)
var
  nm: ShortString;
  w: PTargetWord;
  ip, op, operand, k: Integer;
begin
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('TSEE requires a target word name');
  w := FindTargetWord(nm);
  if w = nil then raise Exception.Create('Target word not found: ' + nm);
  if w^.IsPrimitive then raise Exception.Create('TSEE needs a colon word, not a primitive');

  WriteLn(EngineOut, '=== TSEE ', w^.Name, ' @ $', IntToHex(w^.Addr, 4), ' ===');
  ip := w^.Addr;
  while ip + SizeOf(Integer) <= TargetHeapPtr do
  begin
    op := ReadTargetCell(ip);
    Write(EngineOut, '  $', IntToHex(ip, 4), ': ', OpcodeName(op));
    Inc(ip, SizeOf(Integer));
    case op of
      TOP_LIT:
        begin
          Write(EngineOut, ' ', ReadTargetCell(ip));
          Inc(ip, SizeOf(Integer));
        end;
      TOP_CALL:
        begin
          operand := ReadTargetCell(ip);
          Inc(ip, SizeOf(Integer));
          Write(EngineOut, ' $', IntToHex(operand, 4));
          nm := TargetNameAt(operand);
          if nm <> '' then Write(EngineOut, ' (', nm, ')');
        end;
      TOP_ZBRANCH, TOP_BRANCH, TOP_LOOP:
        begin
          Write(EngineOut, ' -> $', IntToHex(ReadTargetCell(ip), 4));
          Inc(ip, SizeOf(Integer));
        end;
      TOP_PRINTSTR:
        begin
          operand := ReadTargetCell(ip);
          Inc(ip, SizeOf(Integer));
          Write(EngineOut, ' "');
          for k := 0 to operand - 1 do Write(EngineOut, Char(TargetHeap[ip + k]));
          Write(EngineOut, '"');
          Inc(ip, ((operand + 3) div SizeOf(Integer)) * SizeOf(Integer));
        end;
    end;
    WriteLn(EngineOut);
    if op = TOP_EXIT then Break;
  end;
  WriteLn(EngineOut, '=====================================');
end;

(* --- Utility and defining words (items 2 and 3) --- *)

(* Extract a byte-heap address from an address value (a data address or a plain
   integer base), raising for anything else. *)
function ValueToAddr(const v: TForthValue; const op: ShortString): Integer;
begin
  if v.VType = ftDataAddr then Result := v.DataAddr
  else if v.VType = ftInteger then Result := v.IntVal
  else raise Exception.Create(op + ' requires an address');
end;

procedure OpCellPlus; (* ( addr -- addr+cell ) advance one cell (4 bytes) *)
var
  v: TForthValue;
  addr: Integer;
begin
  v := PopD;
  addr := ValueToAddr(v, 'CELL+');
  FreeValue(v);
  PushD(MakeDataAddr(addr + SizeOf(Integer)));
end;

procedure OpFill; (* ( addr n byte -- ) set n bytes at addr to byte *)
var
  vB, vN, vA: TForthValue;
  addr, n, i: Integer;
  b: Byte;
begin
  vB := PopD; vN := PopD; vA := PopD;
  try
    if vN.VType <> ftInteger then raise Exception.Create('FILL requires an integer count');
    if vB.VType <> ftInteger then raise Exception.Create('FILL requires an integer byte');
    addr := ValueToAddr(vA, 'FILL');
    n := vN.IntVal;
    b := Byte(vB.IntVal);
    if n < 0 then raise Exception.Create('FILL count must be non-negative');
    if n > 0 then
    begin
      CheckHeapRange(addr, n);
      for i := 0 to n - 1 do Heap[addr + i] := b;
    end;
  finally
    FreeValue(vB); FreeValue(vN); FreeValue(vA);
  end;
end;

procedure OpMove; (* ( src dst n -- ) copy n bytes, overlap-safe *)
var
  vN, vD, vS: TForthValue;
  src, dst, n: Integer;
begin
  vN := PopD; vD := PopD; vS := PopD;
  try
    if vN.VType <> ftInteger then raise Exception.Create('MOVE requires an integer count');
    src := ValueToAddr(vS, 'MOVE');
    dst := ValueToAddr(vD, 'MOVE');
    n := vN.IntVal;
    if n < 0 then raise Exception.Create('MOVE count must be non-negative');
    if n > 0 then
    begin
      CheckHeapRange(src, n);
      CheckHeapRange(dst, n);
      Move(Heap[src], Heap[dst], n);
    end;
  finally
    FreeValue(vN); FreeValue(vD); FreeValue(vS);
  end;
end;

procedure OpCMove; (* ( src dst n -- ) copy n bytes ascending (low to high) *)
var
  vN, vD, vS: TForthValue;
  src, dst, n, i: Integer;
begin
  vN := PopD; vD := PopD; vS := PopD;
  try
    if vN.VType <> ftInteger then raise Exception.Create('CMOVE requires an integer count');
    src := ValueToAddr(vS, 'CMOVE');
    dst := ValueToAddr(vD, 'CMOVE');
    n := vN.IntVal;
    if n < 0 then raise Exception.Create('CMOVE count must be non-negative');
    if n > 0 then
    begin
      CheckHeapRange(src, n);
      CheckHeapRange(dst, n);
      for i := 0 to n - 1 do Heap[dst + i] := Heap[src + i];
    end;
  finally
    FreeValue(vN); FreeValue(vD); FreeValue(vS);
  end;
end;

(* Push a copy of a stored value. Used by both CONSTANT and VALUE; the two have
   distinct runtime procs so TO can tell a VALUE from a CONSTANT. *)
procedure OpConstRuntime;
begin
  PushD(CloneValue(PForthValue(W^.Param)^));
end;

procedure OpValueRuntime;
begin
  PushD(CloneValue(PForthValue(W^.Param)^));
end;

(* Compiled by TO in a definition: store TOS into the VALUE cell named by the
   next thread slot. *)
procedure OpStoreToValue;
var
  p: PForthValue;
begin
  p := PForthValue(IP^);
  Inc(IP);
  FreeValue(p^);
  p^ := PopD;
end;

procedure OpConstant; (* ( n -- ) <name> *)
var
  Name: ShortString;
  p: PForthValue;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('CONSTANT cannot be used in compile mode');
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('CONSTANT: expected a name');
  New(p);
  p^ := PopD;                 (* take ownership of the value, including a string *)
  w := AddWord(Name, @OpConstRuntime);
  w^.Param := p;
end;

procedure OpValue; (* ( n -- ) <name> *)
var
  Name: ShortString;
  p: PForthValue;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('VALUE cannot be used in compile mode');
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('VALUE: expected a name');
  New(p);
  p^ := PopD;
  w := AddWord(Name, @OpValueRuntime);
  w^.Param := p;
end;

procedure OpTo; (* TO <name> ( n -- ) set a VALUE; immediate for compile mode *)
var
  Name: ShortString;
  w: PWord;
  p: PForthValue;
begin
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('TO: expected a name');
  w := FindWord(Name);
  if (w = nil) or (w^.Code <> TWordProc(@OpValueRuntime)) then
    raise Exception.Create('TO: ' + Name + ' is not a VALUE');
  p := PForthValue(w^.Param);
  if State = 0 then
  begin
    FreeValue(p^);
    p^ := PopD;
  end
  else
  begin
    CompileBuffer[CompilePtr] := pStoreToValue; Inc(CompilePtr);
    CompileBuffer[CompilePtr] := PWord(p); Inc(CompilePtr);
  end;
end;

(* Runtime of a DEFER word: execute the currently assigned xt. The xt is held
   in the word's cell as an ftCodeAddr; a nil one means it was never set. *)
procedure OpDeferRuntime;
var
  p: PForthValue;
begin
  p := PForthValue(W^.Param);
  if (p = nil) or (p^.VType <> ftCodeAddr) or (p^.CodeAddr = nil) then
    raise Exception.Create('deferred word ' + W^.Name + ' is not set');
  PushD(CloneValue(p^));
  OpExecute;
end;

procedure OpDefer; (* DEFER <name> ( -- ) create an unset deferred word *)
var
  Name: ShortString;
  p: PForthValue;
  w: PWord;
begin
  if State = 1 then raise Exception.Create('DEFER cannot be used in compile mode');
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('DEFER: expected a name');
  New(p);
  p^.VType := ftCodeAddr;
  p^.CodeAddr := nil;         (* unset until IS *)
  w := AddWord(Name, @OpDeferRuntime);
  w^.Param := p;
end;

procedure OpIs; (* IS <name> ( xt -- ) point a deferred word at xt; immediate *)
var
  Name: ShortString;
  w: PWord;
  p: PForthValue;
  v: TForthValue;
begin
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('IS: expected a name');
  w := FindWord(Name);
  if (w = nil) or (w^.Code <> TWordProc(@OpDeferRuntime)) then
    raise Exception.Create('IS: ' + Name + ' is not a deferred word');
  p := PForthValue(w^.Param);
  if State = 0 then
  begin
    v := PopD;
    if v.VType <> ftCodeAddr then
    begin
      FreeValue(v);
      raise Exception.Create('IS requires an execution token');
    end;
    FreeValue(p^);
    p^ := v;
  end
  else
  begin
    CompileBuffer[CompilePtr] := pStoreToValue; Inc(CompilePtr);
    CompileBuffer[CompilePtr] := PWord(p); Inc(CompilePtr);
  end;
end;

(* --- CREATE / DOES> (item 5) --- *)

type
  PCreateData = ^TCreateData;
  TCreateData = record
    DataAddr: Integer;   (* byte-heap address of the word's data field *)
    DoesCode: PPWord;    (* code run after pushing the address; nil for plain CREATE *)
  end;

var
  LastCreated: PWord = nil;   (* most recent CREATE, for DOES> to patch *)

procedure OpComma; (* , ( n -- ) append a cell to the data space *)
var
  v: TForthValue;
  n: Integer;
begin
  v := PopD;
  case v.VType of
    ftInteger:  n := v.IntVal;
    ftDataAddr: n := v.DataAddr;
  else
    FreeValue(v);
    raise Exception.Create(', requires an integer or address');
  end;
  if HeapPtr + SizeOf(Integer) > GC_BASE then raise Exception.Create('Out of heap for ,');
  PInteger(@Heap[HeapPtr])^ := n;
  Inc(HeapPtr, SizeOf(Integer));
  FreeValue(v);
end;

procedure OpCComma; (* C, ( b -- ) append a byte to the data space *)
var
  v: TForthValue;
begin
  v := PopD;
  if v.VType <> ftInteger then
  begin
    FreeValue(v);
    raise Exception.Create('C, requires an integer');
  end;
  if HeapPtr + 1 > GC_BASE then raise Exception.Create('Out of heap for C,');
  Heap[HeapPtr] := Byte(v.IntVal);
  Inc(HeapPtr);
  FreeValue(v);
end;

(* Runtime of a plain CREATE word: push its data field address. *)
procedure OpCreateRuntime;
begin
  PushD(MakeDataAddr(PCreateData(W^.Param)^.DataAddr));
end;

(* Runtime of a CREATE word after DOES>: push the data address, then run the
   code that followed DOES> in the defining word. *)
procedure OpDoesRuntime;
var
  cd: PCreateData;
begin
  cd := PCreateData(W^.Param);
  PushD(MakeDataAddr(cd^.DataAddr));
  PushR(MakeCodeAddr(IP));     (* return to the caller when the DOES> code exits *)
  IP := cd^.DoesCode;
end;

procedure OpCreate; (* CREATE <name> ( -- ) ; the new word pushes its data address *)
var
  Name: ShortString;
  cd: PCreateData;
  w: PWord;
begin
  Name := NextRawToken;
  if Name = '' then raise Exception.Create('CREATE: expected a name');
  New(cd);
  cd^.DataAddr := HeapPtr;
  cd^.DoesCode := nil;
  w := AddWord(Name, @OpCreateRuntime);
  w^.Param := cd;
  LastCreated := w;
end;

(* DOES> runs at the defining word's runtime: it attaches the following code to
   the most recent CREATE word and returns from the defining word, so that code
   becomes the created word's behavior. Use it inside a definition. *)
procedure OpDoes;
var
  cd: PCreateData;
begin
  if LastCreated = nil then raise Exception.Create('DOES> without a preceding CREATE');
  if LastCreated^.Code <> TWordProc(@OpCreateRuntime) then
    raise Exception.Create('DOES>: last CREATE word already has behavior');
  cd := PCreateData(LastCreated^.Param);
  cd^.DoesCode := IP;                   (* code right after DOES> in this definition *)
  LastCreated^.Code := @OpDoesRuntime;
  OpExit;                               (* return from the defining word now *)
end;

(* --- Dictionary Initialization --- *)

(* ===================================================================
   Binary image: SAVE-IMAGE / LOAD-IMAGE (distribution goal 2)

   Serialize the user delta (everything added after InitEngine's baseline) of
   the host dictionary, plus the byte heap that backs it, to a binary file, and
   restore it onto a freshly reset engine of the same build. The dictionary is
   full of raw Pascal pointers that are valid only within one running binary, so
   nothing is dumped verbatim: a word's code is saved by a build-stable tag, a
   reference to a base word by name, a reference to another user word by index,
   and a threaded body cell by cell. A base-dictionary fingerprint build-locks
   the image. Anything not yet serializable (quotations and xt literals,
   CREATE ... DOES>, the object system, user vocabularies) is detected up front
   and refused, so SAVE-IMAGE never writes a half-faithful file.
   =================================================================== *)

const
  IMAGE_MAGIC   = $49434654;  (* 'TFCI' *)
  IMAGE_VERSION = 1;
  (* Word kinds in the image. *)
  WK_COLON  = 0;
  WK_CONST  = 1;
  WK_VALUE  = 2;
  WK_DEFER  = 3;
  WK_VAR    = 4;   (* VARIABLE / BUFFER: *)
  WK_CREATE = 5;   (* plain CREATE, no DOES> *)
  (* Body cell tags. *)
  CK_WORDREF = 0;  (* a word pointer: a call, a pseudo-op, or a RUN/COMP operand *)
  CK_LITVAL  = 1;  (* a (LIT) value operand *)
  CK_TOCELL  = 2;  (* a (TO) operand: aliases a VALUE/DEFER word's value cell *)
  CK_BRANCH  = 3;  (* a branch/loop target: an index within this body *)
  CK_INT     = 4;  (* a raw integer operand: locals count or index *)
  (* Word-reference tags. *)
  WR_BASE = 0;     (* a base word, by name *)
  WR_USER = 1;     (* a user-delta word, by index *)
  WR_NIL  = 2;     (* nil (an unset DEFER) *)

var
  ImgDelta: array of PWord;     (* save time: user words, oldest first *)
  ImgWordPtrs: array of PWord;  (* load time: index -> rebuilt word *)

(* --- low-level binary writers and readers (raise on a short I/O) --- *)

procedure WrBytes(var F: File; const Buf; Len: Integer);
begin
  BlockWrite(F, Buf, Len);
end;

procedure RdBytes(var F: File; var Buf; Len: Integer);
var got: Integer;
begin
  BlockRead(F, Buf, Len, got);
  if got <> Len then raise Exception.Create('Corrupt image: unexpected end of file');
end;

procedure WrByteF(var F: File; b: Byte); begin WrBytes(F, b, 1); end;
function RdByteF(var F: File): Byte; begin RdBytes(F, Result, 1); end;
procedure WrIntF(var F: File; n: Integer); begin WrBytes(F, n, SizeOf(Integer)); end;
function RdIntF(var F: File): Integer; begin RdBytes(F, Result, SizeOf(Integer)); end;
procedure WrI64F(var F: File; n: Int64); begin WrBytes(F, n, SizeOf(Int64)); end;
function RdI64F(var F: File): Int64; begin RdBytes(F, Result, SizeOf(Int64)); end;
procedure WrDblF(var F: File; x: Double); begin WrBytes(F, x, SizeOf(Double)); end;
function RdDblF(var F: File): Double; begin RdBytes(F, Result, SizeOf(Double)); end;

procedure WrStrF(var F: File; const s: ShortString);
var n: Byte;
begin
  n := Length(s);
  WrByteF(F, n);
  if n > 0 then WrBytes(F, s[1], n);
end;

function RdStrF(var F: File): ShortString;
var n: Byte;
begin
  n := RdByteF(F);
  SetLength(Result, n);
  if n > 0 then RdBytes(F, Result[1], n);
end;

(* --- a restricted value (no code address, no object handle) --- *)

procedure WrValueF(var F: File; const v: TForthValue);
begin
  WrByteF(F, Ord(v.VType));
  case v.VType of
    ftInteger:  WrIntF(F, v.IntVal);
    ftDouble:   WrI64F(F, v.DIntVal);
    ftReal:     WrDblF(F, v.RealVal);
    ftString:   if v.StrPtr <> nil then WrStrF(F, v.StrPtr^) else WrStrF(F, '');
    ftDataAddr: WrIntF(F, v.DataAddr);
  else
    raise Exception.Create('internal: value kind not imageable');
  end;
end;

function RdValueF(var F: File): TForthValue;
var t: Byte;
begin
  t := RdByteF(F);
  case TForthType(t) of
    ftInteger:  Result := MakeInt(RdIntF(F));
    ftDouble:   Result := MakeDouble(RdI64F(F));
    ftReal:     Result := MakeReal(RdDblF(F));
    ftString:   Result := MakeString(RdStrF(F));
    ftDataAddr: Result := MakeDataAddr(RdIntF(F));
  else
    raise Exception.Create('Corrupt image: bad value kind');
  end;
end;

(* --- base/user word classification --- *)

(* Walk only the pristine base chain, so a user word that shadows a base name
   never captures a base reference. *)
function FindBaseWord(const Name: ShortString): PWord;
var curr: PWord; up: ShortString;
begin
  up := UpperCase(Name);
  curr := BaseForthHead;
  while curr <> nil do
  begin
    if curr^.Name = up then Exit(curr);
    curr := curr^.Prev;
  end;
  Result := nil;
end;

function UserIndexOf(p: PWord): Integer;
var i: Integer;
begin
  for i := 0 to High(ImgDelta) do
    if ImgDelta[i] = p then Exit(i);
  Result := -1;
end;

(* The VALUE/DEFER/CONSTANT word that owns a given value cell, or nil. Used to
   turn a (TO) operand (a bare pointer into a word's cell) back into a word
   reference. *)
function FindValueCellOwner(pv: PForthValue): PWord;
var w: PWord;
begin
  w := ForthWordList^.Head;
  while w <> nil do
  begin
    if (PForthValue(w^.Param) = pv) and
       ((w^.Code = TWordProc(@OpValueRuntime)) or
        (w^.Code = TWordProc(@OpDeferRuntime)) or
        (w^.Code = TWordProc(@OpConstRuntime))) then
      Exit(w);
    w := w^.Prev;
  end;
  Result := nil;
end;

procedure WrWordRefF(var F: File; p: PWord);
var idx: Integer;
begin
  if p = nil then begin WrByteF(F, WR_NIL); Exit; end;
  idx := UserIndexOf(p);
  if idx >= 0 then
  begin
    WrByteF(F, WR_USER);
    WrIntF(F, idx);
  end
  else
  begin
    if FindBaseWord(p^.Name) <> p then
      raise Exception.Create('SAVE-IMAGE: cannot image a reference to ' + p^.Name);
    WrByteF(F, WR_BASE);
    WrStrF(F, p^.Name);
  end;
end;

function RdWordRefF(var F: File): PWord;
var tag: Byte; nm: ShortString; idx: Integer;
begin
  tag := RdByteF(F);
  case tag of
    WR_NIL:  Result := nil;
    WR_USER:
      begin
        idx := RdIntF(F);
        if (idx < 0) or (idx > High(ImgWordPtrs)) then
          raise Exception.Create('Corrupt image: word index out of range');
        Result := ImgWordPtrs[idx];
      end;
    WR_BASE:
      begin
        nm := RdStrF(F);
        Result := FindBaseWord(nm);
        if Result = nil then
          raise Exception.Create('Image needs a base word this build lacks: ' + nm);
      end;
  else
    raise Exception.Create('Corrupt image: bad word reference');
  end;
end;

(* The kind tag for a user word, or -1 if its defining behavior cannot be
   serialized yet. *)
function WordKind(w: PWord): Integer;
begin
  if w^.Code = TWordProc(@OpDoCol) then Result := WK_COLON
  else if w^.Code = TWordProc(@OpConstRuntime) then Result := WK_CONST
  else if w^.Code = TWordProc(@OpValueRuntime) then Result := WK_VALUE
  else if w^.Code = TWordProc(@OpDeferRuntime) then Result := WK_DEFER
  else if w^.Code = TWordProc(@OpVarRuntime) then Result := WK_VAR
  else if w^.Code = TWordProc(@OpCreateRuntime) then Result := WK_CREATE
  else Result := -1;
end;

(* --- SEE: decompile or describe a word, for interactive development --- *)

(* Render a colon word body as an indexed cell listing. Branch targets are shown
   as the cell index they jump to, so a reader can follow the control flow. The
   layout mirrors the image serializer's walk in WrColonBody. *)
procedure SeeColon(w: PWord);
var
  body: PPWord;
  cell, opnd: PWord;
  j, idx: Integer;
  pv: PForthValue;
  owner: PWord;
  tag: ShortString;
begin
  body := PPWord(w^.Param);
  WriteLn(EngineOut, ': ', w^.Name);
  j := 0;
  while j < w^.BodyLen do
  begin
    cell := PPWord(PByte(body) + j * SizeOf(PWord))^;
    (* a trailing EXIT is the implicit end of the body: show it as the final ; *)
    if (cell = pExit) and (j = w^.BodyLen - 1) then begin Inc(j); Break; end;
    Write(EngineOut, '  ', j:4, ': ');
    if cell = pLit then
    begin
      pv := PForthValue(PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^);
      if pv^.VType = ftString then
        WriteLn(EngineOut, '"', ValueToString(pv^), '"')
      else
        WriteLn(EngineOut, ValueToString(pv^));
      Inc(j, 2);
    end
    else if cell = pStoreToValue then
    begin
      pv := PForthValue(PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^);
      owner := FindValueCellOwner(pv);
      if owner <> nil then WriteLn(EngineOut, 'TO ', owner^.Name)
      else WriteLn(EngineOut, 'TO <?>');
      Inc(j, 2);
    end
    else if (cell = pBranch) or (cell = p0Branch) or (cell = pLoop) then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      idx := (PByte(opnd) - PByte(body)) div SizeOf(PWord);
      if cell = pBranch then tag := 'branch'
      else if cell = p0Branch then tag := '0branch'
      else tag := 'loop';
      WriteLn(EngineOut, '<', tag, ' -> ', idx, '>');
      Inc(j, 2);
    end
    else if cell = pEnterLocals then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      WriteLn(EngineOut, '<enter-locals ', PtrInt(opnd), '>');
      Inc(j, 2);
    end
    else if cell = pPushLocal then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      WriteLn(EngineOut, '<local ', PtrInt(opnd), '>');
      Inc(j, 2);
    end
    else if (cell = pRunImm) or (cell = pCompWord) then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      WriteLn(EngineOut, 'POSTPONE ', opnd^.Name);
      Inc(j, 2);
    end
    else
    begin
      WriteLn(EngineOut, cell^.Name);
      Inc(j);
    end;
  end;
  if w^.IsImmediate then WriteLn(EngineOut, ';  \ immediate')
  else WriteLn(EngineOut, ';');
end;

procedure OpSee; (* SEE <name> ( -- )  decompile or describe the named word *)
var
  nm: ShortString;
  w: PWord;
  pv: PForthValue;
begin
  nm := NextRawToken;
  if nm = '' then raise Exception.Create('SEE: expected a word name');
  w := FindWord(nm);
  if w = nil then raise Exception.Create('SEE: word not found: ' + nm);

  if w^.Code = TWordProc(@OpDoCol) then
    SeeColon(w)
  else if w^.Code = TWordProc(@OpDoesRuntime) then
    WriteLn(EngineOut, w^.Name, ' is a CREATE ... DOES> word (data at $',
      IntToHex(PCreateData(w^.Param)^.DataAddr, 4), ')')
  else
    case WordKind(w) of
      WK_CONST:
        begin
          pv := PForthValue(w^.Param);
          WriteLn(EngineOut, w^.Name, ' is a CONSTANT = ', ValueToString(pv^));
        end;
      WK_VALUE:
        begin
          pv := PForthValue(w^.Param);
          WriteLn(EngineOut, w^.Name, ' is a VALUE = ', ValueToString(pv^));
        end;
      WK_DEFER:
        begin
          pv := PForthValue(w^.Param);
          if pv^.CodeAddr = nil then
            WriteLn(EngineOut, w^.Name, ' is a DEFER word (unset)')
          else
            WriteLn(EngineOut, w^.Name, ' is a DEFER word -> ',
              PWord(pv^.CodeAddr)^.Name);
        end;
      WK_VAR:
        WriteLn(EngineOut, w^.Name, ' is a VARIABLE (data at $',
          IntToHex(Integer(PtrUInt(w^.Param)), 4), ')');
      WK_CREATE:
        WriteLn(EngineOut, w^.Name, ' is a CREATE word (data at $',
          IntToHex(PCreateData(w^.Param)^.DataAddr, 4), ')');
    else
      begin
        Write(EngineOut, w^.Name, ' is a primitive (built-in)');
        if w^.IsImmediate then Write(EngineOut, ' [immediate]');
        WriteLn(EngineOut);
      end;
    end;
end;

procedure OpToBody; (* >BODY ( xt -- addr )  data-field address of a CREATE/VARIABLE word *)
var
  v: TForthValue;
  w: PWord;
begin
  v := PopD;
  if v.VType <> ftCodeAddr then
  begin
    FreeValue(v);
    raise Exception.Create('>BODY requires an execution token');
  end;
  w := PWord(v.CodeAddr);
  if w = nil then raise Exception.Create('>BODY: null execution token');
  if w^.Code = TWordProc(@OpVarRuntime) then
    PushD(MakeDataAddr(Integer(PtrUInt(w^.Param))))
  else if (w^.Code = TWordProc(@OpCreateRuntime)) or
          (w^.Code = TWordProc(@OpDoesRuntime)) then
    PushD(MakeDataAddr(PCreateData(w^.Param)^.DataAddr))
  else
    raise Exception.Create('>BODY: ' + w^.Name + ' has no data field');
end;

(* --- the user-delta fingerprint for build-locking --- *)

function BaseFingerprint: Integer;
var w: PWord; h: LongWord; i: Integer;
begin
  h := 2166136261;
  w := BaseForthHead;
  while w <> nil do
  begin
    for i := 1 to Length(w^.Name) do
      h := (h xor Byte(w^.Name[i])) * 16777619;
    h := h xor $5A5A5A5A;
    w := w^.Prev;
  end;
  Result := Integer(h);
end;

(* Collect the user delta (words added after the baseline), oldest first, and
   verify every one is serializable. Raises with the offending word named if
   not, before any file is touched. The heap symbol for a VARIABLE/BUFFER: word
   gives its size. *)
procedure CollectAndCheckDelta;
var
  w: PWord;
  n, i, j: Integer;
  body: PPWord;
  cell: PWord;
  pv: PForthValue;
begin
  if (Length(ObjTypes) > BaseObjTypesLen) or (Length(Selectors) > BaseSelectorsLen) then
    raise Exception.Create('SAVE-IMAGE: the object system is in use, which the image does not yet cover');

  (* Count the delta. *)
  n := 0;
  w := ForthWordList^.Head;
  while (w <> nil) and (w <> BaseForthHead) do begin Inc(n); w := w^.Prev; end;
  SetLength(ImgDelta, n);
  w := ForthWordList^.Head;
  for i := n - 1 downto 0 do begin ImgDelta[i] := w; w := w^.Prev; end;

  (* Check each. *)
  for i := 0 to n - 1 do
  begin
    w := ImgDelta[i];
    case WordKind(w) of
      WK_COLON:
        begin
          body := PPWord(w^.Param);
          j := 0;
          while j < w^.BodyLen do
          begin
            cell := PPWord(PByte(body) + j * SizeOf(PWord))^;
            if cell = pLit then
            begin
              pv := PForthValue(PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^);
              if pv^.VType in [ftCodeAddr, ftObject] then
                raise Exception.Create('SAVE-IMAGE: ' + w^.Name +
                  ' uses a quotation or execution-token literal, not yet imageable');
              Inc(j, 2);
            end
            else if (cell = pStoreToValue) then
            begin
              pv := PForthValue(PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^);
              if FindValueCellOwner(pv) = nil then
                raise Exception.Create('SAVE-IMAGE: ' + w^.Name +
                  ' stores into a cell with no owning VALUE or DEFER word');
              Inc(j, 2);
            end
            else if (cell = pBranch) or (cell = p0Branch) or (cell = pLoop)
                 or (cell = pEnterLocals) or (cell = pPushLocal)
                 or (cell = pRunImm) or (cell = pCompWord) then
              Inc(j, 2)
            else
              Inc(j, 1);
          end;
        end;
      WK_CONST, WK_VALUE:
        begin
          pv := PForthValue(w^.Param);
          if pv^.VType in [ftCodeAddr, ftObject] then
            raise Exception.Create('SAVE-IMAGE: ' + w^.Name +
              ' holds an execution token or object, not yet imageable');
        end;
      WK_DEFER, WK_VAR, WK_CREATE:
        begin
          if (WordKind(w) = WK_CREATE) and (PCreateData(w^.Param)^.DoesCode <> nil) then
            raise Exception.Create('SAVE-IMAGE: ' + w^.Name +
              ' was built with DOES>, not yet imageable');
        end;
    else
      raise Exception.Create('SAVE-IMAGE: ' + w^.Name +
        ' is a kind of definition the image does not yet cover');
    end;
  end;
end;

(* Size of a VARIABLE/BUFFER: word, from its heap symbol. *)
function VarSizeOf(addr: Integer): Integer;
var hs: PHeapSymbol;
begin
  hs := HeapSymbols;
  while hs <> nil do
  begin
    if hs^.Addr = addr then Exit(hs^.Size);
    hs := hs^.Prev;
  end;
  Result := SizeOf(Integer);
end;

procedure WrColonBody(var F: File; w: PWord);
var
  body: PPWord;
  cell, opnd: PWord;
  j, idx: Integer;
  pv: PForthValue;
begin
  body := PPWord(w^.Param);
  WrIntF(F, w^.BodyLen);
  j := 0;
  while j < w^.BodyLen do
  begin
    cell := PPWord(PByte(body) + j * SizeOf(PWord))^;
    (* the op or call cell itself is always a word reference *)
    WrByteF(F, CK_WORDREF); WrWordRefF(F, cell);
    if cell = pLit then
    begin
      pv := PForthValue(PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^);
      WrByteF(F, CK_LITVAL); WrValueF(F, pv^);
      Inc(j, 2);
    end
    else if cell = pStoreToValue then
    begin
      pv := PForthValue(PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^);
      WrByteF(F, CK_TOCELL); WrWordRefF(F, FindValueCellOwner(pv));
      Inc(j, 2);
    end
    else if (cell = pBranch) or (cell = p0Branch) or (cell = pLoop) then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      idx := (PByte(opnd) - PByte(body)) div SizeOf(PWord);
      if (idx < 0) or (idx > w^.BodyLen) then
        raise Exception.Create('SAVE-IMAGE: ' + w^.Name + ' has an out-of-range branch');
      WrByteF(F, CK_BRANCH); WrIntF(F, idx);
      Inc(j, 2);
    end
    else if (cell = pEnterLocals) or (cell = pPushLocal) then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      WrByteF(F, CK_INT); WrIntF(F, PtrInt(opnd));
      Inc(j, 2);
    end
    else if (cell = pRunImm) or (cell = pCompWord) then
    begin
      opnd := PPWord(PByte(body) + (j + 1) * SizeOf(PWord))^;
      WrByteF(F, CK_WORDREF); WrWordRefF(F, opnd);
      Inc(j, 2);
    end
    else
      Inc(j, 1);
  end;
end;

procedure SaveImage(const FileName: String);
var
  F: File;
  i, heapLen: Integer;
  w: PWord;
begin
  CollectAndCheckDelta;  (* raises before any file is created if unsupported *)

  AssignFile(F, FileName);
  {$I-} Rewrite(F, 1); {$I+}
  if IOResult <> 0 then raise Exception.Create('Failed to create image file: ' + FileName);
  try
    WrIntF(F, IMAGE_MAGIC);
    WrIntF(F, IMAGE_VERSION);
    WrIntF(F, BaseFingerprint);
    WrIntF(F, BaseHeapPtr);
    heapLen := HeapPtr - BaseHeapPtr;
    WrIntF(F, heapLen);
    if heapLen > 0 then WrBytes(F, Heap[BaseHeapPtr], heapLen);

    WrIntF(F, Length(ImgDelta));
    for i := 0 to High(ImgDelta) do
    begin
      w := ImgDelta[i];
      WrStrF(F, w^.Name);
      if w^.IsImmediate then WrByteF(F, 1) else WrByteF(F, 0);
      WrByteF(F, WordKind(w));
      case WordKind(w) of
        WK_COLON:  WrColonBody(F, w);
        WK_CONST, WK_VALUE: WrValueF(F, PForthValue(w^.Param)^);
        WK_DEFER:
          begin
            if PForthValue(w^.Param)^.CodeAddr = nil then WrWordRefF(F, nil)
            else WrWordRefF(F, PWord(PForthValue(w^.Param)^.CodeAddr));
          end;
        WK_VAR:
          begin
            WrIntF(F, Integer(PtrUInt(w^.Param)));
            WrIntF(F, VarSizeOf(Integer(PtrUInt(w^.Param))));
          end;
        WK_CREATE: WrIntF(F, PCreateData(w^.Param)^.DataAddr);
      end;
    end;
  finally
    CloseFile(F);
  end;
  WriteLn(EngineOut, 'Saved ', Length(ImgDelta), ' definition(s) and ', heapLen,
    ' heap byte(s) to "', FileName, '".');
end;

(* Rebuild one colon body from the stream into a fresh cell array. Branch
   targets are read as indices and relocated after every cell is in place. *)
function RdColonBody(var F: File): PPWord;
var
  len, j, idx: Integer;
  arr: PPWord;
  ctag: Byte;
  brPos, brTgt: array of Integer;
  nbr: Integer;
  pv: PForthValue;
  owner: PWord;
begin
  len := RdIntF(F);
  if (len < 0) or (len > MAX_COMPILE_BUF) then
    raise Exception.Create('Corrupt image: bad body length');
  GetMem(arr, len * SizeOf(PWord));
  SetLength(brPos, len);
  SetLength(brTgt, len);
  nbr := 0;
  for j := 0 to len - 1 do
  begin
    ctag := RdByteF(F);
    case ctag of
      CK_WORDREF:
        PPWord(PByte(arr) + j * SizeOf(PWord))^ := RdWordRefF(F);
      CK_LITVAL:
        begin
          New(pv);
          pv^ := RdValueF(F);
          PPWord(PByte(arr) + j * SizeOf(PWord))^ := PWord(pv);
        end;
      CK_TOCELL:
        begin
          owner := RdWordRefF(F);
          if owner = nil then raise Exception.Create('Corrupt image: TO cell has no owner');
          PPWord(PByte(arr) + j * SizeOf(PWord))^ := PWord(owner^.Param);
        end;
      CK_BRANCH:
        begin
          idx := RdIntF(F);
          if (idx < 0) or (idx > len) then
            raise Exception.Create('Corrupt image: branch target out of range');
          brPos[nbr] := j; brTgt[nbr] := idx; Inc(nbr);
          PPWord(PByte(arr) + j * SizeOf(PWord))^ := nil;
        end;
      CK_INT:
        PPWord(PByte(arr) + j * SizeOf(PWord))^ := PWord(PtrInt(RdIntF(F)));
    else
      raise Exception.Create('Corrupt image: bad body cell');
    end;
  end;
  for j := 0 to nbr - 1 do
    PPWord(PByte(arr) + brPos[j] * SizeOf(PWord))^ :=
      PWord(PByte(arr) + brTgt[j] * SizeOf(PWord));
  Result := arr;
end;

procedure LoadImage(const FileName: String);
var
  F: File;
  magic, ver, fp, savedBase, heapLen, count, i: Integer;
  nm: ShortString;
  kinds: array of Byte;
  deferTag: array of Byte;
  deferName: array of ShortString;
  deferIdx: array of Integer;
  w: PWord;
  pv: PForthValue;
  cd: PCreateData;
  addr, sz: Integer;
  xt: PWord;
begin
  if not FileExists(FileName) then raise Exception.Create('File not found: ' + FileName);
  AssignFile(F, FileName);
  {$I-} Reset(F, 1); {$I+}
  if IOResult <> 0 then raise Exception.Create('Failed to open image file: ' + FileName);
  try
    magic := RdIntF(F);
    if magic <> IMAGE_MAGIC then raise Exception.Create('Not a TFC image: ' + FileName);
    ver := RdIntF(F);
    if ver <> IMAGE_VERSION then raise Exception.Create('Unsupported image version');
    fp := RdIntF(F);
    if fp <> BaseFingerprint then
      raise Exception.Create('Image is from an incompatible tfc build');
    savedBase := RdIntF(F);
    if savedBase <> BaseHeapPtr then
      raise Exception.Create('Image base heap mark does not match this build');

    (* Reset only once the header has validated, so a bad file leaves the live
       engine untouched. *)
    ResetEngine;

    heapLen := RdIntF(F);
    if (heapLen < 0) or (BaseHeapPtr + heapLen > GC_BASE) then
      raise Exception.Create('Corrupt image: bad heap length');
    if heapLen > 0 then RdBytes(F, Heap[BaseHeapPtr], heapLen);
    HeapPtr := BaseHeapPtr + heapLen;

    count := RdIntF(F);
    if (count < 0) or (count > 100000) then
      raise Exception.Create('Corrupt image: bad definition count');
    SetLength(ImgWordPtrs, count);
    SetLength(kinds, count);
    SetLength(deferTag, count);
    SetLength(deferName, count);
    SetLength(deferIdx, count);

    (* One pass is enough: references in a colon body are always to an earlier
       word or to the word itself, and a VALUE targeted by (TO) is defined
       earlier, so by the time a record is read its targets already have stubs.
       The stub is registered in ImgWordPtrs before its body is read, so a
       recursive self-reference resolves. A DEFER's execution token is the one
       reference that may point forward (it was set by IS to any word), so its
       raw form is buffered here and resolved in a short second pass. *)
    for i := 0 to count - 1 do
    begin
      nm := RdStrF(F);
      New(w);
      w^.Name := UpperCase(nm);
      w^.IsImmediate := RdByteF(F) <> 0;
      w^.IsTargetMacro := False;
      w^.BodyLen := 0;
      w^.Param := nil;
      w^.Code := @OpExit;   (* placeholder until the kind is known *)
      kinds[i] := RdByteF(F);
      deferTag[i] := WR_NIL;
      (* Register the stub and link it now, before reading a body that might
         reference it (RECURSE). *)
      w^.Prev := ForthWordList^.Head;
      ForthWordList^.Head := w;
      ImgWordPtrs[i] := w;
      case kinds[i] of
        WK_COLON:
          begin
            w^.Code := @OpDoCol;
            w^.Param := RdColonBody(F);
          end;
        WK_CONST:
          begin
            w^.Code := @OpConstRuntime;
            New(pv); pv^ := RdValueF(F); w^.Param := pv;
          end;
        WK_VALUE:
          begin
            w^.Code := @OpValueRuntime;
            New(pv); pv^ := RdValueF(F); w^.Param := pv;
          end;
        WK_DEFER:
          begin
            w^.Code := @OpDeferRuntime;
            New(pv); pv^.VType := ftCodeAddr; pv^.CodeAddr := nil; w^.Param := pv;
            (* Buffer the xt reference; resolve after all stubs exist. *)
            deferTag[i] := RdByteF(F);
            case deferTag[i] of
              WR_USER: deferIdx[i] := RdIntF(F);
              WR_BASE: deferName[i] := RdStrF(F);
              WR_NIL:  ;
            else
              raise Exception.Create('Corrupt image: bad DEFER reference');
            end;
          end;
        WK_VAR:
          begin
            w^.Code := @OpVarRuntime;
            addr := RdIntF(F);
            sz := RdIntF(F);
            w^.Param := Pointer(PtrUInt(addr));
            RegisterHeapSymbol(w^.Name, addr, sz, ftInteger);
          end;
        WK_CREATE:
          begin
            w^.Code := @OpCreateRuntime;
            New(cd);
            cd^.DataAddr := RdIntF(F);
            cd^.DoesCode := nil;
            w^.Param := cd;
          end;
      else
        raise Exception.Create('Corrupt image: unknown definition kind');
      end;
    end;

    (* Resolve the buffered DEFER targets now that every stub exists. *)
    for i := 0 to count - 1 do
    begin
      if kinds[i] = WK_DEFER then
      begin
        case deferTag[i] of
          WR_NIL:  xt := nil;
          WR_USER:
            begin
              if (deferIdx[i] < 0) or (deferIdx[i] > High(ImgWordPtrs)) then
                raise Exception.Create('Corrupt image: DEFER index out of range');
              xt := ImgWordPtrs[deferIdx[i]];
            end;
          WR_BASE:
            begin
              xt := FindBaseWord(deferName[i]);
              if xt = nil then
                raise Exception.Create('Image needs a base word this build lacks: ' + deferName[i]);
            end;
        else
          xt := nil;
        end;
        PForthValue(ImgWordPtrs[i]^.Param)^.CodeAddr := xt;
      end;
    end;
  finally
    CloseFile(F);
  end;
  WriteLn(EngineOut, 'Loaded ', count, ' definition(s) and ', heapLen,
    ' heap byte(s) from "', FileName, '".');
end;

procedure OpSaveImage; (* SAVE-IMAGE ( filename-str -- ) or SAVE-IMAGE <name> *)
var FileName: ShortString;
begin
  FileName := FileNameArg;
  if Trim(FileName) = '' then FileName := 'IMAGE.TFI';
  SaveImage(FileName);
end;

procedure OpLoadImage; (* LOAD-IMAGE ( filename-str -- ) or LOAD-IMAGE <name> *)
var FileName: ShortString;
begin
  FileName := FileNameArg;
  if Trim(FileName) = '' then raise Exception.Create('LOAD-IMAGE requires a filename');
  LoadImage(FileName);
end;

procedure InitDictionary;
var
  w: PWord;
begin
  ForthWordList := CreateWordList('FORTH');
  CurrentWordList := ForthWordList;
  SearchOrderCount := 1;
  SearchOrder[1] := ForthWordList;

  AddWord('(DOCOL)', @OpDoCol);
  pExit         := AddWord('EXIT', @OpExit);
  pLit          := AddWord('(LIT)', @OpLit);
  pBranch       := AddWord('(BRANCH)', @OpBranch);
  p0Branch      := AddWord('(0BRANCH)', @Op0Branch);
  pDo           := AddWord('(DO)', @OpDo);
  pLoop         := AddWord('(LOOP)', @OpLoop);
  pCatchSuccess := AddWord('(CATCH-SUCCESS)', @OpCatchSuccess);
  pRunImm       := AddWord('(RUN-IMM)', @OpRunImm);
  pCompWord     := AddWord('(COMP-WORD)', @OpCompWord);
  pEnterLocals  := AddWord('(ENTER-LOCALS)', @OpEnterLocals);
  pExitLocals   := AddWord('(EXIT-LOCALS)', @OpExitLocals);
  pPushLocal    := AddWord('(PUSH-LOCAL)', @OpPushLocal);

  (* Stack Shuffling *)
  AddWord('DROP', @OpDrop);
  AddWord('DUP', @OpDup);
  AddWord('SWAP', @OpSwap);
  AddWord('OVER', @OpOver);
  AddWord('PICK', @OpPick);
  AddWord('ROLL', @OpRoll);
  AddWord('>R', @OpToR);
  AddWord('R>', @OpRFrom);
  AddWord('R@', @OpRFetch);

  (* Math & Logic *)
  AddWord('+', @OpAdd);
  AddWord('-', @OpSub);
  AddWord('*', @OpMul);
  AddWord('/', @OpDiv);
  AddWord('MOD', @OpMod);
  AddWord('LSHIFT', @OpLShift);
  AddWord('RSHIFT', @OpRShift);
  AddWord('=', @OpEqual);
  AddWord('<', @OpLessThan);
  AddWord('>', @OpGreaterThan);

  (* Advanced Math *)
  AddWord('SIN', @OpSin);
  AddWord('COS', @OpCos);
  AddWord('SQRT', @OpSqrt);
  AddWord('POW', @OpPow);

  (* Conversions & Strings *)
  AddWord('>INT', @OpToInt);
  AddWord('>REAL', @OpToReal);
  AddWord('>STR', @OpToStr);
  AddWord('STRLEN', @OpStrLen);
  AddWord('CONCAT', @OpConcat);
  AddWord('SUBSTR', @OpSubstr);

  (* Output *)
  AddWord('.', @OpPrint);
  AddWord('CR', @OpCR);
  AddWord('.S', @OpDotS);
  AddWord('DEPTH', @OpDepth);

  (* Memory / Heap *)
  AddWord('HERE', @OpHere);
  AddWord('ALLOT', @OpAllot);
  AddWord('!', @OpStore);
  AddWord('@', @OpFetch);
  AddWord('C!', @OpCStore);
  AddWord('C@', @OpCFetch);
  AddWord('F!', @OpFStore);
  AddWord('F@', @OpFFetch);

  (* File I/O & Scripting *)
  AddWord('INCLUDE', @OpInclude);
  AddWord('OPEN-FILE', @OpOpenFile);
  AddWord('CLOSE-FILE', @OpCloseFile);
  AddWord('READ-LINE', @OpReadLine);
  AddWord('WRITE-LINE', @OpWriteLine);

  (* Exception Handling *)
  AddWord('CATCH', @OpCatch);
  AddWord('THROW', @OpThrow);
  AddWord('RECOVER', @OpRecover);
  AddWord('RECOVER-WHY', @OpRecoverWhy);
  AddWord('ABORT', @OpAbort);
  AddWord('?ABORT', @OpQAbort);
  AddWord('TYPE', @OpType);
  AddWord('''', @OpTick);
  AddWord('['']', @OpBracketTick, True);
  AddWord('EXECUTE', @OpExecute);
  AddWord('>BODY', @OpToBody);

  (* Vocabularies *)
  AddWord('WORDLIST', @OpWordList);
  AddWord('GET-CURRENT', @OpGetCurrent);
  AddWord('SET-CURRENT', @OpSetCurrent);
  AddWord('DEFINITIONS', @OpDefinitions);
  AddWord('ALSO', @OpAlso);
  AddWord('ONLY', @OpOnly);
  AddWord('FORTH', @OpForth);
  AddWord('GET-ORDER', @OpGetOrder);
  AddWord('SET-ORDER', @OpSetOrder);
  AddWord('ORDER', @OpOrder);
  AddWord('VOCABULARY', @OpVocabulary);

  (* Compiler Control Immediates *)
  AddWord(':', @OpColon);
  AddWord(';', @OpSemicolon, True);
  AddWord('IF', @OpIf, True);
  AddWord('ELSE', @OpElse, True);
  AddWord('THEN', @OpThen, True);
  AddWord('DO', @OpCompDo, True);
  AddWord('LOOP', @OpCompLoop, True);
  AddWord('I', @OpI);
  AddWord('J', @OpJ);
  AddWord('VEC-NEW', @OpVecNew);
  AddWord('VEC-PUSH', @OpVecPush);
  AddWord('VEC-AT', @OpVecAt);
  AddWord('VEC-SET', @OpVecSet);
  AddWord('VEC-LEN', @OpVecLen);
  AddWord('VEC-POP', @OpVecPop);
  AddWord('VEC-EACH', @OpVecEach);
  AddWord('BEGIN', @OpBegin, True);
  AddWord('WHILE', @OpWhile, True);
  AddWord('REPEAT', @OpRepeat, True);
  AddWord('UNTIL', @OpUntil, True);
  AddWord('IMMEDIATE', @OpImmediate);
  AddWord('TMACRO', @OpTargetMacro);
  AddWord('RECURSE', @OpRecurse, True);
  AddWord('POSTPONE', @OpPostpone, True);
  AddWord('{', @OpLocalsStart, True);
  AddWord('[:', @OpQuoteStart, True);
  AddWord(';]', @OpQuoteEnd, True);

  (* Comments *)
  AddWord('\', @OpLineComment, True);
  AddWord('(', @OpParenComment, True);

  (* Debugging & Inspection *)
  AddWord('.TYPES', @OpInspectStack);
  AddWord('INSPECT-STACK', @OpInspectStack);
  AddWord('.RTYPES', @OpInspectReturnStack);
  AddWord('INSPECT-RSTACK', @OpInspectReturnStack);
  AddWord('WORDS', @OpWords);
  AddWord('VLIST', @OpWords);
  AddWord('SEE', @OpSee);
  AddWord('DUMP', @OpDump);
  AddWord('.HEAP', @OpDump);

  (* Text Editor *)
  AddWord('EDIT', @OpEditMode);
  AddWord('LIST', @OpEditList);
  AddWord('CLEAR', @OpEditClear);
  AddWord('APPEND', @OpEditAppend);
  AddWord('DELETE-LINE', @OpEditDelete);
  AddWord('INSERT-LINE', @OpEditInsert);
  AddWord('RUN', @OpEditRun);
  AddWord('SAVE-BUF', @OpEditSave);
  AddWord('LOAD-BUF', @OpEditLoad);
  AddWord('FIND-REPLACE', @OpEditFindReplace);

  (* Named Heap Variables *)
  AddWord('VARIABLE', @OpVariable);
  AddWord('BUFFER:', @OpBuffer);
  AddWord('.VARS', @OpVars);
  AddWord('VARS', @OpVars);

  (* Number base: BASE is a heap variable holding the radix. HEX/DECIMAL/etc.
     are prelude words that store into it. Allocate its cell and seed it to 10
     before the prelude or any number is processed. *)
  BaseVarAddr := HeapPtr;
  Inc(HeapPtr, SizeOf(Integer));
  PInteger(@Heap[BaseVarAddr])^ := 10;
  w := AddWord('BASE', @OpVarRuntime);
  w^.Param := Pointer(PtrUInt(BaseVarAddr));
  RegisterHeapSymbol('BASE', BaseVarAddr, SizeOf(Integer), ftInteger);
  AddWord('.R', @OpDotR);
  AddWord('U.R', @OpUDotR);
  AddWord('<#', @OpPicStart);
  AddWord('#', @OpPicDigit);
  AddWord('#S', @OpPicDigits);
  AddWord('HOLD', @OpHold);
  AddWord('SIGN', @OpSign);
  AddWord('#>', @OpPicEnd);

  (* Constants and settable values *)
  AddWord('CONSTANT', @OpConstant);
  AddWord('VALUE', @OpValue);
  AddWord('TO', @OpTo, True);
  pStoreToValue := AddWord('(TO)', @OpStoreToValue);

  (* Deferred (vectored) words *)
  AddWord('DEFER', @OpDefer);
  AddWord('IS', @OpIs, True);

  (* CREATE / DOES> and data-space commas *)
  AddWord('CREATE', @OpCreate);
  AddWord('DOES>', @OpDoes);
  AddWord(',', @OpComma);
  AddWord('C,', @OpCComma);

  (* Byte-heap block operations and address arithmetic *)
  AddWord('CELL+', @OpCellPlus);
  AddWord('FILL', @OpFill);
  AddWord('MOVE', @OpMove);
  AddWord('CMOVE', @OpCMove);

  (* Records *)
  AddWord('STRUCT', @OpStruct);
  AddWord('FIELD', @OpField);
  AddWord('END-STRUCT', @OpEndStruct);

  (* Objects *)
  AddWord('OBJECT', @OpObjectDef);
  AddWord('END-OBJECT', @OpEndObject);
  AddWord('NEW', @OpNew);
  AddWord('M:', @OpMethodDef);
  AddWord('SUPER', @OpSuper, True);
  AddWord('SEALED', @OpSealed);
  AddWord('COPY', @OpCopy);
  AddWord('DEEP-COPY', @OpDeepCopy);

  (* Free-List Heap Allocator *)
  AddWord('ALLOC', @OpAlloc);
  AddWord('FREE', @OpFree);
  AddWord('.HEAPMAP', @OpHeapMap);

  (* 64x16 Block Editor *)
  AddWord('BLOCK-FILE', @OpBlockFile);
  AddWord('LOAD-BLOCK', @OpLoadBlock);
  AddWord('SAVE-BLOCK', @OpSaveBlock);
  AddWord('LIST-BLOCK', @OpListBlock);
  AddWord('EDIT-BLOCK', @OpEditBlock);
  AddWord('EVAL-BLOCK', @OpEvaluateBlock);

  (* Metacompiler *)
  AddWord('T:', @OpTargetColon);
  AddWord('TCREATE', @OpTargetCreate);
  AddWord('TVARIABLE', @OpTargetVariable);
  AddWord('TCONSTANT', @OpTargetConstant);
  AddWord('THERE', @OpTargetHere);
  AddWord('TALLOT', @OpTargetAllot);
  AddWord('T,', @OpTargetComma);
  AddWord('TC,', @OpTargetCComma);
  AddWord('T@', @OpTargetFetch);
  AddWord('T!', @OpTargetStore);
  AddWord('TOPCODE', @OpTargetOpcode, True);
  AddWord('T''', @OpTargetTick);
  AddWord('RUN-TARGET', @OpRunTarget);
  AddWord('TWORDS', @OpTargetWords);
  AddWord('SAVE-TARGET', @OpSaveTargetImage);
  AddWord('LOAD-TARGET', @OpLoadTargetImage);
  AddWord('SAVE-IMAGE', @OpSaveImage);
  AddWord('LOAD-IMAGE', @OpLoadImage);
  AddWord('.THEAP', @OpTargetHeapDump);
  AddWord('TSEE', @OpTargetSee);
end;

(* --- Token Processing & Parser --- *)

(* Parse an integer literal in the given base. Base 10 uses the standard parser
   (so it keeps accepting the full Int64 range and its sign rules); other bases
   accept an optional leading sign and digits valid in that base, case
   insensitive. Returns False when the token is not an integer in this base. *)
(* Parse an integer literal. Digits are read in the given base, case
   insensitive. A base-override prefix sets the base for this number regardless
   of BASE: # decimal, $ hex, % binary (Forth 2012). An optional sign may come
   before or after the prefix. Returns False when the token is not an integer. *)
function TryParseIntInBase(const Token: ShortString; Base: Integer; out Val: Int64): Boolean;
var
  i, start, d, eff: Integer;
  neg, hadSign, hadPrefix: Boolean;
  acc: Int64;
  c: Char;
begin
  if (Base < 2) or (Base > 36) then Base := 10;
  if Token = '' then Exit(False);

  start := 1;
  neg := False;
  hadSign := False;
  if (Token[start] = '-') or (Token[start] = '+') then
  begin
    neg := Token[start] = '-';
    hadSign := True;
    Inc(start);
  end;

  eff := Base;
  hadPrefix := False;
  if start <= Length(Token) then
  begin
    case Token[start] of
      '#': begin eff := 10; hadPrefix := True; end;
      '$': begin eff := 16; hadPrefix := True; end;
      '%': begin eff := 2;  hadPrefix := True; end;
    end;
    if hadPrefix then Inc(start);
  end;

  (* A sign is allowed after the prefix too, as in $-FF, if not already given. *)
  if hadPrefix and (not hadSign) and (start <= Length(Token))
     and ((Token[start] = '-') or (Token[start] = '+')) then
  begin
    neg := Token[start] = '-';
    Inc(start);
  end;

  if start > Length(Token) then Exit(False);   (* nothing but a sign and/or prefix *)

  acc := 0;
  for i := start to Length(Token) do
  begin
    c := UpCase(Token[i]);
    if (c >= '0') and (c <= '9') then d := Ord(c) - Ord('0')
    else if (c >= 'A') and (c <= 'Z') then d := Ord(c) - Ord('A') + 10
    else Exit(False);
    if d >= eff then Exit(False);
    acc := acc * eff + d;
  end;
  if neg then acc := -acc;
  Val := acc;
  Result := True;
end;

procedure ProcessToken(Token: ShortString);
var
  w: PWord;
  dVal: Int64;
  rVal: Real;
  ValPtr: PForthValue;
  SingleCode: array[0..1] of PWord;
  SavedOuterIP: PPWord;
  li: Integer;
begin
  if Token = '' then Exit;

  (* In target-compilation mode, every token is cross-compiled into the
     target image rather than interpreted or compiled in the host. *)
  if TargetCompiling then
  begin
    CompileTargetToken(Token);
    Exit;
  end;

  if (State = 1) and (CompilingWordName = '') then
  begin
    CompilingWordName := Token;
    Exit;
  end;

  (* A reference to a declared local compiles a fetch and shadows the
     dictionary, so a local may share a name with an existing word. *)
  if State = 1 then
  begin
    li := FindLocal(Token);
    if li >= 0 then
    begin
      CompileBuffer[CompilePtr] := pPushLocal; Inc(CompilePtr);
      CompileBuffer[CompilePtr] := PWord(PtrInt(li)); Inc(CompilePtr);
      Exit;
    end;
  end;

  w := FindWord(Token);

  if w <> nil then
  begin
    if State = 0 then
    begin
      (* Run every interpreted word through the engine so that words which
         redirect IP (EXECUTE, CATCH, THROW) behave the same at the top
         level as they do inside a colon definition.  Save and restore the
         caller's IP so a word that reenters the interpreter (RUN, INCLUDE)
         does not corrupt an engine loop running above us. *)
      SavedOuterIP := IP;
      SingleCode[0] := w;
      SingleCode[1] := nil;
      IP := @SingleCode[0];
      ExecuteEngine;
      IP := SavedOuterIP;
    end
    else
    begin
      if w^.IsImmediate then
      begin
        (* Run immediate words through the engine so immediate colon words
           (CASE/OF/ENDOF/ENDCASE) execute their bodies, not just their header.
           Save and restore IP so a word that reenters here is not corrupted. *)
        SavedOuterIP := IP;
        SingleCode[0] := w;
        SingleCode[1] := nil;
        IP := @SingleCode[0];
        ExecuteEngine;
        IP := SavedOuterIP;
      end
      else
      begin
        CompileBuffer[CompilePtr] := w;
        Inc(CompilePtr);
      end;
    end;
  end
  else if (Length(Token) >= 2) and (Token[1] = '"') and (Token[Length(Token)] = '"') then
  begin
    New(ValPtr);
    ValPtr^ := MakeString(Copy(Token, 2, Length(Token) - 2));
    if State = 0 then PushD(ValPtr^)
    else
    begin
      CompileBuffer[CompilePtr] := pLit; Inc(CompilePtr);
      CompileBuffer[CompilePtr] := PWord(ValPtr); Inc(CompilePtr);
    end;
  end
  else if TryParseIntInBase(Token, CurrentBase, dVal) then
  begin
    (* An Int is 32-bit in v2. A literal that does not fit is an error, matching
       the type gate, rather than silently widening to a double-cell integer. *)
    if (dVal > High(Integer)) or (dVal < Low(Integer)) then
      raise Exception.Create('integer literal out of 32-bit range: ' + Token);
    New(ValPtr);
    ValPtr^ := MakeInt(Integer(dVal));
    if State = 0 then PushD(ValPtr^)
    else
    begin
      CompileBuffer[CompilePtr] := pLit; Inc(CompilePtr);
      CompileBuffer[CompilePtr] := PWord(ValPtr); Inc(CompilePtr);
    end;
  end
  else if TryStrToFloat(Token, rVal) then
  begin
    New(ValPtr);
    ValPtr^ := MakeReal(rVal);
    if State = 0 then PushD(ValPtr^)
    else
    begin
      CompileBuffer[CompilePtr] := pLit; Inc(CompilePtr);
      CompileBuffer[CompilePtr] := PWord(ValPtr); Inc(CompilePtr);
    end;
  end
  else
    raise EUnknownWord.Create('Unknown word: ' + Token);
end;

procedure ProcessLine(Line: String);
var
  i, len, n: Integer;
  Token: ShortString;
  InString: Boolean;
  toks: array of ShortString;
  savedToks: array of ShortString;
  savedCount, savedIndex: Integer;

  procedure Emit;
  begin
    if Token <> '' then
    begin
      SetLength(toks, n + 1);
      toks[n] := Token;
      Inc(n);
      Token := '';
    end;
  end;

begin
  (* Split the line into tokens first, keeping quoted strings intact.
     Buffering the whole line lets parsing words read ahead with
     NextRawToken. *)
  SetLength(toks, 0);
  n := 0;
  Token := '';
  InString := False;
  len := Length(Line);
  for i := 1 to len do
  begin
    if Line[i] = '"' then
    begin
      InString := not InString;
      Token := Token + Line[i];
    end
    else if (Line[i] <= ' ') and not InString then
      Emit
    else
      Token := Token + Line[i];
  end;
  Emit;

  (* Process the buffered tokens, saving any parse area already in flight
     so INCLUDE and RUN can reenter ProcessLine safely. *)
  savedToks := ParseTokens;
  savedCount := ParseCount;
  savedIndex := ParseIndex;
  ParseTokens := toks;
  ParseCount := n;
  ParseIndex := 0;
  try
    while ParseIndex < ParseCount do
      ProcessToken(NextRawToken);
  finally
    ParseTokens := savedToks;
    ParseCount := savedCount;
    ParseIndex := savedIndex;
  end;
end;

(* --- Prelude --- *)

(* Higher-level words defined in Forth rather than Pascal.  The source is
   amalgamated into the binary and compiled at startup, right after the Pascal
   primitives are installed, so the engine boots into a fuller language without
   depending on an external file.  New convenience words belong here, not in a
   new Pascal Op procedure. *)
const
  PRELUDE: array[1..31] of ShortString = (
    (* Number radix selectors: store the radix into the BASE variable. *)
    ': DECIMAL 10 BASE ! ;',
    ': HEX 16 BASE ! ;',
    ': BINARY 2 BASE ! ;',
    ': OCTAL 8 BASE ! ;',
    ': NIP SWAP DROP ;',          (* ( a b -- b ) *)
    ': TUCK SWAP OVER ;',         (* ( a b -- b a b ) *)
    ': 2DROP DROP DROP ;',        (* ( a b -- ) *)
    ': 2DUP OVER OVER ;',         (* ( a b -- a b a b ) *)
    ': ROT >R SWAP R> SWAP ;',    (* ( a b c -- b c a ) *)
    ': -ROT ROT ROT ;',           (* ( a b c -- c a b ) *)
    (* Cell arithmetic and in-place add over the byte heap (need ROT). *)
    ': CELLS 4 * ;',              (* ( n -- n*4 )  a cell is 4 bytes *)
    ': +! DUP @ ROT + SWAP ! ;',  (* ( n addr -- )  add n to the cell at addr *)
    ': NEGATE 0 SWAP - ;',        (* ( n -- -n ) *)
    ': 1+ 1 + ;',                 (* ( n -- n+1 ) *)
    ': 1- 1 - ;',                 (* ( n -- n-1 ) *)
    ': 0= 0 = ;',                 (* ( n -- flag ) *)
    ': 0< 0 < ;',
    ': 0> 0 > ;',
    ': <> = 0= ;',                (* ( a b -- flag ) *)
    ': <= > 0= ;',
    ': >= < 0= ;',
    ': ?DUP DUP IF DUP THEN ;',   (* ( n -- n n | 0 ) duplicate if non-zero *)
    (* Everyday arithmetic helpers over the primitives above. *)
    ': ABS DUP 0< IF NEGATE THEN ;',   (* ( n -- |n| ) *)
    ': MIN 2DUP > IF SWAP THEN DROP ;',(* ( a b -- min ) *)
    ': MAX 2DUP < IF SWAP THEN DROP ;',(* ( a b -- max ) *)
    ': 2* 2 * ;',                 (* ( n -- n*2 ) *)
    ': 2/ 2 / ;',                 (* ( n -- n/2 ) *)
    (* CASE / OF / ENDOF / ENDCASE, the classic high-level definition built on
       POSTPONE.  CASE pushes a 0 sentinel; each OF compiles a test that drops
       the selector and runs the clause on a match; ENDCASE resolves every
       clause's forward branch with a THEN. *)
    ': CASE 0 ; IMMEDIATE',
    ': OF POSTPONE OVER POSTPONE = POSTPONE IF POSTPONE DROP ; IMMEDIATE',
    ': ENDOF POSTPONE ELSE ; IMMEDIATE',
    ': ENDCASE POSTPONE DROP BEGIN ?DUP WHILE POSTPONE THEN REPEAT ; IMMEDIATE'
  );

procedure LoadPrelude;
var
  i: Integer;
begin
  for i := Low(PRELUDE) to High(PRELUDE) do
  begin
    try
      ProcessLine(PRELUDE[i]);
    except
      on E: Exception do
        raise Exception.CreateFmt('prelude line %d failed: %s' + LineEnding +
          '  %s', [i, E.Message, PRELUDE[i]]);
    end;
  end;
end;

(* Load one line of the baked library through the type gate, so its definitions
   enter the checker's accepted context and become callable from v2 source. A
   baked library must therefore be valid v2: a line the gate rejects stops the
   boot with an error naming it, rather than defining a word the gate cannot see. *)
procedure BakeLine(const Line: String);
begin
  if RunProtected(Line) <> rrOk then
    raise Exception.Create('baked library line rejected by the type gate: ' + Line);
end;

(* A user library baked into the binary at build time. `make LIB=yourlib.fth`
   amalgamates a Forth source file into userlib.inc as a sequence of BakeLine
   calls, run here right after the prelude and through the gate (unlike the
   prelude, which bypasses it), so a rebundled tfc boots with those words defined
   and known to the type checker. With no library baked in, userlib.inc is an
   empty stub and this is a no-op. *)
procedure LoadUserLib;
begin
  try
    {$I userlib.inc}
  except
    on E: Exception do
      raise Exception.Create('baked library failed: ' + E.Message);
  end;
end;

(* --- Output routing ---------------------------------------------------- *)

(* All engine console output goes to EngineOut, a text device whose handler
   forwards each chunk to TfcOnOutput when a host set it, or to standard output
   otherwise. A one-byte buffer keeps output unbuffered, so a prompt reaches the
   terminal before input is read, and a capturing host sees output as it is
   produced. Writes to explicit files (SAVE-BUF, the block editor) bypass this
   and stay on their own file handles. *)

function EngineOutOpen(var T: TextRec): LongInt;
begin
  T.Mode := fmOutput;
  EngineOutOpen := 0;
end;

function EngineOutFlush(var T: TextRec): LongInt;
var
  S: AnsiString;
begin
  if T.BufPos > 0 then
  begin
    SetString(S, PAnsiChar(T.BufPtr), T.BufPos);
    T.BufPos := 0;
    if Assigned(TfcOnOutput) then TfcOnOutput(S)
    else System.Write(Output, S);
  end;
  EngineOutFlush := 0;
end;

function EngineOutClose(var T: TextRec): LongInt;
begin
  EngineOutClose := 0;
end;

procedure AssignEngineOut;
begin
  Assign(EngineOut, '');
  TextRec(EngineOut).OpenFunc := @EngineOutOpen;
  TextRec(EngineOut).InOutFunc := @EngineOutFlush;
  TextRec(EngineOut).FlushFunc := @EngineOutFlush;
  TextRec(EngineOut).CloseFunc := @EngineOutClose;
  TextRec(EngineOut).BufSize := 1;
  Rewrite(EngineOut);
end;

(* Build the full engine state. The one entry point a host calls at startup. *)
procedure InitEngine;
begin
  AssignEngineOut;
  InitDictionary;
  InitHeap;
  InitTargetDict;
  LoadPrelude;
  (* The prelude loads through ProcessLine above, bypassing the gate: it is
     trusted and uses words outside the typed core. Turn the gate on now, before
     the baked library, so the baked library is type-checked and its words enter
     the checker's accepted context (V2Accepted), which makes them callable from
     later v2 source. *)
  V2GateEnabled := True;
  V2Accepted := '';
  V2Pending := '';
  InitUnitContext;
  LoadUserLib;
  (* The accepted context now holds the baked library; keep it as the base so a
     ResetEngine returns to it rather than to an empty context. *)
  V2BaseAccepted := V2Accepted;
  CaptureUnitBase;
  (* Remember the pristine state so ResetEngine can return to it. *)
  BaseForthHead := ForthWordList^.Head;
  BaseHeapPtr := HeapPtr;
  BaseHeapSymbols := HeapSymbols;
  BaseObjTypesLen := Length(ObjTypes);
  BaseSelectorsLen := Length(Selectors);
  BaseTargetHead := TargetDict;
  BaseTargetHeapPtr := TargetHeapPtr;
end;

(* Reset the engine to a clean top-level state after an error. *)
procedure ResetAfterError(SavedDSP: Integer);
var
  i: Integer;
begin
  for i := DSP downto SavedDSP + 1 do
    FreeValue(DStack[i]);
  DSP := SavedDSP;
  RSP := 0;
  LoopSP := 0;
  State := 0;
  TargetCompiling := False;
  TCActive := False;
  TCSP := 0;
  LSP := 0;
  LBSP := 0;
  LocalBase := 0;
  QSP := 0;
  pCurrentDef := nil;
  CompilingMethod := False;
  CurObjType := -1;
end;

(* --- Host embedding API: run a word and exchange stack values --- *)

function ExecuteWord(const Name: String): Boolean;
var
  w: PWord;
  SavedOuterIP: PPWord;
  SingleCode: array[0..1] of PWord;
begin
  w := FindWord(Name);
  if w = nil then Exit(False);
  (* Same mechanism the interpreter uses for a top-level word: run it through
     the engine with its own one-slot thread, saving and restoring the caller's
     IP so a reentrant call does not corrupt an engine loop running above. *)
  SavedOuterIP := IP;
  SingleCode[0] := w;
  SingleCode[1] := nil;
  IP := @SingleCode[0];
  try
    ExecuteEngine;
  finally
    IP := SavedOuterIP;
  end;
  Result := True;
end;

procedure TfcPushInt(n: Integer);
begin
  PushD(MakeInt(n));
end;

procedure TfcPushReal(x: Real);
begin
  PushD(MakeReal(x));
end;

procedure TfcPushString(const s: String);
begin
  PushD(MakeString(s));
end;

function TfcPopInt: Integer;
var
  v: TForthValue;
begin
  v := PopD;
  try
    case v.VType of
      ftInteger: Result := v.IntVal;
      ftDouble:  Result := Integer(v.DIntVal);
    else
      raise Exception.Create('TfcPopInt: top of stack is not an integer');
    end;
  finally
    FreeValue(v);
  end;
end;

function TfcPopReal: Real;
var
  v: TForthValue;
begin
  v := PopD;
  try
    case v.VType of
      ftReal:    Result := v.RealVal;
      ftInteger: Result := v.IntVal;
      ftDouble:  Result := v.DIntVal;
    else
      raise Exception.Create('TfcPopReal: top of stack is not numeric');
    end;
  finally
    FreeValue(v);
  end;
end;

function TfcPopString: String;
var
  v: TForthValue;
begin
  v := PopD;
  Result := ValueToString(v);
  FreeValue(v);
end;

function TfcStackDepth: Integer;
begin
  Result := DSP;
end;

function TfcTopKind: TTfcValueKind;
begin
  if DSP <= 0 then Exit(tvkNone);
  case DStack[DSP].VType of
    ftInteger:  Result := tvkInteger;
    ftDouble:   Result := tvkDouble;
    ftReal:     Result := tvkReal;
    ftString:   Result := tvkString;
    ftCodeAddr: Result := tvkCodeAddr;
    ftDataAddr: Result := tvkDataAddr;
    ftObject:   Result := tvkObject;
  else
    Result := tvkNone;
  end;
end;

procedure TfcClearStack;
begin
  while DSP > 0 do
  begin
    FreeValue(DStack[DSP]);
    Dec(DSP);
  end;
end;

(* Evaluate one line, reporting and recovering from any error. *)
(* Strip a v1-style backslash line comment from a source line, so what reaches
   the type checker is code only. A backslash counts as a comment only as its own
   token (at the start or after whitespace) and not inside a string literal.
   Parenthesised ( ... ) comments are left in place: the checker reads them, as a
   stack-effect annotation after a definition name or a comment elsewhere. *)
function V2StripComments(const Line: AnsiString): AnsiString;
var i: Integer; inStr: Boolean;
begin
  Result := Line;
  inStr := False;
  i := 1;
  while i <= Length(Line) do
  begin
    if Line[i] = '"' then inStr := not inStr
    else if (Line[i] = '\') and not inStr and
            ((i = 1) or (Line[i - 1] <= ' ')) then
    begin
      Result := Copy(Line, 1, i - 1);
      Exit;
    end;
    Inc(i);
  end;
end;

(* Net definition nesting of a source fragment: +1 for each colon, method, or
   object opener, -1 for each closer. Zero means every definition started in the
   fragment is also closed, so the buffered unit is complete and ready to check.
   Quotation delimiters [: and ;] are balanced within a line and ignored. *)
function V2DefDepth(const Src: AnsiString): Integer;
var i, len: Integer; tok: ShortString; inStr: Boolean; u: ShortString;

  procedure Account;
  begin
    if tok = '' then Exit;
    u := UpperCase(tok);
    if (tok = ':') or (u = 'M:') or (u = 'OBJECT') then Inc(Result)
    else if (tok = ';') or (u = 'END-OBJECT') then
      if Result > 0 then Dec(Result);
    tok := '';
  end;

begin
  Result := 0;
  inStr := False;
  len := Length(Src);
  tok := '';
  for i := 1 to len do
  begin
    if Src[i] = '"' then begin inStr := not inStr; tok := tok + Src[i]; end
    else if (Src[i] <= ' ') and not inStr then Account
    else tok := tok + Src[i];
  end;
  Account;
end;

(* Feed each line of the accepted unit to the engine in order, rebuilding any
   compile state a multi-line definition needs. *)
procedure V2RunPending;
var rest, line: AnsiString; nl: Integer;
begin
  rest := V2Pending;
  while rest <> '' do
  begin
    nl := Pos(#10, rest);
    if nl = 0 then begin line := rest; rest := ''; end
    else begin line := Copy(rest, 1, nl - 1); rest := Copy(rest, nl + 1, Length(rest)); end;
    if Trim(line) <> '' then ProcessLine(line);
  end;
end;

(* Run one line of user input, protected. With the v2 gate on, lines are
   buffered a logical unit at a time and type-checked before the engine runs
   them; a type error rejects the unit. With the gate off this is the plain v1
   path: process the line and contain any runtime error. *)
function RunProtected(const Code: String): TRunResult;
var
  SavedDSP, snapIdx: Integer;
  snap: array of TForthValue;
  stripped, eff, errmsg: AnsiString;

  (* Roll the data stack back to the snapshot taken before the unit ran. A unit
     that consumed prior items before faulting leaves those slots freed, so
     simply restoring the depth would expose stale values; instead free whatever
     is live now and reinstall the cloned snapshot, so the engine matches the
     checker, which excludes the failed unit. *)
  procedure RollbackStack;
  var k: Integer;
  begin
    while DSP > 0 do begin FreeValue(DStack[DSP]); Dec(DSP); end;
    for k := 0 to High(snap) do DStack[k + 1] := snap[k];
    DSP := Length(snap);
  end;

begin
  if V2GateEnabled then
  begin
    stripped := V2StripComments(Code);
    if (Trim(stripped) = '') and (Trim(V2Pending) = '') then Exit(rrOk);
    if V2Pending = '' then V2Pending := stripped
    else V2Pending := V2Pending + #10 + stripped;

    (* still inside a definition: keep gathering lines, run nothing yet *)
    if V2DefDepth(V2Pending) > 0 then Exit(rrOk);

    (* a complete unit: type-check it against the persistent context (the prior
       accepted source, carried forward incrementally rather than re-checked). *)
    if Trim(V2Pending) <> '' then
      if not CheckUnit(V2Pending, eff, errmsg) then
      begin
        WriteLn(EngineOut, 'TYPE ERROR: ', errmsg);
        V2Pending := '';
        Exit(rrError);
      end;

    (* accepted by the checker: snapshot the stack, run it, then commit the unit
       into the persistent context. On a runtime fault the unit is rolled back
       whole and never committed, so the engine stays in step with the checker. *)
    SavedDSP := DSP;
    SetLength(snap, SavedDSP);
    for snapIdx := 1 to SavedDSP do snap[snapIdx - 1] := CloneValue(DStack[snapIdx]);
    Result := rrOk;
    try
      V2RunPending;
      if Trim(V2Pending) <> '' then
      begin
        CommitUnit;
        V2Accepted := V2Accepted + #10 + V2Pending;
      end;
      for snapIdx := 0 to High(snap) do FreeValue(snap[snapIdx]);   (* success: snapshot unused *)
    except
      on E: EUnknownWord do
      begin
        WriteLn(EngineOut, 'ERROR: ', E.Message);
        RollbackStack;
        ResetAfterError(DSP);
        Result := rrUnknownWord;
      end;
      on E: Exception do
      begin
        WriteLn(EngineOut, 'ERROR: ', E.Message);
        RollbackStack;
        ResetAfterError(DSP);
        Result := rrError;
      end;
    end;
    V2Pending := '';
    Exit(Result);
  end;

  SavedDSP := DSP;
  Result := rrOk;
  try
    ProcessLine(Code);
  except
    on E: EUnknownWord do
    begin
      WriteLn(EngineOut, 'ERROR: ', E.Message);
      ResetAfterError(SavedDSP);
      Result := rrUnknownWord;
    end;
    on E: Exception do
    begin
      WriteLn(EngineOut, 'ERROR: ', E.Message);
      ResetAfterError(SavedDSP);
      Result := rrError;
    end;
  end;
end;

function Eval(const Source: AnsiString): TRunResult;
var
  i, n: Integer;
  line: AnsiString;
  r: TRunResult;
begin
  (* Run each line through RunProtected, stopping at the first error. *)
  Result := rrOk;
  n := Length(Source);
  line := '';
  for i := 1 to n do
  begin
    if Source[i] = #10 then
    begin
      if (Length(line) > 0) and (line[Length(line)] = #13) then
        SetLength(line, Length(line) - 1);
      r := RunProtected(line);
      if r <> rrOk then Exit(r);
      line := '';
    end
    else
      line := line + Source[i];
  end;
  if Length(line) > 0 then
  begin
    if line[Length(line)] = #13 then SetLength(line, Length(line) - 1);
    Result := RunProtected(line);
  end;
end;

procedure LoadSource(const Source: AnsiString);
var
  i, n, lineNo: Integer;
  line: AnsiString;
begin
  n := Length(Source);
  line := '';
  lineNo := 0;
  i := 1;
  while i <= n + 1 do
  begin
    if (i > n) or (Source[i] = #10) then
    begin
      if (Length(line) > 0) and (line[Length(line)] = #13) then
        SetLength(line, Length(line) - 1);
      Inc(lineNo);
      try
        ProcessLine(line);
      except
        on E: Exception do
        begin
          ResetAfterError(0);
          raise Exception.CreateFmt('LoadSource line %d: %s', [lineNo, E.Message]);
        end;
      end;
      line := '';
    end
    else
      line := line + Source[i];
    Inc(i);
  end;
end;

(* Read and evaluate lines from a text stream (standard input or a file) until
   BYE or end of input. ShowPrompt drives the interactive prompt and the blank
   line after each line; it is off for piped input and files so script output
   stays clean. An interactive session (ShowPrompt) reports every error and
   keeps going. A script (no prompt) recovers from ordinary errors but aborts on
   an unknown word, so a typo fails the run instead of being skipped. Returns
   False if the script was aborted by an unknown word. *)
function RunScriptStream(var F: Text; ShowPrompt: Boolean): Boolean;
var
  InputLine: String;
begin
  Result := True;
  while True do
  begin
    if ShowPrompt then
    begin
      if State = 0 then Write(EngineOut, 'ok> ') else Write(EngineOut, 'compiling> ');
    end;
    (* End of input (piped script ends, file ends, or Ctrl-D at the terminal):
       stop cleanly instead of spinning on empty reads forever. An interactive
       session with a host input hook takes its lines from the hook; scripts and
       files always read the stream F, never the hook. *)
    if ShowPrompt and Assigned(TfcOnInput) then
    begin
      if not EngineReadLn(InputLine) then
      begin
        WriteLn(EngineOut);
        Break;
      end;
    end
    else
    begin
      if Eof(F) then
      begin
        if ShowPrompt then WriteLn(EngineOut);
        Break;
      end;
      ReadLn(F, InputLine);
    end;
    if UpperCase(Trim(InputLine)) = 'BYE' then Break;
    if (RunProtected(InputLine) = rrUnknownWord) and (not ShowPrompt) then
    begin
      Result := False;          (* script: a typo aborts the run *)
      Break;
    end;
    if ShowPrompt then WriteLn(EngineOut);
  end;
end;

(* Run a file argument as a script: the same per-line behavior as a piped
   standard input, so `tfc f.fth` and `tfc < f.fth` act alike (ordinary errors
   are reported and skipped, an unknown word aborts). This differs from the
   INCLUDE word, which stays strict and stops on any error. Returns False if an
   unknown word aborted the run. File-open failure is raised to the caller. *)
function RunScriptFile(const FileName: String): Boolean;
var
  F: Text;
begin
  if not FileExists(FileName) then raise Exception.Create('File not found: ' + FileName);
  AssignFile(F, FileName);
  {$I-} Reset(F); {$I+}
  if IOResult <> 0 then raise Exception.Create('Failed to open file: ' + FileName);
  try
    Result := RunScriptStream(F, False);
  finally
    CloseFile(F);
  end;
end;

(* Free a dropped user word and the memory its Param owns. Colon bodies and the
   value cells behind CONSTANT/VALUE/DEFER are reclaimed, including any string a
   cell holds; other Param kinds own no separate heap. Not freed here (a small
   bounded residual per reset): method bodies, user vocabulary lists, CREATE
   data, and object-store strings. *)
procedure FreeWord(w: PWord);
begin
  if w^.Code = TWordProc(@OpDoCol) then
  begin
    if w^.Param <> nil then FreeMem(w^.Param);
  end
  else if (w^.Code = TWordProc(@OpConstRuntime)) or
          (w^.Code = TWordProc(@OpValueRuntime)) or
          (w^.Code = TWordProc(@OpDeferRuntime)) then
  begin
    if w^.Param <> nil then
    begin
      FreeValue(PForthValue(w^.Param)^);
      Dispose(PForthValue(w^.Param));
    end;
  end;
  Dispose(w);
end;

procedure ResetEngine;
var
  w, nxt: PWord;
  hs, hnxt: PHeapSymbol;
  tw, tnxt: PTargetWord;
begin
  (* Transient state: stacks, compile buffers, locals, quotations, and the
     target and object compile flags. Also drop the type gate's context so it
     matches the dictionary being reset to pristine. *)
  ResetAfterError(0);
  V2Accepted := V2BaseAccepted;   (* keep the baked library; drop user source *)
  V2Pending := '';
  ResetUnitContext;               (* drop the checker's user declarations to base *)
  CompilePtr := 0;
  BranchFixupCount := 0;
  CompMethodType := -1;
  CompMethodSel := '';
  StructOffset := 0;
  EngineRunning := False;
  IP := nil;
  TargetDefName := '';

  (* Drop user words from the FORTH list back to the pristine head and restore
     the search order. Words in user-created vocabularies become unreachable. *)
  w := ForthWordList^.Head;
  while (w <> nil) and (w <> BaseForthHead) do
  begin
    nxt := w^.Prev;
    FreeWord(w);
    w := nxt;
  end;
  ForthWordList^.Head := BaseForthHead;
  CurrentWordList := ForthWordList;
  SearchOrderCount := 1;
  SearchOrder[1] := ForthWordList;

  (* Named heap allocations (VARIABLE, BUFFER:, ...) added by the user. *)
  hs := HeapSymbols;
  while (hs <> nil) and (hs <> BaseHeapSymbols) do
  begin
    hnxt := hs^.Prev;
    Dispose(hs);
    hs := hnxt;
  end;
  HeapSymbols := BaseHeapSymbols;

  (* Byte heap, object store, and the object type and method registries. *)
  HeapPtr := BaseHeapPtr;
  InitHeap;
  ObjStorePtr := 0;
  SetLength(ObjFreeList, 0);
  FillChar(ObjSlots, SizeOf(ObjSlots), 0);
  SetLength(ObjTypes, BaseObjTypesLen);
  SetLength(Selectors, BaseSelectorsLen);
  SetLength(VecStore, 0);   (* drop all vectors; none exist at base *)

  (* Metacompiler target image and dictionary. *)
  tw := TargetDict;
  while (tw <> nil) and (tw <> BaseTargetHead) do
  begin
    tnxt := tw^.Prev;
    Dispose(tw);
    tw := tnxt;
  end;
  TargetDict := BaseTargetHead;
  TargetHeapPtr := BaseTargetHeapPtr;

  (* Editor buffer and number base. *)
  EdBuffer.LineCount := 0;
  if BaseVarAddr >= 0 then PInteger(@Heap[BaseVarAddr])^ := 10;
end;

procedure ShutdownEngine;
begin
  ResetEngine;
end;

end.
