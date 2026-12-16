-------------------------- MODULE AgyAccountMetadata ------------------------
EXTENDS Naturals

CONSTANTS Gate, MaxGeneration

VARIABLES generation, validFrom, suspended, request, requestGeneration,
          cachedPlanGeneration, replyPublished
vars == <<generation, validFrom, suspended, request, requestGeneration,
          cachedPlanGeneration, replyPublished>>

\* One session/new has a tracked ACP client. Account retirement can leave its
\* response pending while a manual recheck clears the shared quota cache.
Init ==
    /\ generation = 1
    /\ validFrom = 1
    /\ suspended = FALSE
    /\ request = "none"
    /\ requestGeneration = 0
    /\ cachedPlanGeneration = 0
    /\ replyPublished = FALSE

Align ==
    /\ generation < MaxGeneration
    /\ generation' = generation + 1
    /\ UNCHANGED <<validFrom, suspended, request, requestGeneration,
                   cachedPlanGeneration, replyPublished>>

Suspend ==
    /\ ~suspended
    /\ suspended' = TRUE
    /\ UNCHANGED <<generation, validFrom, request, requestGeneration,
                   cachedPlanGeneration, replyPublished>>

Recover ==
    /\ suspended
    /\ generation < MaxGeneration
    /\ generation' = generation + 1
    /\ validFrom' = generation + 1
    /\ suspended' = FALSE
    /\ cachedPlanGeneration' = 0
    /\ UNCHANGED <<request, requestGeneration, replyPublished>>

SendNewSession ==
    /\ request = "none"
    /\ ~suspended
    /\ request' = "pending"
    /\ requestGeneration' = generation
    /\ UNCHANGED <<generation, validFrom, suspended, cachedPlanGeneration, replyPublished>>

ReplyEligibility ==
    IF requestGeneration < validFrom THEN "retired"
    ELSE IF suspended THEN "suspended"
    ELSE "eligible"

PublishReply ==
    CASE Gate = "none" -> TRUE
      [] Gate = "equal" -> ~suspended /\ requestGeneration = generation
      [] Gate = "valid floor" -> ReplyEligibility = "eligible"

ReceiveNewSession ==
    /\ request = "pending"
    /\ request' = ReplyEligibility
    /\ replyPublished' = PublishReply
    /\ cachedPlanGeneration' = IF PublishReply THEN requestGeneration ELSE cachedPlanGeneration
    /\ UNCHANGED <<generation, validFrom, suspended, requestGeneration>>

Next ==
    \/ Align
    \/ Suspend
    \/ Recover
    \/ SendNewSession
    \/ ReceiveNewSession

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(ReceiveNewSession)

TypeOK ==
    /\ generation \in 1..MaxGeneration
    /\ validFrom \in 1..generation
    /\ suspended \in BOOLEAN
    /\ request \in {"none", "pending", "retired", "suspended", "eligible"}
    /\ requestGeneration \in 0..generation
    /\ cachedPlanGeneration \in 0..generation
    /\ replyPublished \in BOOLEAN

QuotaPlanFromValidGeneration ==
    cachedPlanGeneration = 0 \/ cachedPlanGeneration >= validFrom

SuspendedReplyDoesNotPublish ==
    request = "suspended" => ~replyPublished

EligibleReplyPublishes ==
    request = "eligible" => replyPublished

NewSessionReplySettles ==
    (request = "pending") ~> (request \in {"retired", "suspended", "eligible"})

=============================================================================
