------------------------ MODULE TailcatForwarder ------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Sockets, MaxGeneration
ASSUME /\ Sockets # {}
       /\ MaxGeneration \in Nat \ {0}

VARIABLES phase, generation, engine, published, connections, attempts
vars == <<phase, generation, engine, published, connections, attempts>>

NoEngine == 0
Stages == {"new", "dialing", "forwarding", "finished"}

Init ==
    /\ phase = "ready"
    /\ generation = 1
    /\ engine = generation
    /\ published = generation
    /\ connections = [s \in Sockets |-> [stage |-> "new", lease |-> NoEngine]]
    /\ attempts = [s \in Sockets |-> 0]

BeginDial(s) ==
    /\ phase = "ready"
    /\ connections[s].stage \in {"new", "dialing"}
    /\ connections[s].lease = NoEngine
    /\ connections' = [connections EXCEPT ![s] = [stage |-> "dialing", lease |-> published]]
    /\ UNCHANGED <<phase, generation, engine, published, attempts>>

DialReturns(s) ==
    /\ phase \in {"ready", "retiring", "building", "cooldown"}
    /\ connections[s].stage = "dialing"
    /\ connections[s].lease # NoEngine
    /\ IF published = connections[s].lease
          THEN /\ connections' = [connections EXCEPT ![s].stage = "forwarding"]
               /\ attempts' = [attempts EXCEPT ![s] = @ + 1]
          ELSE /\ connections' = [connections EXCEPT ![s].lease = NoEngine]
               /\ UNCHANGED attempts
    /\ UNCHANGED <<phase, generation, engine, published>>

SocketFinishes(s) ==
    /\ connections[s].stage \in {"dialing", "forwarding"}
    /\ connections' = [connections EXCEPT ![s] = [stage |-> "finished", lease |-> NoEngine]]
    /\ UNCHANGED <<phase, generation, engine, published, attempts>>

StartRecovery(failed) ==
    /\ phase = "ready"
    /\ failed = published
    /\ phase' = "retiring"
    /\ published' = NoEngine
    /\ connections' = [s \in Sockets |->
          IF connections[s].stage = "forwarding"
          THEN [stage |-> "finished", lease |-> NoEngine]
          ELSE connections[s]]
    /\ UNCHANGED <<generation, engine, attempts>>

RetireEngine ==
    /\ phase = "retiring"
    /\ phase' = "cooldown"
    /\ engine' = NoEngine
    /\ UNCHANGED <<generation, published, connections, attempts>>

BeginRebuild ==
    /\ phase = "cooldown"
    /\ generation < MaxGeneration
    /\ phase' = "building"
    /\ generation' = generation + 1
    /\ engine' = generation'
    /\ UNCHANGED <<published, connections, attempts>>

RebuildReturns(ok) ==
    /\ phase = "building"
    /\ phase' = IF ok THEN "ready" ELSE "cooldown"
    /\ published' = IF ok THEN engine ELSE NoEngine
    /\ engine' = IF ok THEN engine ELSE NoEngine
    /\ UNCHANGED <<generation, connections, attempts>>

Stop ==
    /\ phase \in {"ready", "retiring", "building", "cooldown"}
    /\ phase' = "stopping"
    /\ published' = NoEngine
    /\ connections' = [s \in Sockets |-> [stage |-> "finished", lease |-> NoEngine]]
    /\ UNCHANGED <<generation, engine, attempts>>

FinishClose ==
    /\ phase = "stopping"
    /\ phase' = "closed"
    /\ engine' = NoEngine
    /\ UNCHANGED <<generation, published, connections, attempts>>

Next ==
    \/ \E s \in Sockets : BeginDial(s) \/ DialReturns(s) \/ SocketFinishes(s)
    \/ \E g \in 1..MaxGeneration : StartRecovery(g)
    \/ RetireEngine
    \/ BeginRebuild
    \/ \E ok \in BOOLEAN : RebuildReturns(ok)
    \/ Stop
    \/ FinishClose

Spec == Init /\ [][Next]_vars /\ WF_vars(FinishClose)

TypeOK ==
    /\ phase \in {"ready", "retiring", "building", "cooldown", "stopping", "closed"}
    /\ generation \in 1..MaxGeneration
    /\ engine \in 0..MaxGeneration
    /\ published \in 0..MaxGeneration
    /\ connections \in [Sockets -> [stage : Stages, lease : 0..MaxGeneration]]
    /\ attempts \in [Sockets -> Nat]

EnginePublication ==
    IF phase = "ready" THEN engine = generation /\ published = engine
                       ELSE published = NoEngine

OnlyCurrentEngineForwards ==
    \A s \in Sockets : connections[s].stage = "forwarding" =>
        phase = "ready" /\ connections[s].lease = published

NoByteReplay ==
    \A s \in Sockets : attempts[s] <= 1

DrainBeforeClose ==
    phase = "closed" => engine = NoEngine /\
        \A s \in Sockets : connections[s].stage = "finished"

CloseCompletes ==
    (phase = "stopping") ~> (phase = "closed")

=============================================================================
