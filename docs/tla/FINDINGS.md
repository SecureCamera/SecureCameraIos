# What the model verifies, and where it stops

Run `docs/tla/check.sh` to reproduce. `README.md` explains the model, the step names and the
properties.

Result with one verification flow, `MaxAttempts = 2`, one process kill (the same holds with two kills,
with `MaxAttempts = 3`, and with kills disabled):

| Property | Result |
|---|---|
| `LockoutBudget` | holds |
| `NoUnlockAfterBudget` | holds |
| `AuthImpliesKey` | holds |
| `KeyOnlyWhileAuthorized` | holds |
| `WipeCompleteness` | holds |
| `PillLooksLikeUnlock` | holds |

## Design decisions the properties depend on

Each of these is modelled. Reverting one in the Swift (and in the model) makes at least one property fail.

1. **The attempt is counted before the PIN is evaluated, and the count is on disk before evaluation
   starts.** `VerifyPinUseCase.verifyPin` calls `incrementFailedAttempts()` first;
   `FileBasedSettingsDataSource.incrementFailedPinAttempts` writes the file before it returns. A
   correct PIN consumes the reservation: `authorizePin` resets the counter, and key derivation comes
   after that, so a transient failure later does not burn an attempt. (`LockoutBudget`,
   `NoUnlockAfterBudget`)
2. **`verifyPin` refuses to evaluate anything once the persisted counter is at the limit**, and
   starts the wipe itself (`SecurityResetUseCase.startReset`, which joins a wipe already running) and returns `.lockedOut`. A wrong PIN that spends the budget does the same. This also finishes a wipe that was
   interrupted, and stops a correct PIN entered while a wipe is queued from unlocking or resetting
   the counter. (`WipeCompleteness`, `NoUnlockAfterBudget`)
3. **The wipe destroys key material first and erases the PIN record and counter last**
   (`SecurityResetUseCase`). An interrupted wipe is either already unrecoverable or still shows the
   counter at the limit. (`WipeCompleteness`)
4. **If key derivation fails after a correct PIN, the session is revoked**, and **if the session was
   locked while the key was being derived, the key is evicted again.** (`AuthImpliesKey`,
   `KeyOnlyWhileAuthorized`)
5. **Poison-pill activation reads its record first, deletes real data second, and makes the pill PIN
   the active PIN last.** The pill record is stored in the same format as the active PIN record, so
   activation copies it as it is (`PinRepositoryImpl.preparePoisonPillActivation` and
   `commitPoisonPillActivation`). Nothing can fail between "the pill PIN verified" and "the real data
   is deleted", so the pill never ends in "Invalid PIN" with real data already gone.
   (`PillLooksLikeUnlock`)
6. **The app is single-window**, so only one PIN-verification flow exists at a time
   (`UIRequiresFullScreen = YES`, `UIApplicationSupportsMultipleScenes = NO` in `Snap-Safe-Info.plist`).
   `SingleWindowGuardTests` fails if either changes.

## Known limits

- **Two concurrent verification flows** violate several properties: a pill flow that started before a
  wipe finishes can write a PIN record after it, and one flow's success can reset the counter under
  another flow's wipe. The model assumes one flow; to see them, set `FLOWS='{f1, f2}'` in `check.sh`. Allowing multiple
  windows, or calling `verifyPin` from a second code path, requires fixing these first.
- **Backoff is not covered.** Time is not modelled. Backoff is enforced only in
  `PINVerificationViewModel` (the unlock button is disabled while it runs), not inside `verifyPin`.
  The lockout budget, which is modelled, is enforced in `verifyPin`.
- **A kill during poison-pill activation** leaves the real key deleted but the pill PIN not yet the
  active PIN. Entering the pill PIN again completes the activation (the pill record is still there);
  entering the real PIN unlocks an empty vault. Neither shows "Invalid PIN".
- **A wrong guess whose process is killed before the count is on disk** cannot occur by design: the
  count is written before evaluation. A kill after the count and before the result simply costs the
  user that attempt.
- **Guess counting after a success** is not meaningful because the person who unlocked knows the PIN.
  The model stops counting guesses once someone has unlocked.

## Limits of the analysis

- TLC checks the model, not the Swift. A passing property means no violation inside the abstractions:
  one flow, `MaxAttempts = 2`, one process kill, three PINs (`real`, `pill`, `bad`), keys and photos
  as booleans.
- Time, backoff, Argon2 cost, decoy photos and the camera and gallery are not modelled.
- The model is kept in step with the Swift by hand: one action per awaited step.
