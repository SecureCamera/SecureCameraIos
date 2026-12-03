# Auth, lockout, poison-pill and wipe: TLA+ model findings

Commit the model was written against: `6f98531`. Model: `docs/tla/SnapSafeAuth.tla`.
Checker: TLC (`tla2tools.jar`), run through `docs/tla/check.sh`.

## Summary

Modelling the unlock flow as a state machine and letting TLC try every ordering of events found
five design issues in the current code. All five are about **ordering of steps**, not about the
cryptography. None needs a flaw in Argon2, AES-GCM or the Secure Enclave usage.

| # | Finding | My severity | Needs |
|---|---|---|---|
| 1 | Lockout is counted after the guess is evaluated and enforced only in the view model | Low | process kill at a precise instant, or a second PIN screen |
| 2 | Session is authorized before the decryption key exists | Medium | a transient key-derivation failure (no attacker needed) |
| 3 | Key can be cached after the session was locked | Low | backgrounding the app during key derivation |
| 4 | An interrupted wipe leaves data on disk and is never resumed | Medium | process kill during the wipe |
| 5 | A failed poison-pill activation deletes real data, then reports "Invalid PIN" | Medium | the last activation step failing |

Severity is my judgement from reading the code, not a measured exploit. I did not build an exploit
for any of these.

With three proposed fixes switched on in the model, findings 1 to 4 no longer occur (for one
verification flow). Finding 5 is not addressed by those fixes and needs its own design change.

## How this was found

The model has one action per awaited step of the real code, plus the environment: a process kill at
any instant, a session lock (backgrounding), and the four-step wipe. TLC enumerates every reachable
state and checks six properties. When one fails, it prints the shortest sequence of steps that
breaks it. Primer and syntax notes are in the header of `SnapSafeAuth.tla`.

Configuration: `MaxAttempts = 2` (the app uses 10), at most one process kill, one verification flow
(the app is full-screen only: `INFOPLIST_KEY_UIRequiresFullScreen = YES`,
`SnapSafe.xcodeproj/project.pbxproj:1414`, so a single PIN screen exists at a time).

Reproduce:
```bash
FLOWS='{f1}' docs/tla/check.sh broken            # today's design
FLOWS='{f1}' docs/tla/check.sh fixed             # with the three fixes
FLOWS='{f1}' docs/tla/check.sh broken WipeCompleteness   # one property, prints the trace
```

## Results

| Property (the promise) | Today | With fixes |
|---|---|---|
| `LockoutBudget`: wrong guesses are limited to the budget | violated | holds |
| `NoUnlockAfterBudget`: no lucky unlock after the budget is spent | violated | holds |
| `AuthImpliesKey`: "unlocked" means the key is there | violated | holds |
| `KeyOnlyWhileAuthorized`: key in memory only while authorized | violated | holds |
| `WipeCompleteness`: a started wipe finishes, or leaves nothing recoverable, or is resumable | violated | holds |
| `PillLooksLikeUnlock`: the pill is indistinguishable from a normal unlock | violated | **violated** |

## Findings

### 1. Lockout is counted after evaluation and enforced only in the UI

**Model trace (today):** a wrong guess is evaluated, the process dies, and further guesses are
evaluated while the persisted counter has not moved. Ending the trace with a correct guess
gives an unlock after the budget was spent.

**Code:**
- `VerifyPinUseCase.verifyPin` evaluates the PIN first (`SnapSafe/Data/UseCases/VerifyPinUseCase.swift:58-79`)
  and increments the counter only afterwards (`:79`). It never checks the counter.
- The wipe at the limit is triggered by the view model, from the value returned for that one attempt
  (`SnapSafe/Screens/PinVerification/PINVerificationViewModel.swift:172-179`). The trigger is edge-driven
  and lives in UI code, so it does not survive a kill between the counter write and the `Task` that
  runs `reset()`.

**Reality check:** a guess whose process is killed before the counter write also hides its own result
from the person guessing, and the timing window is very small. Hence low severity. The structural
point stands: the lockout is not enforced where the PIN is verified.

**Fix (confirmed in the model for one flow):** reserve the attempt atomically before evaluating the
PIN, refuse to evaluate when the persisted counter is at the limit, decide the wipe from the live
persisted counter, and refund only on a transient failure that happens after the PIN was proven
correct (never while a wipe is running). Put the decision in the repository, the single writer of
the counter, rather than in the view model.

### 2. Session authorized before the key exists

