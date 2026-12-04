# SnapSafe auth model (TLA+)

`SnapSafeAuth.tla` is a formal model of how SnapSafe unlocks, counts failed PINs, fires the
poison pill and wipes. The TLC model checker tries every possible ordering of user input, process
kills, session locks and the individual awaited steps of the code, and tells you whether a set of
design promises (properties) can ever be broken. When one can, it prints the shortest sequence of
steps that breaks it.

The model describes the code as it is in this repository. If the Swift changes, the model must
change with it (see "Keeping the model honest").

## Run it

Requirements: Java 17+ and `tla2tools.jar`.

```bash
mkdir -p ~/.local/share/tla2tools
gh release download -R tlaplus/tlaplus --pattern tla2tools.jar --dir ~/.local/share/tla2tools
# or download tla2tools.jar from https://github.com/tlaplus/tlaplus/releases and set TLA_JAR=/path/to/it

docs/tla/check.sh                      # check every property (a few seconds)
docs/tla/check.sh LockoutBudget        # check only the named properties
docs/tla/check.sh -v                   # also print every state of each counterexample
```

Each property runs separately, so one violation never hides another. Exit status: `0` all hold,
`1` at least one violated, `2` could not run.

Settings, as environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `MAXATTEMPTS` | `2` | lockout threshold (the app uses 10; the structure of every result is the same for any value) |
| `MAXCRASHES` | `1` | how many process kills TLC may inject (`0` disables kills) |
| `FLOWS` | `{f1}` | concurrent verification flows. The app is full-screen only (`UIRequiresFullScreen`), so one PIN screen exists at a time. `'{f1, f2}'` models two windows |
| `TLA_JAR` | `~/.local/share/tla2tools/tla2tools.jar` | location of the checker |

## Reading the output

```
VIOLATED  LockoutBudget  -  no more than MaxAttempts wrong guesses are ever evaluated
  shortest sequence of steps that breaks it:
    1. Initial predicate
    2. Start            <- the user submits a PIN
    3. PillCheck
    ...
  final state:
    /\ consec = 3 ...
```

Every step name is one `await`-separated step of the Swift code:

| Step | Swift |
|---|---|
| `Start` | `VerifyPinUseCase.verifyPin` reads the persisted counter, refuses at the limit, otherwise counts this attempt durably before evaluating anything |
| `PillCheck`, `PillDek`, `PillPhotos`, `PillPin` | poison-pill detection and activation: read the stored pill record, delete the real key, delete the real photos, then make the pill PIN the active PIN |
| `Auth` | `AuthorizePinUseCase`: compare the PIN with the stored record |
| `Authz` | `authorizeSession()` |
| `Reset` | `resetFailedAttempts()` |
| `Derive` | `deriveAndCacheKey` (may fail transiently) |
| `UI` | the view model starts the wipe if the count it got back is at the limit |
| `WipeStep` | one of the four steps of `SecurityResetUseCase.reset()` |
| `Lock` | the session is locked (backgrounding or timeout) |
| `Crash` | the process dies at an arbitrary instant; disk survives, memory and in-flight work do not |

The final state lists the variables. `consec` and `won` and `lucky` and `wipeTriggered` and
`crashes` are bookkeeping used only to state the properties; the rest mirror app state.

## Properties

| Property | The promise |
|---|---|
| `LockoutBudget` | no more than `MaxAttempts` wrong guesses are ever evaluated (until someone has unlocked, after which they know the PIN) |
| `NoUnlockAfterBudget` | nobody unlocks with a guess made after the budget is spent |
| `AuthImpliesKey` | when the app looks unlocked, the decryption key is in memory (an unlock still in flight is excluded) |
| `KeyOnlyWhileAuthorized` | a decryption key sits in memory only while the session is authorized |
| `WipeCompleteness` | a wipe that started either finishes, leaves nothing recoverable, or can still be resumed from persisted state |
| `PillLooksLikeUnlock` | entering the poison-pill PIN never reports "invalid PIN" once real data has been deleted |

## Current result

One flow, `MaxAttempts = 2`, one process kill: **every property holds.** The same holds with two
process kills, with `MaxAttempts = 3`, and with kills disabled.

With `FLOWS='{f1, f2}'` several properties are violated. That configuration needs two concurrent
verification flows, which the app prevents (see "Limits").

`FINDINGS.md` explains the design decisions the properties depend on, and the known limits.

## What is modelled, and what is not

Modelled: the PIN record, the failed-attempt counter, the poison-pill configuration, real photos,
the DEK and hardware keys (each as "still exists"), the authorized flag, the in-memory key, a wipe in
progress, process kills, session locks, and any input at any step (`real`, `pill` or `bad`).

Not modelled: time and backoff, Argon2 cost, cryptographic strength, decoy photos, camera and
gallery, and anything that happens after the app is unlocked.

A passing check means no violation exists inside those abstractions and bounds. It is not a proof
about the Swift code.

## Limits

- The attacker is not a separate process. TLC picks every input at every step, which covers an
  attacker who can type anything and kill the app at any moment.
- Two concurrent flows break several properties: a pill flow that started before a wipe finishes can
  write a PIN record after it, and one flow's success can reset the counter under another flow's
  wipe. The app prevents this by being single-window (`UIRequiresFullScreen = YES` and
  `UIApplicationSupportsMultipleScenes = NO`), and `SingleWindowGuardTests` fails if either changes.
- `StateBound` in the `.tla` stops exploration once counters exceed the threshold, to keep the search finite.

## Keeping the model honest

Each action in `SnapSafeAuth.tla` is commented with the Swift function it mirrors. When you change
`VerifyPinUseCase`, `AuthorizePinUseCase`, `AuthorizationRepository`, `PINVerificationViewModel` or
`SecurityResetUseCase`, update the matching action and re-run `check.sh`. The header of the `.tla`
file has a short TLA+ primer.
