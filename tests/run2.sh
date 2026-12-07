#!/bin/sh
# Run the v2 engine smoke test through the live tfc and validate the output.
# Fails if any check reports BAD, if the interpreter prints an error or an
# unknown word, or if the run does not reach the completion marker.

set -eu

DIR=$(dirname "$0")
# The binary under test: the live, evolving v2 engine. Override with TFC=...
TFC="${TFC:-$DIR/../tfc}"
SCRIPT="$DIR/torture2.fth"

if [ ! -x "$TFC" ]; then
  echo "run2.sh: $TFC not built" >&2
  exit 1
fi

OUT=$("$TFC" < "$SCRIPT")
STATUS=0

echo "$OUT"
echo "----------------------------------------"

if echo "$OUT" | grep -q 'BAD'; then
  echo "V2-CHECK FAILED: a check reported BAD" >&2
  STATUS=1
fi

if echo "$OUT" | grep -q 'Unknown word'; then
  echo "V2-CHECK FAILED: unknown word encountered" >&2
  STATUS=1
fi

if echo "$OUT" | grep -q 'ERROR:'; then
  echo "V2-CHECK FAILED: interpreter reported an error" >&2
  STATUS=1
fi

if ! echo "$OUT" | grep -q 'V2-SMOKE-DONE'; then
  echo "V2-CHECK FAILED: did not reach completion marker" >&2
  STATUS=1
fi

if [ "$STATUS" -eq 0 ]; then
  echo "V2-CHECK PASSED"
fi

exit "$STATUS"
