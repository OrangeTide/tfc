#!/bin/sh
# Verify a baked-in library (make tfc LIB=...) is callable through the v2 type
# gate, and that an invalid library stops the boot. This rebuilds tfc twice, so
# it is a separate target from the fast `make check`. It leaves a vanilla build.
set -e
cd "$(dirname "$0")/.."

fail() { echo "BAKE FAIL: $1"; make -s clean >/dev/null 2>&1 || true; make -s tfc >/dev/null 2>&1 || true; exit 1; }

good=$(mktemp)
bad=$(mktemp)
printf ': BAKED-DOUBLE ( Int -- Int ) 2 * ;\n' > "$good"
printf ': BAKED-BAD 1+ ;\n' > "$bad"

# A valid library: its word is defined and callable from gated v2 source.
make -s clean >/dev/null 2>&1
make -s tfc LIB="$good" >/dev/null 2>&1
out=$(printf '21 BAKED-DOUBLE .\n' | ./tfc 2>&1 || true)
echo "$out" | grep -q '42' || fail "baked word not callable through the gate: $out"

# An invalid library (uses a non-core word) must stop the boot, not run.
make -s clean >/dev/null 2>&1
make -s tfc LIB="$bad" >/dev/null 2>&1
out=$(printf '1 .\n' | ./tfc 2>&1 || true)
echo "$out" | grep -q 'baked library' || fail "invalid baked library did not fail at boot: $out"

rm -f "$good" "$bad"
make -s clean >/dev/null 2>&1
make -s tfc >/dev/null 2>&1
echo "BAKE PASSED"
