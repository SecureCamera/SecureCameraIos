#!/usr/bin/env bash
# Run the SnapSafeAuth model against each property, one at a time, so a
# failure of one property doesn't hide the others.
#
#   docs/tla/check.sh broken   # the design as implemented today (expect violations)
#   docs/tla/check.sh fixed    # with the three proposed design fixes switched on
#   docs/tla/check.sh shipped  # with the cheap changes that are in the Swift code today
#   docs/tla/check.sh broken LockoutBudget    # just one property
#
# Individual fixes can be overridden (TRUE/FALSE) on top of the mode, e.g. to
# check only the wipe-order fix that has shipped:
#   WIPE_ORDER=TRUE FLOWS='{f1}' docs/tla/check.sh broken
#   (RESERVE_FIRST, AUTH_AFTER_KEY and WIPE_ORDER are the three design switches;
#    REVOKE_ON_DERIVE_FAILURE, REFUSE_AT_LIMIT and EVICT_IF_LOCKED_AFTER_DERIVE are cheap variants of AUTH_AFTER_KEY and
#    RESERVE_FIRST, default FALSE except in `shipped` mode)
#
# Needs Java and tla2tools.jar (not committed). Point TLA_JAR at it, default below.
set -euo pipefail

MODE="${1:-broken}"
ONLY="${2:-}"
[[ -n "${2:-}" ]] && export WORKERS=1   # one worker => TLC prints the shortest trace
JAR="${TLA_JAR:-$HOME/.local/share/tla2tools/tla2tools.jar}"
FLOWS="${FLOWS:-}"                  # FLOWS='{f1}' checks a single flow
[[ -z "$FLOWS" ]] && FLOWS='{f1, f2}'
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

[[ -f "$JAR" ]] || { echo "tla2tools.jar not found at $JAR (set TLA_JAR)"; exit 2; }

if [[ "$MODE" == "fixed" ]]; then FIX=TRUE; else FIX=FALSE; fi
# "shipped" = the three cheap changes that are in the Swift code today:
# wipe order, revoke-on-derive-failure, refuse-at-limit and evict-if-locked-after-derive.
# Everything else off.
if [[ "$MODE" == "shipped" ]]; then
  : "${WIPE_ORDER:=TRUE}" "${REVOKE_ON_DERIVE_FAILURE:=TRUE}" "${REFUSE_AT_LIMIT:=TRUE}" "${EVICT_IF_LOCKED_AFTER_DERIVE:=TRUE}"
fi

PROPS=(TypeOK LockoutBudget NoUnlockAfterBudget AuthImpliesKey KeyOnlyWhileAuthorized WipeCompleteness WipeLostWithPinIntact PillLooksLikeUnlock)
[[ -n "$ONLY" ]] && PROPS=("$ONLY")

cp "$HERE/SnapSafeAuth.tla" "$WORK/"
for p in "${PROPS[@]}"; do
  cat > "$WORK/$p.cfg" <<EOF
SPECIFICATION Spec
CONSTANTS
  MaxAttempts = ${MAXATTEMPTS:-2}
  MaxCrashes = ${MAXCRASHES:-1}
  Flows = $FLOWS
  ReserveFirst = ${RESERVE_FIRST:-$FIX}
  FixAuthAfterKey = ${AUTH_AFTER_KEY:-$FIX}
  FixWipeOrder = ${WIPE_ORDER:-$FIX}
  RevokeOnDeriveFailure = ${REVOKE_ON_DERIVE_FAILURE:-FALSE}
  RefuseAtLimit = ${REFUSE_AT_LIMIT:-FALSE}
  EvictIfLockedAfterDerive = ${EVICT_IF_LOCKED_AFTER_DERIVE:-FALSE}
CONSTRAINT StateBound
INVARIANT TypeOK
INVARIANT $p
EOF
  out="$WORK/$p.out"
  (cd "$WORK" && java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC \
      -config "$p.cfg" -metadir "$WORK/m_$p" -workers "${WORKERS:-auto}" -deadlock \
      SnapSafeAuth.tla > "$out" 2>&1) || true
  if grep -q "Invariant .* is violated" "$out"; then
    echo "VIOLATED  $p"
    if [[ -n "$ONLY" ]]; then sed -n '/Error: Invariant/,/^[0-9]* states generated/p' "$out"; fi
  elif grep -q "No error has been found" "$out"; then
    echo "holds     $p"
  else
    echo "ERROR     $p (see output below)"; tail -20 "$out"
  fi
done
