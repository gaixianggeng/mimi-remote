------------------------- MODULE QueuedCancellationSettlement -------------------------
CONSTANTS GuardStopScope, CommitUIMarkersAfterSave

VARIABLES host, requestedHost, stopPending, stopped, queued, rowRetryable,
          tracking, storageError, foreignMutation

vars == <<host, requestedHost, stopPending, stopped, queued, rowRetryable,
          tracking, storageError, foreignMutation>>

Init ==
    /\ host = "A"
    /\ requestedHost = "none"
    /\ stopPending = FALSE
    /\ stopped = FALSE
    /\ queued = TRUE
    /\ rowRetryable = FALSE
    /\ tracking = TRUE
    /\ storageError = FALSE
    /\ foreignMutation = FALSE

RequestStop ==
    /\ requestedHost = "none"
    /\ requestedHost' = host
    /\ stopPending' = TRUE
    /\ UNCHANGED <<host, stopped, queued, rowRetryable, tracking, storageError, foreignMutation>>

SwitchHost ==
    /\ host = "A"
    /\ host' = "B"
    /\ stopped' = FALSE
    /\ queued' = TRUE
    /\ rowRetryable' = FALSE
    /\ tracking' = TRUE
    /\ storageError' = FALSE
    /\ UNCHANGED <<requestedHost, stopPending, foreignMutation>>

ApplyStopResult(outcome, saved) ==
    /\ stopPending
    /\ LET settled == outcome \in {"confirmed", "staleTarget"}
           apply == settled /\ (~GuardStopScope \/ host = requestedHost)
           clearTracking == apply /\ (saved \/ ~CommitUIMarkersAfterSave)
       IN /\ stopped' = (stopped \/ apply)
          /\ queued' = (queued /\ ~(apply /\ saved))
          /\ rowRetryable' = (rowRetryable \/ clearTracking)
          /\ tracking' = (tracking /\ ~clearTracking)
          /\ storageError' = (storageError \/ (apply /\ ~saved))
          /\ foreignMutation' = (foreignMutation \/ (apply /\ host # requestedHost))
    /\ stopPending' = FALSE
    /\ UNCHANGED <<host, requestedHost>>

Next ==
    \/ RequestStop
    \/ SwitchHost
    \/ \E result \in {"confirmed", "staleTarget", "otherError"}, saved \in BOOLEAN :
         ApplyStopResult(result, saved)

Spec == Init /\ [][Next]_vars

FailedSaveRetainsLocalTracking ==
    storageError => queued /\ tracking /\ ~rowRetryable
OldStopCannotModifyReplacementHost == ~foreignMutation
LocalSaveCannotUndoRemoteStop == storageError => stopped
========================================================================================
