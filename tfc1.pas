program TypedForthCalculatorV1;

(* Command-line front end for the frozen v1 Forth engine (tfcengine1). This is a
   snapshot of the dynamic language kept buildable and testable while the live
   tfcengine evolves into the statically typed v2. It is identical to tfc.pas
   apart from embedding tfcengine1 and reporting the frozen milestone. The v1
   milestone is eventually deprecated; see V2-SPEC.md. *)

{$IFDEF FPC}
  {$MODE OBJFPC}
{$ENDIF}

{$H-} (* Ensure shortstring standard compatibility *)

uses
  SysUtils, tfcengine1
  {$IFDEF UNIX}, termio{$ENDIF}
  {$IFDEF WINDOWS}, windows{$ENDIF};

const
  (* The release number comes from the VERSION file via the generated
     version.inc, shared with tfc.pas. This front end tracks the frozen v1
     language milestone. *)
  {$I version.inc}
  TFC_LANG = 'v1 (frozen)';
  TFC_VERSION = 'tfc (Typed Forth Calculator) ' + TFC_RELEASE +
                ' (language ' + TFC_LANG + ')';

(* Is standard input an interactive terminal (rather than a pipe or file)? *)
function StdinIsTTY: Boolean;
begin
{$IFDEF UNIX}
  StdinIsTTY := IsATTY(StdInputHandle) <> 0;
{$ELSE}
{$IFDEF WINDOWS}
  StdinIsTTY := GetFileType(GetStdHandle(STD_INPUT_HANDLE)) = FILE_TYPE_CHAR;
{$ELSE}
  StdinIsTTY := True;
{$ENDIF}
{$ENDIF}
end;

procedure PrintBanner;
begin
  WriteLn(TFC_VERSION);
  WriteLn('Complete Typed Dual-Stack Direct-Threaded Forth Engine Ready.');
  WriteLn('Enter Forth commands (e.g. 10 2.5 + . or : SQUARE DUP * ; 5 SQUARE .)');
  WriteLn('Enter ''BYE'' to quit.');
end;

procedure PrintHelp;
begin
  WriteLn('Usage: tfc1 [options] [file ...]');
  WriteLn;
  WriteLn('With no file and no -e, tfc1 reads standard input: a REPL at a');
  WriteLn('terminal, or a script when input is piped or redirected.');
  WriteLn;
  WriteLn('Options:');
  WriteLn('  -e, --eval STR     evaluate STR (repeatable; runs in order with files)');
  WriteLn('  -i, --interactive  enter the REPL after running files and -e');
  WriteLn('  -q, --quiet        suppress the startup banner');
  WriteLn('  -V, --version      print version and exit');
  WriteLn('  -h, --help         print this help and exit');
  WriteLn('  --                 treat the rest of the arguments as filenames');
  WriteLn('  -                  read standard input at this point');
end;

type
  TCliAction = record
    IsEval: Boolean;   (* True: Text is code to evaluate; False: Text is a filename *)
    Text: String;
  end;

var
  Actions: array of TCliAction;
  NumActions: Integer;
  Quiet, ForceInteractive, OptsDone, Ok: Boolean;
  Arg: String;
  ai: Integer;

procedure AddAction(AIsEval: Boolean; const AText: String);
begin
  SetLength(Actions, NumActions + 1);
  Actions[NumActions].IsEval := AIsEval;
  Actions[NumActions].Text := AText;
  Inc(NumActions);
end;

begin
  (* Bring the engine up. A fatal prelude or baked-library error is raised, not
     Halted, so catch it here and map it to the process exit status. *)
  try
    InitEngine;
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'tfc1: ', E.Message);
      Halt(1);
    end;
  end;

  (* Parse the command line. *)
  SetLength(Actions, 0);
  NumActions := 0;
  Quiet := False;
  ForceInteractive := False;
  OptsDone := False;
  ai := 1;
  while ai <= ParamCount do
  begin
    Arg := ParamStr(ai);
    if (not OptsDone) and (Length(Arg) >= 1) and (Arg[1] = '-') and (Arg <> '-') then
    begin
      if Arg = '--' then
        OptsDone := True
      else if (Arg = '-e') or (Arg = '--eval') then
      begin
        Inc(ai);
        if ai > ParamCount then
        begin
          WriteLn(StdErr, 'tfc1: ', Arg, ' requires an argument');
          Halt(2);
        end;
        AddAction(True, ParamStr(ai));
      end
      else if (Arg = '-i') or (Arg = '--interactive') then
        ForceInteractive := True
      else if (Arg = '-q') or (Arg = '--quiet') then
        Quiet := True
      else if (Arg = '-V') or (Arg = '--version') then
      begin
        WriteLn(TFC_VERSION);
        Halt(0);
      end
      else if (Arg = '-h') or (Arg = '--help') then
      begin
        PrintHelp;
        Halt(0);
      end
      else
      begin
        WriteLn(StdErr, 'tfc1: unknown option ', Arg);
        WriteLn(StdErr, 'Try ''tfc1 --help'' for usage.');
        Halt(2);
      end;
    end
    else
      (* A filename, or '-' meaning standard input. *)
      AddAction(False, Arg);
    Inc(ai);
  end;

  (* Run files and -e snippets in order. *)
  Ok := True;
  for ai := 0 to NumActions - 1 do
  begin
    if Actions[ai].IsEval then
    begin
      if RunProtected(Actions[ai].Text) <> rrOk then Ok := False;
    end
    else if Actions[ai].Text = '-' then
    begin
      if not RunScriptStream(Input, False) then Ok := False;
    end
    else
    begin
      try
        if not RunScriptFile(Actions[ai].Text) then Ok := False;
      except
        on E: Exception do
        begin
          WriteLn(StdErr, 'tfc1: ', E.Message);
          Ok := False;
        end;
      end;
    end;
  end;

  (* Enter the REPL or read standard input, as appropriate. *)
  if NumActions > 0 then
  begin
    (* Ran files or snippets: only enter the REPL if asked. *)
    if ForceInteractive then
    begin
      if not Quiet then PrintBanner;
      RunScriptStream(Input, True);
    end;
  end
  else if StdinIsTTY or ForceInteractive then
  begin
    (* Interactive terminal: the REPL, with prompts and banner. It recovers
       from errors and always exits cleanly, so its result is ignored. *)
    if not Quiet then PrintBanner;
    RunScriptStream(Input, True);
  end
  else
    (* Piped or redirected input with no arguments: a clean script run that
       aborts with a non-zero status on an unknown word. *)
    if not RunScriptStream(Input, False) then Ok := False;

  if not Ok then Halt(1);
end.
