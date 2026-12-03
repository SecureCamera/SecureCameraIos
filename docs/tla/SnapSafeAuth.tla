---------------------------- MODULE SnapSafeAuth ----------------------------
(***************************************************************************)
(* Model of SnapSafe's PIN unlock, lockout, poison-pill and wipe logic.    *)
(*                                                                         *)
(* Source of truth (read these when changing the model):                   *)
(*   VerifyPinUseCase.verifyPin        - the unlock flow (our `fs` steps)  *)
(*   AuthorizePinUseCase.authorizePin  - authorize + reset counter         *)
(*   AuthorizationRepository           - counter, session, Lock            *)
(*   PINVerificationViewModel          - triggers the wipe at >= MAX       *)
(*   SecurityResetUseCase.reset        - the wipe, in 4 separate steps     *)
(*                                                                         *)
(* HOW TO READ THIS FILE (TLA+ in 60 seconds)                              *)
(*   - VARIABLES are the machine's state. A *state* is one assignment.     *)
(*   - Init says what states we may start in.                              *)
(*   - Next is a disjunction of *actions*. An action is a predicate over   *)
(*     the current state (x) and the next state (x'). "x' = e" means x     *)
(*     becomes e. UNCHANGED <<x, y>> means "x' = x /\ y' = y".             *)
(*   - TLC explores EVERY reachable state by trying every enabled action   *)
(*     in every order. That is how it finds race conditions: it does not   *)
(*     sample interleavings, it enumerates them.                           *)
(*   - An INVARIANT is a predicate that must hold in every reachable       *)
(*     state. If TLC finds a state where it is false, it prints the        *)
(*     shortest sequence of actions that gets there (a counterexample).    *)
(*                                                                         *)
(* ABSTRACTIONS (deliberate, so the state space stays small)               *)
(*   - MaxAttempts is 2 in the checks, 10 in the app. The structure of     *)
(*     each bug is the same for any N.                                     *)
(*   - Three PINs only: "real", "pill" (poison pill), "bad" (any wrong).   *)
(*   - Keys and photos are booleans: do they still exist / is it cached.   *)
(*   - Time, backoff, and Argon2 cost are not modelled.                    *)
(*   - The attacker is not a separate process. Instead TLC chooses every   *)
(*     input at every step, so it covers "attacker types anything".        *)
(***************************************************************************)
EXTENDS Integers, Sequences, TLC

CONSTANTS
    MaxAttempts,      \* lockout threshold (AuthorizationRepository.MAX_FAILED_ATTEMPTS)
    Flows,            \* concurrent verification flows, e.g. two iPad scenes
    MaxCrashes,       \* how many process kills the checker may inject
    \* Design switches. All FALSE = the code as it is today.
    ReserveFirst,     \* count the attempt BEFORE evaluating the PIN
    FixAuthAfterKey,  \* derive the key first, authorize the session only if it worked
    FixWipeOrder,     \* wipe: destroy keys first, erase the lockout counter last
    RevokeOnDeriveFailure, \* cheap variant of FixAuthAfterKey: if key derivation fails,
                           \* clear the authorized flag that authorizePin already set
    EvictIfLockedAfterDerive, \* after key derivation, if the session is no longer authorized
                           \* (locked meanwhile), evict the key that was just cached
    RefuseAtLimit          \* cheap variant of ReserveFirst: verifyPin reads the persisted
                           \* counter first and refuses (re-triggering the wipe) at the limit,
                           \* but still counts a wrong guess AFTER evaluating it

VARIABLES
    \* ---- persisted (survive a process kill) ----
    stored,           \* the PIN record: "real" | "pill" | "none" (after wipe)
    pillCfg,          \* a poison-pill PIN is configured
    failed,           \* persisted failed-attempt counter
    photos,           \* real encrypted photos still on disk
    dekOld,           \* the DEK that decrypts those photos still on disk
    hwKeys,           \* Secure Enclave / keychain keys still exist
    \* ---- in memory (lost on kill) ----
    authorized,       \* AuthorizationRepository.isAuthorizedValue
    keyCached,        \* decryption key cached in memory
    wipe,             \* NoWipe (-1), or 0..4 = steps of reset() already done
    fs,               \* per-flow state: pc, inp, ret, res
    \* ---- ghost variables: only for stating properties, not in the app ----
    wipeTriggered,    \* a wipe was ever requested
    consec,           \* wrong guesses EVALUATED since the last success / wipe
    crashes,
    won,              \* someone has unlocked: they know the PIN, guessing is moot
    lucky             \* an unlock happened after the guess budget was already spent

pers == <<stored, pillCfg, failed, photos, dekOld, hwKeys>>
mem  == <<authorized, keyCached>>
gh   == <<wipeTriggered, consec, crashes, won, lucky>>
vars == <<pers, mem, wipe, fs, gh>>

\* TLC cannot compare strings with numbers, so "no wipe running" is -1.
NoWipe == -1

Inputs == {"real", "pill", "bad"}
PCs == {"idle", "pillCheck", "pillDek", "pillPhotos", "pillPin",
        "auth", "authz", "reset", "derive", "inc", "ui"}

TypeOK ==
    /\ stored \in {"real", "pill", "none"}
    /\ pillCfg \in BOOLEAN
    /\ failed \in 0..(MaxAttempts + 2)
    /\ photos \in BOOLEAN /\ dekOld \in BOOLEAN /\ hwKeys \in BOOLEAN
    /\ authorized \in BOOLEAN /\ keyCached \in BOOLEAN
    /\ wipe \in {NoWipe} \cup 0..4
    /\ \A f \in Flows :
         /\ fs[f].pc \in PCs
         /\ fs[f].inp \in Inputs \cup {"none"}
         /\ fs[f].ret \in 0..(MaxAttempts + 2)
         /\ fs[f].res \in {"none", "ok", "reject"}
    /\ wipeTriggered \in BOOLEAN /\ won \in BOOLEAN /\ lucky \in BOOLEAN
    /\ consec \in 0..(MaxAttempts + 2)
    /\ crashes \in 0..MaxCrashes

(* Keep the search finite: stop exploring once counters run past the limit. *)
StateBound == failed <= MaxAttempts + 1 /\ consec <= MaxAttempts + 1

Init ==
    /\ stored = "real" /\ pillCfg = TRUE /\ failed = 0
    /\ photos = TRUE /\ dekOld = TRUE /\ hwKeys = TRUE
    /\ authorized = FALSE /\ keyCached = FALSE
    /\ wipe = NoWipe
    /\ fs = [f \in Flows |-> [pc |-> "idle", inp |-> "none", ret |-> 0, res |-> "none"]]
    /\ wipeTriggered = FALSE /\ consec = 0 /\ crashes = 0
    /\ won = FALSE /\ lucky = FALSE

Goto(f, p) == fs' = [fs EXCEPT ![f].pc = p]

(***************************************************************************)
(* Unlock flow, one action per `await`-separated step of verifyPin.        *)
(* Each flow is one PINVerificationViewModel. One flow per scene/window.   *)
(***************************************************************************)

\* The user (or attacker) submits an input. The VM's isLoading flag only
\* stops THE SAME flow from starting twice, hence `pc = "idle"` per flow.
Start(f, i) ==
    /\ fs[f].pc = "idle"
    /\ stored # "none"
    /\ ~authorized          \* the PIN screen is only shown while locked
    /\ IF (ReserveFirst \/ RefuseAtLimit) /\ failed >= MaxAttempts
         \* Fixed design: refuse to evaluate, and re-trigger the wipe
         \* from persisted state (level-triggered, not edge-triggered).
         \* (VerifyPinUseCase.verifyPin reads the persisted counter first.)
         THEN /\ fs' = [fs EXCEPT ![f].pc = "ui", ![f].inp = i,
                                  ![f].ret = failed, ![f].res = "none"]
              /\ UNCHANGED failed
         ELSE IF ReserveFirst
                \* Fixed design: atomically count the attempt, THEN evaluate.
                THEN /\ fs' = [fs EXCEPT ![f].pc = "pillCheck", ![f].inp = i,
                                         ![f].ret = failed + 1, ![f].res = "none"]
                     /\ failed' = failed + 1
                ELSE /\ fs' = [fs EXCEPT ![f].pc = "pillCheck", ![f].inp = i,
                                         ![f].res = "none"]
                     /\ UNCHANGED failed
    /\ UNCHANGED <<stored, pillCfg, photos, dekOld, hwKeys, mem, wipe, gh>>

\* hasPoisonPillPin() && verifyPoisonPillPin(pin)
PillCheck(f) ==
    /\ fs[f].pc = "pillCheck"
    /\ Goto(f, IF pillCfg /\ fs[f].inp = "pill" THEN "pillDek" ELSE "auth")
    /\ UNCHANGED <<pers, mem, wipe, gh>>

\* encryptionScheme.activatePoisonPill: delete the real DEK
PillDek(f) ==
    /\ fs[f].pc = "pillDek"
    /\ dekOld' = FALSE
    /\ Goto(f, "pillPhotos")
    /\ UNCHANGED <<stored, pillCfg, failed, photos, hwKeys, mem, wipe, gh>>

\* imageRepo.activatePoisonPill: delete real photos, evict the key
PillPhotos(f) ==
    /\ fs[f].pc = "pillPhotos"
    /\ photos' = FALSE
    /\ keyCached' = FALSE
    /\ Goto(f, "pillPin")
    /\ UNCHANGED <<stored, pillCfg, failed, dekOld, hwKeys, authorized, wipe, gh>>

\* pinRepository.activatePoisonPill: the pill PIN becomes THE PIN.
\* The code logs and swallows errors here, so it may silently not happen.
PillPin(f) ==
    /\ fs[f].pc = "pillPin"
    /\ \/ /\ stored' = "pill" /\ pillCfg' = FALSE
       \/ /\ UNCHANGED <<stored, pillCfg>>
    /\ Goto(f, "auth")
    /\ UNCHANGED <<failed, photos, dekOld, hwKeys, mem, wipe, gh>>

\* authorizePin: compare the input with whatever PIN is stored right now.
Auth(f) ==
    /\ fs[f].pc = "auth"
    /\ LET ok == stored # "none" /\ fs[f].inp = stored
       IN /\ fs' = [fs EXCEPT ![f].res = IF ok THEN "ok" ELSE "reject",
                              ![f].pc = IF ok
                                          THEN (IF FixAuthAfterKey THEN "derive" ELSE "authz")
                                          ELSE (IF ReserveFirst THEN "ui" ELSE "inc")]
          /\ consec' = IF ok \/ stored = "none" THEN consec ELSE consec + 1
    /\ UNCHANGED <<pers, mem, wipe, wipeTriggered, crashes, won, lucky>>