**Model trace (today):** PIN accepted, session authorized, key derivation fails. Final state:
`authorized = TRUE`, no cached key, no unlock in flight.

**Code:** `AuthorizePinUseCase` calls `authorizeSession()` and `resetFailedAttempts()`
(`SnapSafe/Data/UseCases/AuthorizePinUseCase.swift:32-33`) and only afterwards
`VerifyPinUseCase` derives the key (`VerifyPinUseCase.swift:85`). On a transient failure it returns
`.failure`, but the authorized flag is already set, and the rest of the app reacts to that flag
(`ContentViewModel` observes `isAuthorized`).

**Effect:** the app can navigate to the camera while the sheet reports a retryable error, with no
key to encrypt or decrypt with. It also means the counter was reset by an attempt that did not
complete.

**Fix (confirmed):** derive the key first and authorize only if it succeeded and the key is still
cached at that moment; reset the counter after authorizing.

### 3. Key can be cached after the session was locked

**Model trace (today):** PIN accepted and session authorized, the session is locked (background),
then key derivation finishes and caches the key. Final state: key in memory, session not authorized.

**Code:** `InvalidateSessionUseCase.invalidateSession`
(`SnapSafe/Data/UseCases/InvalidateSessionUseCase.swift:24-28`, called from
`SecurityOverlayViewModel.swift:183`) evicts the key and revokes authorization, but the unlock that
is mid-derivation is not cancelled and re-caches the key afterwards
(`HardwareEncryptionScheme.swift:135`).

**Effect:** a decryption key stays in process memory while the app shows the lock screen. It is
memory only and short lived, so low severity.

**Fix (confirmed):** the same reordering as finding 2 (authorize only if the key is still present)
removes this case in the model. A cleaner implementation also cancels the in-flight unlock when the
session is invalidated.

### 4. An interrupted wipe leaves data behind and is never resumed

**Model trace (today):** two wrong guesses trigger the wipe, step 1 runs, the process dies.
Final state: PIN record and counter erased, photos, DEKs and hardware keys still on disk,
nothing left to restart the wipe.

**Code:** `SecurityResetUseCase.reset` runs four awaited steps in this order
(`SnapSafe/Data/UseCases/SecurityResetUseCase.swift:51-53`): settings reset, image repository,
encryption scheme (hardware keys, then DEKs). The settings reset clears the PIN record and the
failed-attempt counter first (`FileBasedSettingsDataSource.swift:272-296`), which are exactly the
state that would let a later launch notice the wipe was unfinished. After a kill the app looks like a
fresh install.

**Effect:** the wipe exists to protect data when someone is guessing the PIN. If it can be
interrupted, the protected data may remain, still encrypted but with its keys not destroyed. The
size of the window grows with the number of photos and videos to delete.

**Fix (confirmed):** destroy key material first (hardware keys, DEKs), then delete files, and erase
the PIN record and counter last. An interrupted wipe is then either already unrecoverable or still
shows the counter at the limit, so the next launch can finish it. This requires the level-triggered
check from finding 1.

### 5. Poison-pill activation can fail silently after deleting real data

**Model trace (today):** the pill PIN is entered, the real DEK and photos are deleted, the final
step (making the pill PIN the active PIN) fails, and the PIN check that follows rejects the input.

**Code:** `VerifyPinUseCase.swift:66-68` runs the three activation steps in order. The last one,
`PinRepositoryImpl.activatePoisonPill` (`SnapSafe/Data/PIN/PinRepositoryImpl.swift:168-189`), logs and
returns on every failure path (no hashed pill PIN available, encryption error). `verifyPin` carries on
to the normal PIN check, which fails, and counts a failed attempt.

**Effect:** the person coerced into entering the pill PIN sees "Invalid PIN" after their real data was
already deleted. That tells an observer the pill fired, and burns an attempt.

