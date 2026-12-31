------------------------- MODULE BrokerSubscription -------------------------
CONSTANTS Threads, WakeOnResolution, RevalidateRelease
ASSUME /\ Threads # {}
       /\ WakeOnResolution \in BOOLEAN
       /\ RevalidateRelease \in BOOLEAN

HoldKinds == {"approval", "turn"}
PageStates == {"open", "out", "waiting"}

VARIABLES page, holds, subscribed, deferred, candidates, releases,
          scheduled, stopped, releasedWithWork
vars == <<page, holds, subscribed, deferred, candidates, releases,
          scheduled, stopped, releasedWithWork>>

Init ==
    /\ page = [t \in Threads |-> "open"]
    /\ holds = [t \in Threads |-> {}]
    /\ subscribed = Threads
    /\ deferred = {}
    /\ candidates = {}
    /\ releases = {}
    /\ scheduled = FALSE
    /\ stopped = FALSE
    /\ releasedWithWork = FALSE

StartHold(t, k) ==
    /\ ~stopped /\ t \in subscribed /\ k \notin holds[t]
    /\ holds' = [holds EXCEPT ![t] = @ \cup {k}]
    /\ UNCHANGED <<page, subscribed, deferred, candidates, releases,
                   scheduled, stopped, releasedWithWork>>

FinishHold(t, k) ==
    /\ ~stopped /\ k \in holds[t]
    /\ holds' = [holds EXCEPT ![t] = @ \ {k}]
    /\ scheduled' = (scheduled \/ k = "turn" \/ WakeOnResolution)
    /\ UNCHANGED <<page, subscribed, deferred, candidates, releases,
                   stopped, releasedWithWork>>

LeavePage(t) ==
    /\ ~stopped /\ candidates = {} /\ page[t] = "open"
    /\ page' = [page EXCEPT ![t] = "out"]
    /\ IF holds[t] = {}
          THEN /\ subscribed' = subscribed \ {t}
               /\ UNCHANGED deferred
          ELSE /\ deferred' = deferred \cup {t}
               /\ UNCHANGED subscribed
    /\ UNCHANGED <<holds, candidates, releases, scheduled, stopped, releasedWithWork>>

Resume(t) ==
    /\ ~stopped /\ candidates = {} /\ page[t] = "out"
    /\ page' = [page EXCEPT ![t] = IF t \in releases THEN "waiting" ELSE "open"]
    /\ deferred' = deferred \ {t}
    /\ subscribed' = IF t \in releases THEN subscribed ELSE subscribed \cup {t}
    /\ UNCHANGED <<holds, candidates, releases, scheduled, stopped, releasedWithWork>>

Scan ==
    /\ ~stopped /\ scheduled /\ candidates = {}
    /\ candidates' = {t \in deferred : holds[t] = {}}
    /\ scheduled' = FALSE
    /\ UNCHANGED <<page, holds, subscribed, deferred, releases, stopped, releasedWithWork>>

ProcessCandidate(t) ==
    /\ ~stopped /\ t \in candidates
    /\ candidates' = candidates \ {t}
    /\ IF ~RevalidateRelease \/ holds[t] = {}
          THEN /\ deferred' = deferred \ {t}
               /\ releases' = releases \cup {t}
               /\ releasedWithWork' = (releasedWithWork \/ holds[t] # {})
          ELSE UNCHANGED <<deferred, releases, releasedWithWork>>
    /\ UNCHANGED <<page, holds, subscribed, scheduled, stopped>>

AcknowledgeRelease(t) ==
    /\ ~stopped /\ t \in releases
    /\ releases' = releases \ {t}
    /\ IF page[t] = "waiting"
          THEN /\ page' = [page EXCEPT ![t] = "open"]
               /\ UNCHANGED subscribed
          ELSE /\ subscribed' = subscribed \ {t}
               /\ UNCHANGED page
    /\ UNCHANGED <<holds, deferred, candidates, scheduled, stopped, releasedWithWork>>

Stop ==
    /\ ~stopped
    /\ stopped' = TRUE
    /\ page' = [t \in Threads |-> "out"]
    /\ holds' = [t \in Threads |-> {}]
    /\ subscribed' = {}
    /\ deferred' = {}
    /\ candidates' = {}
    /\ releases' = {}
    /\ scheduled' = FALSE
    /\ UNCHANGED releasedWithWork

Next ==
    \/ Scan
    \/ Stop
    \/ \E t \in Threads :
         \/ LeavePage(t) \/ Resume(t) \/ ProcessCandidate(t) \/ AcknowledgeRelease(t)
         \/ \E k \in HoldKinds : StartHold(t, k) \/ FinishHold(t, k)

Spec == Init /\ [][Next]_vars

FairSpec ==
    /\ Spec
    /\ WF_vars(Scan)
    /\ \A t \in Threads : WF_vars(ProcessCandidate(t)) /\ WF_vars(AcknowledgeRelease(t))

TypeOK ==
    /\ page \in [Threads -> PageStates]
    /\ holds \in [Threads -> SUBSET HoldKinds]
    /\ subscribed \subseteq Threads
    /\ deferred \subseteq Threads
    /\ candidates \subseteq Threads
    /\ releases \subseteq Threads
    /\ scheduled \in BOOLEAN
    /\ stopped \in BOOLEAN
    /\ releasedWithWork \in BOOLEAN

IdleDeferred(t) == t \in deferred /\ holds[t] = {}
NoForgottenRelease == \A t \in Threads : IdleDeferred(t) => scheduled \/ t \in candidates
NoReleaseWithNewWork == ~releasedWithWork
ResumeWaitsForAcknowledgement ==
    \A t \in Threads : (page[t] = "waiting" => t \in releases) /\
                       (page[t] = "open" => t \notin releases)
DeferredEventuallyProgresses == \A t \in Threads : []<>(~IdleDeferred(t))
=============================================================================