\* authRepository.authorizeSession()
Authz(f) ==
    /\ fs[f].pc = "authz"
    /\ IF FixAuthAfterKey /\ ~keyCached
         THEN /\ Goto(f, "idle") /\ UNCHANGED authorized
         ELSE /\ Goto(f, "reset") /\ authorized' = TRUE
    /\ IF FixAuthAfterKey /\ ~keyCached
         THEN UNCHANGED <<won, lucky>>
         ELSE /\ won' = TRUE
              /\ lucky' = (lucky \/ (~won /\ consec >= MaxAttempts))
    /\ UNCHANGED <<pers, keyCached, wipe, wipeTriggered, consec, crashes>>

\* authRepository.resetFailedAttempts()
Reset(f) ==
    /\ fs[f].pc = "reset"
    /\ failed' = 0 /\ consec' = 0
    /\ Goto(f, IF FixAuthAfterKey THEN "idle" ELSE "derive")
    /\ UNCHANGED <<stored, pillCfg, photos, dekOld, hwKeys, mem, wipe, wipeTriggered, crashes, won, lucky>>

\* encryptionScheme.deriveAndCacheKey: may fail transiently (device locked...).
Derive(f) ==
    /\ fs[f].pc = "derive"
    /\ \/ /\ keyCached' = IF EvictIfLockedAfterDerive /\ ~FixAuthAfterKey /\ ~authorized
                                THEN FALSE ELSE TRUE
          /\ Goto(f, IF FixAuthAfterKey THEN "authz" ELSE "idle")
          /\ UNCHANGED <<failed, authorized>>
       \/ /\ UNCHANGED keyCached
          /\ Goto(f, "idle")
          \* RevokeOnDeriveFailure: VerifyPinUseCase's catch block calls
          \* authRepo.revokeAuthorization(). It only matters when the old
          \* design already set the flag; the fixed design never did.
          /\ authorized' = IF RevokeOnDeriveFailure THEN FALSE ELSE authorized
          \* Fixed design refunds the reserved attempt: a transient failure
          \* happens AFTER the PIN was proven correct, so it leaks nothing.
          \* Never refund while a wipe is running (model-checking found that a
          \* refund could lower the counter under an already-requested wipe).
          /\ failed' = IF ReserveFirst /\ failed > 0 /\ wipe = NoWipe
                         THEN failed - 1 ELSE failed
    /\ UNCHANGED <<stored, pillCfg, photos, dekOld, hwKeys, wipe, gh>>

