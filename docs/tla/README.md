# SnapSafe auth model (TLA+)

`SnapSafeAuth.tla` models PIN unlock, lockout, poison pill and wipe, and lets the TLC model checker
try every interleaving of unlock attempts, process kills, session locks and the wipe steps.
Read the comments at the top of the `.tla` file for a TLA+ primer.

## Run it

```bash
# one-time: get the checker (Java 17+ is required)
mkdir -p ~/.local/share/tla2tools
gh release download -R tlaplus/tlaplus --pattern tla2tools.jar --dir ~/.local/share/tla2tools

FLOWS='{f1}' docs/tla/check.sh broken        # code as it is today, one verification flow
FLOWS='{f1}' docs/tla/check.sh fixed         # with the three proposed fixes
FLOWS='{f1}' docs/tla/check.sh shipped        # the cheap changes that are in the Swift code today
docs/tla/check.sh broken LockoutBudget       # one property, prints the counterexample
```

`FLOWS='{f1, f2}'` (the default) adds a second concurrent verification flow, for example a second
iPad window. SnapSafe is full-screen only today (`UIRequiresFullScreen`), so one flow is the
configuration that ships; two flows is a "what if we ever enable multiple windows" check.
`MAXCRASHES=0` disables process kills.

## Results (MaxAttempts = 2, one flow, one possible crash)

| Property | Today | With fixes | Counterexample (today) |
|---|---|---|---|
| `LockoutBudget` | violated | holds | a guess is evaluated, the process dies before the counter is written, then more guesses are evaluated |
| `NoUnlockAfterBudget` | violated | holds | same, ending in a lucky correct guess after the budget is spent |
| `AuthImpliesKey` | violated | holds | PIN accepted and session authorized, then key derivation fails: the app looks unlocked with no key |
| `KeyOnlyWhileAuthorized` | violated | holds | session locked (background) while the key is still being derived, then the key is cached anyway |
| `WipeCompleteness` | violated | holds | wipe step 1 erases the PIN record and counter, then the process dies: photos and keys remain, nothing resumes the wipe |
| `PillLooksLikeUnlock` | violated | **still violated** | the pill deletes the real data, the final PIN-swap step fails silently, the app then says "Invalid PIN" |

## The three design switches

- `ReserveFirst`: count the attempt before evaluating the PIN, refuse when the persisted counter is at
  the limit, and decide the wipe from the live counter (not from a count returned earlier).
- `FixAuthAfterKey`: derive the key first; authorize the session only if it succeeded and the key is
  still there.
- `FixWipeOrder`: destroy hardware keys and DEKs first, erase the PIN record and counter last, so an
  interrupted wipe is either finished or resumable from persisted state.

## Not fixed by the switches

- `PillLooksLikeUnlock`: needs a design change, for example record "pill activated" first and treat
  that as success, or make the three activation steps one recoverable operation.
- Two concurrent flows still fail some properties even with the fixes: a pill flow that started
  before a wipe finishes can write a PIN record after it, and a success can zero the counter under
  another flow's wipe. Not reachable while the app has a single window.

## Limits

TLC checks this model, not the Swift. Time, backoff and Argon2 cost are not modelled, and
`MaxAttempts = 2` stands in for 10. A passing check means no violation in those abstractions.
