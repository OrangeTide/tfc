#!/bin/sh
# Run the torture script through tfc and validate the output.
# Fails if any test reports FAIL, if the interpreter prints an error or an
# unknown word, if it does not run to completion, or if the data stack is
# not empty at the end.

set -eu

DIR=$(dirname "$0")
TFC="$DIR/../tfc"
SCRIPT="$DIR/torture.fth"

if [ ! -x "$TFC" ]; then
  echo "run.sh: $TFC not built" >&2
  exit 1
fi

rm -f "$DIR/torture.tmp" "$DIR/torture.blk" "$DIR/torture.tgt"
OUT=$("$TFC" < "$SCRIPT")
rm -f "$DIR/torture.tmp" "$DIR/torture.blk" "$DIR/torture.tgt"
STATUS=0

echo "$OUT"
echo "----------------------------------------"

if echo "$OUT" | grep -q 'FAIL'; then
  echo "CHECK FAILED: a test reported FAIL" >&2
  STATUS=1
fi

if echo "$OUT" | grep -q 'Unknown word'; then
  echo "CHECK FAILED: unknown word encountered" >&2
  STATUS=1
fi

if echo "$OUT" | grep -q 'ERROR:'; then
  echo "CHECK FAILED: interpreter reported an error" >&2
  STATUS=1
fi

if ! echo "$OUT" | grep -q 'TORTURE-COMPLETE'; then
  echo "CHECK FAILED: script did not run to completion" >&2
  STATUS=1
fi

# Target string output must reach stdout through the metacompiler VM.
if ! echo "$OUT" | grep -q 'MC-STR-OK'; then
  echo "CHECK FAILED: target string output missing" >&2
  STATUS=1
fi

# The last .S must report an empty stack: "<0> ".
if ! echo "$OUT" | grep -q '<0>'; then
  echo "CHECK FAILED: data stack was not empty at end" >&2
  STATUS=1
fi

# Negative test: the stack-effect checker must reject a mismatched target word
# at compile time, and the interpreter must recover and keep running.
NEG=$("$TFC" < "$DIR/badeffect.fth")
if ! echo "$NEG" | grep -q 'does not match its declared stack effect'; then
  echo "CHECK FAILED: effect checker did not reject a bad definition" >&2
  STATUS=1
fi
if ! echo "$NEG" | grep -q 'BADEFFECT-SURVIVED'; then
  echo "CHECK FAILED: interpreter did not recover after a rejected definition" >&2
  STATUS=1
fi

# Negative test: attaching a method to a SEALED type must be rejected, and the
# interpreter must recover.
SEAL=$("$TFC" < "$DIR/sealed.fth")
if ! echo "$SEAL" | grep -q 'is sealed'; then
  echo "CHECK FAILED: SEALED did not reject method attachment" >&2
  STATUS=1
fi
if ! echo "$SEAL" | grep -q 'SEALED-SURVIVED'; then
  echo "CHECK FAILED: interpreter did not recover after a sealed rejection" >&2
  STATUS=1
fi

# Negative test: executing a deferred word before IS sets it must be rejected,
# and the interpreter must recover.
DEF=$("$TFC" < "$DIR/defer.fth")
if ! echo "$DEF" | grep -q 'is not set'; then
  echo "CHECK FAILED: an unset deferred word was not rejected" >&2
  STATUS=1
fi
if ! echo "$DEF" | grep -q 'DEFER-SURVIVED'; then
  echo "CHECK FAILED: interpreter did not recover after an unset deferred word" >&2
  STATUS=1
fi

if [ "$STATUS" -eq 0 ]; then
  echo "CHECK PASSED"
fi

exit "$STATUS"