\* authRepo.incrementFailedAttempts(): atomic read-modify-write (the M1 fix).
Inc(f) ==
    /\ fs[f].pc = "inc"
    /\ failed' = failed + 1
    /\ fs' = [fs EXCEPT ![f].ret = failed + 1, ![f].pc = "ui"]
    /\ UNCHANGED <<stored, pillCfg, photos, dekOld, hwKeys, mem, wipe, gh>>

\* PINVerificationViewModel: `if failedAttempts >= MAX { Task { reset() } }`
\* This is EDGE-triggered off the value this flow got back, not off storage.
UI(f) ==
    /\ fs[f].pc = "ui"
    /\ Goto(f, "idle")
    \* Today: judged from the count this flow got back (stale by now).
    \* Fixed: judged from the live persisted counter.
    /\ IF (IF ReserveFirst THEN failed ELSE fs[f].ret) >= MaxAttempts /\ wipe = NoWipe
         THEN wipe' = 0 /\ wipeTriggered' = TRUE
         ELSE UNCHANGED <<wipe, wipeTriggered>>
    /\ UNCHANGED <<pers, mem, consec, crashes, won, lucky>>

(***************************************************************************)
(* SecurityResetUseCase.reset(): four separate awaited steps.              *)
(* Current order: settings (PIN record + counter), photos, HW keys, DEKs.  *)
(***************************************************************************)
WipeOrder == IF FixWipeOrder THEN <<"hw", "dek", "photos", "settings">>
                            ELSE <<"settings", "photos", "hw", "dek">>

