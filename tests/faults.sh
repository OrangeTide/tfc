#!/bin/sh
# Verify the v2 gate rolls the data stack back to its pre-unit state when a unit
# type-checks but faults at runtime, so the engine stays in step with the checker
# (which never adds the failed unit to its context). These runs expect a runtime
# error, so they cannot live in torture2.fth, which must stay error-free.

set -u
DIR=$(dirname "$0")
TFC="${TFC:-$DIR/../tfc}"
STATUS=0

if [ ! -x "$TFC" ]; then
  echo "faults.sh: $TFC not built" >&2
  exit 1
fi

check() {
  name=$1; input=$2; want=$3
  out=$(printf '%b' "$input" | "$TFC" 2>&1)
  if printf '%s' "$out" | grep -q "$want"; then
    echo "$name PASS"
  else
    echo "$name FAIL: wanted '$want' in: $out" >&2
    STATUS=1
  fi
}

# A unit that consumes the prior stack and then faults must leave the prior stack
# intact (integers), not resurrected garbage.
check faults-consume '10 20\nDROP DROP 5 0 /\n. .\n' '20 10'

# The same with strings, exercising clone/free on rollback (a use-after-free or
# leak would show as garbage or a crash here).
check faults-strings '"a" "b"\nDROP DROP 5 0 /\n. .\n' 'b a'

# A unit that only pushes before faulting also rolls back to the prior stack.
check faults-push '7\n1 2 3 0 /\n.\n' '7'

if [ "$STATUS" -eq 0 ]; then echo "FAULTS PASSED"; fi
exit "$STATUS"
