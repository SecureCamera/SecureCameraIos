#!/usr/bin/env bash
# Check the SnapSafeAuth model against each design property.
#
#   docs/tla/check.sh                     # check every property
#   docs/tla/check.sh LockoutBudget       # check only the named properties
#   docs/tla/check.sh -v                  # also print every state of each counterexample
#
# Each property is checked in its own TLC run, so one violation never hides another.
# For a violated property the script prints the shortest sequence of steps that breaks
# it (a counterexample) and the state it ends in.
#
# Exit status: 0 = every property holds, 1 = at least one is violated, 2 = could not run.
#
# Settings (environment variables):
#   TLA_JAR       path to tla2tools.jar     (default ~/.local/share/tla2tools/tla2tools.jar)
#   MAXATTEMPTS   lockout threshold         (default 2; the app uses 10)
#   MAXCRASHES    process kills TLC may inject (default 1; 0 disables kills)
#   FLOWS         concurrent verification flows (default '{f1}': the app is full-screen only,
#                 so one PIN screen exists at a time; '{f1, f2}' models two windows)
#
# Needs Java 17+ and tla2tools.jar. See README.md.
set -euo pipefail

VERBOSE=0
if [[ "${1:-}" == "-v" ]]; then VERBOSE=1; shift; fi

ALL_PROPS=(TypeOK LockoutBudget NoUnlockAfterBudget AuthImpliesKey KeyOnlyWhileAuthorized WipeCompleteness PillLooksLikeUnlock)
promise() {
  case "$1" in
    TypeOK) echo "model sanity: every variable stays within its declared type" ;;
    LockoutBudget) echo "no more than MaxAttempts wrong guesses are ever evaluated" ;;
    NoUnlockAfterBudget) echo "nobody unlocks with a guess made after the budget is spent" ;;
    AuthImpliesKey) echo "when the app looks unlocked, the decryption key is in memory" ;;
    KeyOnlyWhileAuthorized) echo "a decryption key is in memory only while the session is authorized" ;;
    WipeCompleteness) echo "a started wipe finishes, or leaves nothing recoverable, or can be resumed" ;;
    PillLooksLikeUnlock) echo "entering the poison-pill PIN never reports 'invalid PIN'" ;;
    *) echo "" ;;
  esac
}
PROPS=("$@")
[[ ${#PROPS[@]} -eq 0 ]] && PROPS=("${ALL_PROPS[@]}")

FLOWS="${FLOWS:-}"
[[ -z "$FLOWS" ]] && FLOWS='{f1}'
MAXATTEMPTS="${MAXATTEMPTS:-2}"
MAXCRASHES="${MAXCRASHES:-1}"
JAR="${TLA_JAR:-$HOME/.local/share/tla2tools/tla2tools.jar}"
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v java >/dev/null || { echo "java not found (Java 17+ is required)"; exit 2; }
[[ -f "$JAR" ]] || { echo "tla2tools.jar not found at $JAR (set TLA_JAR, see README.md)"; exit 2; }

cp "$HERE/SnapSafeAuth.tla" "$WORK/"
echo "SnapSafeAuth: MaxAttempts=$MAXATTEMPTS MaxCrashes=$MAXCRASHES Flows=$FLOWS"
echo

violated=0
for p in "${PROPS[@]}"; do
  cat > "$WORK/$p.cfg" <<EOF
SPECIFICATION Spec
CONSTANTS
  MaxAttempts = $MAXATTEMPTS
  MaxCrashes = $MAXCRASHES
  Flows = $FLOWS
CONSTRAINT StateBound
INVARIANT TypeOK
INVARIANT $p
EOF
  out="$WORK/$p.out"
  # One worker makes TLC report the shortest counterexample.
  (cd "$WORK" && java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC \
      -config "$p.cfg" -metadir "$WORK/m_$p" -workers 1 -deadlock \
      SnapSafeAuth.tla > "$out" 2>&1) || true

  if grep -q "Invariant .* is violated" "$out"; then
    violated=1
    echo "VIOLATED  $p  -  $(promise "$p")"
    echo "  shortest sequence of steps that breaks it:"
    # Step list: "State N: <Action ...>" lines, reduced to the action name.
    grep -E '^State [0-9]+: <' "$out" \
      | sed -E 's/^State ([0-9]+): <(Initial predicate|[A-Za-z]+).*/    \1. \2/'
    if [[ $VERBOSE -eq 1 ]]; then
      echo "  full trace:"
      sed -n '/^State 1:/,/^[0-9]* states generated/p' "$out" | sed '$d' | sed 's/^/    /'
    else
      echo "  final state:"
      awk '/^State [0-9]+:/{buf=""; next} /^[0-9]+ states generated/{exit} {buf=buf $0 "\n"} END{printf "%s", buf}' "$out" \
        | sed '/^$/d; s/^/    /'
    fi
    echo
  elif grep -q "No error has been found" "$out"; then
    echo "holds     $p  -  $(promise "$p")"
  else
    echo "ERROR     $p (TLC did not finish; output below)"
    tail -20 "$out"
    exit 2
  fi
done

echo
if [[ $violated -eq 1 ]]; then echo "Some properties are violated."; exit 1; fi
echo "All checked properties hold."
