-------------------- MODULE FileUploadAttemptSettlement ---------------------
EXTENDS Naturals

CONSTANTS FenceProgressByAttempt, GuardPhaseOnly, MaxAttempts
ASSUME /\ FenceProgressByAttempt \in BOOLEAN
       /\ GuardPhaseOnly \in BOOLEAN
       /\ MaxAttempts \in Nat
       /\ MaxAttempts >= 2

Attempts == 1..MaxAttempts
ProgressValues == {1, 2}
ProgressMessages == [attempt : Attempts, value : ProgressValues]
Phases == {"none", "preparing", "uploading", "failed"}
AttemptStates == {"idle", "preparing", "uploading", "settled"}

VARIABLES
    jobPresent,
    jobPhase,
    jobProgress,
    jobProgressOwner,
    canRetry,
    contextPresent,
    prepared,
    nextAttempt,
    activeAttempt,
    activeTask,
    attemptState,
    queuedProgress

vars == <<jobPresent, jobPhase, jobProgress, jobProgressOwner, canRetry,
          contextPresent, prepared, nextAttempt, activeAttempt, activeTask,
          attemptState, queuedProgress>>

(* ios/MimiRemote/Sources/Features/Conversation/FileUploadStore.swift:
   start(selectedURL:...) creates one job + context and calls run(id:). *)
Init ==
    /\ jobPresent = FALSE
    /\ jobPhase = "none"
    /\ jobProgress = 0
    /\ jobProgressOwner = 0
    /\ canRetry = FALSE
    /\ contextPresent = FALSE
    /\ prepared = FALSE
    /\ nextAttempt = 0
    /\ activeAttempt = 0
    /\ activeTask = 0
    /\ attemptState = [a \in Attempts |-> "idle"]
    /\ queuedProgress = {}

StartJob ==
    /\ ~jobPresent
    /\ ~contextPresent
    /\ nextAttempt = 0
    /\ jobPresent' = TRUE
    /\ jobPhase' = "preparing"
    /\ jobProgress' = 0
    /\ jobProgressOwner' = 0
    /\ canRetry' = FALSE
    /\ contextPresent' = TRUE
    /\ prepared' = FALSE
    /\ nextAttempt' = 1
    /\ activeAttempt' = 1
    /\ activeTask' = 1
    /\ attemptState' = [attemptState EXCEPT ![1] = "preparing"]
    /\ UNCHANGED queuedProgress

(* FileAttachmentPreparer.prepare completes on attempt a and enters upload. *)
FinishPrepare(a) ==
    /\ a \in Attempts
    /\ attemptState[a] = "preparing"
    /\ IF contextPresent /\ activeAttempt = a /\ activeTask = a
          THEN /\ prepared' = TRUE
               /\ jobPhase' = "uploading"
               /\ jobProgress' = 0
               /\ jobProgressOwner' = 0
               /\ attemptState' = [attemptState EXCEPT ![a] = "uploading"]
          ELSE /\ attemptState' = [attemptState EXCEPT ![a] = "settled"]
               /\ UNCHANGED <<prepared, jobPhase, jobProgress, jobProgressOwner>>
    /\ UNCHANGED <<jobPresent, canRetry, contextPresent, nextAttempt,
                   activeAttempt, activeTask, queuedProgress>>