**Fix (not covered by the model's switches):** needs a design decision. Options: perform the PIN
swap first, or persist an "activation in progress" marker and treat the next entry of the pill PIN
as success; or make the steps one recoverable operation that cannot leave the visible state
inconsistent with the deleted data.

## Status of fixes (checked against the model)

`docs/tla/check.sh shipped` models the Swift code as committed. Individual switches can also be set
with `WIPE_ORDER`, `REVOKE_ON_DERIVE_FAILURE`, `REFUSE_AT_LIMIT`, `RESERVE_FIRST`, `AUTH_AFTER_KEY`
(`TRUE`/`FALSE`, see the header of `check.sh`).

| Change in the Swift code | Commit | Model switch |
|---|---|---|
| Wipe order: keys, media, videos, settings (finding 4) | `5de8cb1` | `FixWipeOrder` |
| Revoke the session when key derivation fails (finding 2) | `27ac28d` | `RevokeOnDeriveFailure` |
| `verifyPin` refuses when the persisted counter is at the limit (finding 1, second half) | `180e516` | `RefuseAtLimit` |
| After key derivation, evict the key if the session was locked meanwhile (finding 3) | uncommitted | `EvictIfLockedAfterDerive` |

Results, one flow, `MaxAttempts = 2`, one process kill (the same verdicts hold with two kills and
with `MaxAttempts = 3`):

| Property | Original code | As shipped |
|---|---|---|
| `AuthImpliesKey` | violated | **holds** |
| `WipeCompleteness` | violated | **holds** |
| `WipeLostWithPinIntact` (diagnostic: a wipe lost while the PIN record survives) | violated | **holds** |
| `LockoutBudget`, `NoUnlockAfterBudget` | violated | still violated: finding 1, first half |
| `KeyOnlyWhileAuthorized` | violated | **holds** |
| `PillLooksLikeUnlock` | violated | still violated: finding 5 |

Each shipped change is needed. Turning one off at a time (the evict-after-derive change is the
only one that `KeyOnlyWhileAuthorized` depends on; removing it makes only that property fail):

| | `WipeCompleteness` | `AuthImpliesKey` | `WipeLostWithPinIntact` |
|---|---|---|---|
| shipped | holds | holds | holds |
| minus wipe order | violated | holds | holds |
| minus revoke on derive failure | holds | violated | holds |
| minus refuse at limit | violated | violated | violated |

**Why the earlier "fixed" run hid this.** `check.sh fixed` switches everything on together, and TLC
prints one counterexample per violated property: the shortest. `WipeCompleteness` had two independent
causes (an interrupted wipe, and a correct unlock racing a queued wipe). Only after fixing the first
did the second appear. Run the switches one at a time before concluding that a fix is sufficient.

**The unlock-vs-queued-wipe race** (closed by `RefuseAtLimit`): the wipe is started in an unawaited
`Task` after the counter reaches the limit, and `verifyPin` used to ignore the counter. A correct PIN
entered while the wipe was queued or running was accepted, reset the counter to 0 (losing the record
that a wipe is due) or left `authorized = TRUE` after the wipe evicted the key. It existed in the
original code. The wipe-order change made its window longer, because the PIN record is now kept until
the end of the wipe.

**What is still open**
- Finding 1, first half: a guess is evaluated before the counter is written, so a kill in between
  gives a free guess. Needs `ReserveFirst` (count first, refund on a transient failure).
- Finding 5: the poison pill can delete real data and then report "Invalid PIN". Needs a design change.
- Two concurrent verification flows still break several properties. Not reachable while the app is
  full-screen only.

## Things the model flagged that are not issues today

- **Two concurrent verification flows** (for example two iPad windows) break lockout and wipe
  properties even with the fixes: a pill flow that started before a wipe finishes can write a PIN
  record after it, and one flow's success can zero the counter under another flow's wipe. The app is
  full-screen only, so a single PIN screen exists. This becomes relevant if multiple windows are ever
  enabled, or if another code path calls `verifyPin`.
- **Guess counting after a success** is not meaningful, because the person who unlocked knows the
  PIN. The model stops counting once someone has unlocked.

## Limits of this analysis

- TLC checks the model, not the Swift. A passing property means no violation inside the
  abstractions: one flow, `MaxAttempts = 2`, one process kill, three PINs ("real", "pill", "bad"),
  keys and photos as booleans.
- Time, backoff, Argon2 cost, decoy photo handling and the camera/gallery are not modelled.
- Findings 1 to 5 are traced to specific code, but I did not write failing tests or fixes for them.
- Severity ratings are my judgement and are untested against a real device.

## Suggested order of work

1. Finding 4 (wipe order): small change, large effect on the guarantee the wipe is meant to give.
2. Finding 2 (authorize after key): small reordering in `AuthorizePinUseCase` and `VerifyPinUseCase`.
3. Finding 1 (reserve-first and enforce in the repository): moves the lockout out of the view model.
   Pair it with unit tests that use the existing fake clock and encryption scheme.
4. Finding 5 (poison pill): needs a design decision first.
5. Finding 3: falls out of finding 2, plus cancellation of the in-flight unlock.

After each change, re-run `check.sh` in `fixed` mode and keep the model's steps aligned with the Swift.
