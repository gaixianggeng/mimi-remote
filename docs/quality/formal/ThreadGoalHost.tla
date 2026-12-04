------------------------------ MODULE ThreadGoalHost ------------------------------
EXTENDS Naturals

CONSTANTS RequestSlots, MaxHostGeneration, MaxSameHostResets, CheckHostScope, TrackOperations,
          RecommitRetires
VARIABLES host, generation, resetRevision, selected, pending, registered, goalView, feedback, busy,
          retiredFinishClearedBusy

vars == <<host, generation, resetRevision, selected, pending, registered, goalView,
          feedback, busy, retiredFinishClearedBusy>>

Hosts == {"A", "B"}
Threads == {"thread-1", "thread-2"}
Commands == {"refresh", "set", "clear"}
GoalValues == {"absent", "active", "complete"}

Scope(profile, revision) == [profile |-> profile, generation |-> revision]
Epoch(scope, reset) == [scope |-> scope, reset |-> reset]
CurrentScope == Scope(host, generation)
CurrentEpoch == Epoch(CurrentScope, resetRevision)
Scopes == [profile : Hosts, generation : 0..MaxHostGeneration]
Epochs == [scope : Scopes, reset : 0..MaxSameHostResets]
NoFeedback == Epoch(Scope("none", 0), 0)

GoalValue(origin, value) == [origin |-> origin, value |-> value]
Request(origin, thread, command) == [origin |-> origin, thread |-> thread, command |-> command]
NoRequest == Request(NoFeedback, "none", "none")

Init ==
    /\ host = "A"
    /\ generation = 0
    /\ resetRevision = 0
    /\ selected = "thread-1"
    /\ pending = [id \in RequestSlots |-> NoRequest]
    /\ registered = {}
    /\ goalView = [thread \in Threads |-> GoalValue(CurrentEpoch, "absent")]
    /\ feedback = NoFeedback
    /\ busy = FALSE
    /\ retiredFinishClearedBusy = FALSE

Select(thread) ==
    /\ selected' = thread
    /\ UNCHANGED <<host, generation, resetRevision, pending, registered,
                   goalView, feedback, busy, retiredFinishClearedBusy>>

RetireView(nextEpoch) ==
    /\ registered' = {}
    /\ goalView' = [thread \in Threads |-> GoalValue(nextEpoch, "absent")]
    /\ feedback' = NoFeedback
    /\ busy' = FALSE
    /\ UNCHANGED <<selected, pending, retiredFinishClearedBusy>>

SwitchHost ==
    /\ generation < MaxHostGeneration
    /\ host' = IF host = "A" THEN "B" ELSE "A"
    /\ generation' = generation + 1
    /\ resetRevision' = 0
    /\ RetireView(Epoch(Scope(host', generation'), resetRevision'))

\* Reconfirming identical settings changes HostScope without taking clearConnectionData().
RecommitSameHost ==
    /\ generation < MaxHostGeneration
    /\ generation' = generation + 1
    /\ resetRevision' = 0
    /\ LET nextEpoch == Epoch(Scope(host, generation'), resetRevision')
       IN goalView' = [thread \in Threads |-> GoalValue(nextEpoch, goalView[thread].value)]
    /\ feedback' = NoFeedback
    /\ registered' = IF RecommitRetires THEN {} ELSE registered
    /\ busy' = IF RecommitRetires THEN FALSE ELSE busy
    /\ UNCHANGED <<host, selected, pending, retiredFinishClearedBusy>>

ResetView ==
    /\ resetRevision < MaxSameHostResets
    /\ resetRevision' = resetRevision + 1
    /\ RetireView(Epoch(CurrentScope, resetRevision'))
    /\ UNCHANGED <<host, generation>>

Begin(id, command, thread) ==
    /\ pending[id] = NoRequest
    \* Refresh and clear address the selection. A queued set can target another thread.
    /\ command = "set" \/ thread = selected
    /\ pending' = [pending EXCEPT ![id] = Request(CurrentEpoch, thread, command)]
    /\ registered' = registered \cup {id}
    /\ feedback' = NoFeedback
    /\ busy' = TRUE
    /\ UNCHANGED <<host, generation, resetRevision, selected, goalView, retiredFinishClearedBusy>>

Outcomes(command) ==
    CASE command = "refresh" -> GoalValues \cup {"error"}
      [] command = "set" -> {"active", "complete", "error"}
      [] OTHER -> {"absent", "error"}

Finish(id) ==
    /\ pending[id] /= NoRequest
    /\ LET request == pending[id]
           sameScope == request.origin.scope = CurrentScope
           allowed == IF TrackOperations
                      THEN sameScope /\ id \in registered
                      ELSE sameScope \/ (~CheckHostScope /\ request.command /= "set")
       IN \E result \in Outcomes(request.command) :
           /\ pending' = [pending EXCEPT ![id] = NoRequest]
           /\ registered' = IF TrackOperations /\ (~allowed)
                            THEN registered ELSE registered \ {id}
           /\ goalView' =
                IF allowed /\ result /= "error"
                THEN [goalView EXCEPT ![request.thread] = GoalValue(request.origin, result)]
                ELSE goalView
           /\ feedback' =
                IF allowed /\ (result = "error" \/ request.command /= "refresh")
                THEN request.origin
                ELSE feedback
           /\ busy' = IF allowed THEN TrackOperations /\ registered' /= {} ELSE busy
           /\ retiredFinishClearedBusy' =
                (retiredFinishClearedBusy \/ (request.origin /= CurrentEpoch /\ busy /\ ~busy'))
    /\ UNCHANGED <<host, generation, resetRevision, selected>>

Next ==
    \/ SwitchHost
    \/ RecommitSameHost
    \/ ResetView
    \/ \E thread \in Threads : Select(thread)
    \/ \E id \in RequestSlots :
        \/ Finish(id)
        \/ \E command \in Commands, thread \in Threads : Begin(id, command, thread)

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ \A id \in RequestSlots : WF_vars(Finish(id))

TypeOK ==
    /\ host \in Hosts
    /\ generation \in 0..MaxHostGeneration
    /\ resetRevision \in 0..MaxSameHostResets
    /\ selected \in Threads
    /\ pending \in [RequestSlots -> {Request(a, t, c) : a \in Epochs, t \in Threads, c \in Commands}
                                    \cup {NoRequest}]
    /\ registered \subseteq RequestSlots
    /\ goalView \in [Threads -> [origin : Epochs, value : GoalValues]]
    /\ feedback \in Epochs \cup {NoFeedback}
    /\ busy \in BOOLEAN
    /\ retiredFinishClearedBusy \in BOOLEAN

RegistryMatchesCurrentOperations ==
    registered = {id \in RequestSlots : pending[id] /= NoRequest /\ pending[id].origin = CurrentEpoch}
NoForeignGoal == \A thread \in Threads : goalView[thread].origin.scope = CurrentScope
NoRetiredGoal == \A thread \in Threads : goalView[thread].origin = CurrentEpoch
NoRetiredFeedback == feedback = NoFeedback \/ feedback = CurrentEpoch
NoRetiredBusyClear == ~retiredFinishClearedBusy
BusyTracksCurrentWork == busy = (registered /= {})
EventuallySettles == \A id \in RequestSlots : (pending[id] /= NoRequest) ~> (pending[id] = NoRequest)
====================================================================================