WipeEffect(name) ==
    /\ stored'    = IF name = "settings" THEN "none" ELSE stored
    /\ pillCfg'   = IF name = "settings" THEN FALSE  ELSE pillCfg
    /\ failed'    = IF name = "settings" THEN 0      ELSE failed
    /\ consec'    = IF name = "settings" THEN 0      ELSE consec
    /\ photos'    = IF name = "photos"   THEN FALSE  ELSE photos
    /\ keyCached' = IF name = "photos"   THEN FALSE  ELSE keyCached
    /\ hwKeys'    = IF name = "hw"       THEN FALSE  ELSE hwKeys
    /\ dekOld'    = IF name = "dek"      THEN FALSE  ELSE dekOld

WipeStep ==
    /\ wipe \in 0..3
    /\ WipeEffect(WipeOrder[wipe + 1])
    /\ wipe' = wipe + 1
    /\ UNCHANGED <<authorized, fs, wipeTriggered, crashes, won, lucky>>

(***************************************************************************)
(* Environment actions                                                     *)
(***************************************************************************)

\* Backgrounding / session timeout: InvalidateSessionUseCase
Lock ==
    /\ authorized
    /\ authorized' = FALSE /\ keyCached' = FALSE
    /\ UNCHANGED <<pers, wipe, fs, gh>>