(* FileUploadTransport.upload KVO progress observer dispatches an asynchronous
   Task { @MainActor in ... } carrying attempt a's progress fraction. *)
EmitProgress(a, v) ==
    /\ a \in Attempts
    /\ v \in ProgressValues
    /\ attemptState[a] = "uploading"
    /\ queuedProgress' = queuedProgress \cup {[attempt |-> a, value |-> v]}
    /\ UNCHANGED <<jobPresent, jobPhase, jobProgress, jobProgressOwner, canRetry,
                   contextPresent, prepared, nextAttempt, activeAttempt, activeTask,
                   attemptState>>

(* Queued @MainActor progress Task executes.
   - Pre-fix (FenceProgressByAttempt = FALSE, GuardPhaseOnly = FALSE):
     unconditionally sets phase = .uploading and progress whenever jobPresent.
   - Phase-only guard (FenceProgressByAttempt = FALSE, GuardPhaseOnly = TRUE):
     checks jobPhase = "uploading" but ignores attempt ownership, allowing
     attempt 1's late progress to overwrite attempt 2 after retry.
   - Fixed (FenceProgressByAttempt = TRUE):
     requires ownsAttempt (contextPresent /\ activeAttempt = msg.attempt /\
     activeTask = msg.attempt) and jobPhase = "uploading". *)
DeliverProgress(msg) ==
    /\ msg \in queuedProgress
    /\ queuedProgress' = queuedProgress \ {msg}
    /\ IF FenceProgressByAttempt
          THEN IF jobPresent /\ contextPresent /\ activeAttempt = msg.attempt
                  /\ activeTask = msg.attempt /\ jobPhase = "uploading"
                  THEN /\ jobProgress' = msg.value
                       /\ jobProgressOwner' = msg.attempt
                       /\ UNCHANGED jobPhase
                  ELSE UNCHANGED <<jobPhase, jobProgress, jobProgressOwner>>
          ELSE IF GuardPhaseOnly
                  THEN IF jobPresent /\ jobPhase = "uploading"
                          THEN /\ jobProgress' = msg.value
                               /\ jobProgressOwner' = msg.attempt
                               /\ UNCHANGED jobPhase
                          ELSE UNCHANGED <<jobPhase, jobProgress, jobProgressOwner>>
                  ELSE IF jobPresent
                          THEN /\ jobPhase' = "uploading"
                               /\ jobProgress' = msg.value
                               /\ jobProgressOwner' = msg.attempt
                          ELSE UNCHANGED <<jobPhase, jobProgress, jobProgressOwner>>
    /\ UNCHANGED <<jobPresent, canRetry, contextPresent, prepared,
                   nextAttempt, activeAttempt, activeTask, attemptState>>

(* Non-cancellation error in FileUploadStore.perform(id:attemptID:).
   Removes tasks[id], clears activeAttempt (when fenced), and marks job .failed. *)
FailUpload(a) ==
    /\ a \in Attempts
    /\ attemptState[a] = "uploading"
    /\ attemptState' = [attemptState EXCEPT ![a] = "settled"]
    /\ IF contextPresent /\ (~FenceProgressByAttempt \/ (activeAttempt = a /\ activeTask = a))
          THEN /\ activeTask' = 0
               /\ activeAttempt' = IF FenceProgressByAttempt THEN 0 ELSE activeAttempt
               /\ jobPhase' = "failed"
               /\ canRetry' = TRUE
          ELSE UNCHANGED <<activeTask, activeAttempt, jobPhase, canRetry>>
    /\ UNCHANGED <<jobPresent, jobProgress, jobProgressOwner, contextPresent,
                   prepared, nextAttempt, queuedProgress>>

(* Upload succeeds in FileUploadStore.perform(id:attemptID:). *)
CompleteUpload(a) ==
    /\ a \in Attempts
    /\ attemptState[a] = "uploading"
    /\ attemptState' = [attemptState EXCEPT ![a] = "settled"]
    /\ IF contextPresent /\ activeAttempt = a /\ activeTask = a
          THEN /\ jobPresent' = FALSE
               /\ jobPhase' = "none"
               /\ jobProgress' = 0
               /\ jobProgressOwner' = 0
               /\ canRetry' = FALSE
               /\ contextPresent' = FALSE
               /\ activeAttempt' = 0
               /\ activeTask' = 0
          ELSE UNCHANGED <<jobPresent, jobPhase, jobProgress, jobProgressOwner,
                           canRetry, contextPresent, activeAttempt, activeTask>>
    /\ UNCHANGED <<prepared, nextAttempt, queuedProgress>>

(* FileUploadStore.retry(id:) starts a new attempt only when phase == .failed. *)
RetryJob ==
    /\ contextPresent
    /\ jobPresent
    /\ jobPhase = "failed"
    /\ nextAttempt < MaxAttempts
    /\ LET nextA == nextAttempt + 1
           nextPhase == IF prepared THEN "uploading" ELSE "preparing"
       IN /\ nextAttempt' = nextA
          /\ activeAttempt' = nextA
          /\ activeTask' = nextA
          /\ jobPhase' = nextPhase
          /\ jobProgress' = 0
          /\ jobProgressOwner' = 0
          /\ canRetry' = FALSE
          /\ attemptState' = [attemptState EXCEPT ![nextA] = nextPhase]
    /\ UNCHANGED <<jobPresent, contextPresent, prepared, queuedProgress>>

(* FileUploadStore.cancel(id:) / cancelAll(). *)
CancelJob ==
    /\ jobPresent
    /\ jobPresent' = FALSE
    /\ jobPhase' = "none"
    /\ jobProgress' = 0
    /\ jobProgressOwner' = 0
    /\ canRetry' = FALSE
    /\ contextPresent' = FALSE
    /\ activeAttempt' = 0
    /\ activeTask' = 0
    /\ UNCHANGED <<prepared, nextAttempt, attemptState, queuedProgress>>

Next ==
    \/ StartJob
    \/ \E a \in Attempts : FinishPrepare(a)
    \/ \E a \in Attempts, v \in ProgressValues : EmitProgress(a, v)
    \/ \E msg \in queuedProgress : DeliverProgress(msg)
    \/ \E a \in Attempts : FailUpload(a)
    \/ \E a \in Attempts : CompleteUpload(a)
    \/ RetryJob
    \/ CancelJob

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ jobPresent \in BOOLEAN
    /\ jobPhase \in Phases
    /\ jobProgress \in {0} \cup ProgressValues
    /\ jobProgressOwner \in 0..MaxAttempts
    /\ canRetry \in BOOLEAN
    /\ contextPresent \in BOOLEAN
    /\ prepared \in BOOLEAN
    /\ nextAttempt \in 0..MaxAttempts
    /\ activeAttempt \in 0..MaxAttempts
    /\ activeTask \in 0..MaxAttempts
    /\ attemptState \in [Attempts -> AttemptStates]
    /\ queuedProgress \subseteq ProgressMessages

(* A job displayed as .uploading always owns an active upload Task. *)
UploadingRequiresActiveTask ==
    jobPhase = "uploading" => (activeTask # 0 /\ attemptState[activeTask] = "uploading")

(* Progress displayed for an active upload always came from the current attempt. *)
UploadingProgressMatchesActiveAttempt ==
    (jobPhase = "uploading" /\ jobProgress > 0) => jobProgressOwner = activeTask

(* No phase exists when the job has been removed. *)
AbsentJobHasNoPhase ==
    ~jobPresent => (jobPhase = "none" /\ activeTask = 0)

=============================================================================