\* The process dies at any instant (force-quit, jetsam, power loss).
\* Disk survives; memory, in-flight flows and an in-flight wipe Task do not.
Crash ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ authorized' = FALSE /\ keyCached' = FALSE
    /\ fs' = [f \in Flows |-> [pc |-> "idle", inp |-> "none", ret |-> 0, res |-> "none"]]
    /\ wipe' = IF wipe \in 0..3 THEN NoWipe ELSE wipe
    /\ UNCHANGED <<pers, wipeTriggered, consec, won, lucky>>

Next ==
    \/ \E f \in Flows, i \in Inputs : Start(f, i)
    \/ \E f \in Flows :
         \/ PillCheck(f) \/ PillDek(f) \/ PillPhotos(f) \/ PillPin(f)
         \/ Auth(f) \/ Authz(f) \/ Reset(f) \/ Derive(f) \/ Inc(f) \/ UI(f)
    \/ WipeStep
    \/ Lock
    \/ Crash

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* PROPERTIES (all stated as invariants). Each one is a design promise.    *)
(***************************************************************************)

recoverable == photos /\ dekOld /\ hwKeys

\* P1. After MaxAttempts wrong guesses have been EVALUATED, no further guess
\*     may be evaluated before the wipe. (The attacker's guess budget.)
\*     Only meaningful until someone unlocks: after that they know the PIN.
LockoutBudget == ~won => consec <= MaxAttempts

\* P2. Once the budget is spent, nobody gets unlocked by a lucky next guess.
NoUnlockAfterBudget == ~lucky

\* P3. If the UI says "unlocked" and no unlock is still in flight, the
\*     decryption key is really there. (The in-flight carve-out excludes the
\*     harmless instant between authorizeSession and key derivation.)
AuthImpliesKey ==
    authorized => (keyCached \/ \E f \in Flows : fs[f].pc \in {"reset", "derive", "authz"})

\* P4. A decryption key sits in memory only while a session is authorized
\*     (or while an unlock is one step from authorizing it).
KeyOnlyWhileAuthorized ==
    keyCached => (authorized \/ \E f \in Flows : fs[f].pc = "authz")

\* P5. A wipe that was started either finishes, or leaves the data
\*     unrecoverable, or is still resumable from persisted state
\*     (the counter still says "wipe me").
WipeCompleteness ==
    (wipeTriggered /\ wipe = NoWipe) => (~recoverable \/ failed >= MaxAttempts)

\* Diagnostic (not a design promise): the signature of a LOST wipe. A wipe was
\* requested and is no longer running, yet the PIN record is intact, the counter
\* is back at 0 and everything is still recoverable. WipeCompleteness can be
\* violated for several different reasons; this separates this one from the
\* "interrupted after step 1" reason, where the PIN record is already gone.
WipeLostWithPinIntact ==
    ~(wipeTriggered /\ wipe = NoWipe /\ stored = "real" /\ failed = 0 /\ recoverable)

\* P6. Entering the poison-pill PIN under duress must look like a normal
\*     unlock. If real data is gone but the app says "invalid PIN", the
\*     attacker learns the pill fired, and the user burned an attempt.
PillLooksLikeUnlock ==
    \A f \in Flows :
        ~(fs[f].res = "reject" /\ fs[f].inp = "pill" /\ ~dekOld /\ ~wipeTriggered)

=============================================================================
