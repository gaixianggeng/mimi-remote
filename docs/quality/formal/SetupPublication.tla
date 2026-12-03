-------------------------- MODULE SetupPublication ---------------------------
CONSTANT Fresh
ASSUME Fresh \in BOOLEAN

Before == IF Fresh THEN "absent" ELSE "prior"

VARIABLES phase, journal, companion, config, identity, sync
vars == <<phase, journal, companion, config, identity, sync>>

(* journal/companion distinguish names visible to the running system and
   names synchronized before another name can be published. *)
FileStates == {"absent", "visible", "durable"}

Init ==
    /\ phase = "planned"
    /\ journal = "absent"
    /\ companion = "absent"
    /\ config = Before
    /\ identity = FALSE
    /\ sync = FALSE

PublishJournal ==
    /\ phase = "planned"
    /\ journal = "absent"
    /\ phase' = "committing"
    /\ journal' = "visible"
    /\ UNCHANGED <<companion, config, identity, sync>>

SyncJournal ==
    /\ phase = "committing"
    /\ journal = "visible"
    /\ journal' = "durable"
    /\ UNCHANGED <<phase, companion, config, identity, sync>>

PublishCompanion ==
    /\ phase = "committing"
    /\ journal = "durable"
    /\ companion = "absent"
    /\ companion' = "visible"
    /\ UNCHANGED <<phase, journal, config, identity, sync>>

SyncCompanion ==
    /\ phase = "committing"
    /\ companion = "visible"
    /\ companion' = "durable"
    /\ UNCHANGED <<phase, journal, config, identity, sync>>

PublishConfig ==
    /\ phase = "committing"
    /\ config = Before
    /\ companion = "durable"
    /\ config' = "new"
    /\ UNCHANGED <<phase, journal, companion, identity, sync>>

SyncConfig ==
    /\ phase = "committing"
    /\ config = "new"
    /\ ~sync
    /\ sync' = TRUE
    /\ UNCHANGED <<phase, journal, companion, config, identity>>

IndeterminatePublish ==
    /\ phase = "committing"
    /\ config = "new"
    /\ ~sync
    /\ phase' = "manual"
    /\ UNCHANGED <<journal, companion, config, identity, sync>>

Crash ==
    /\ phase = "committing"
    /\ phase' = "recovering"
    /\ journal' \in IF journal = "visible" THEN {"absent", "visible"} ELSE {journal}
    /\ companion' \in IF companion = "visible" THEN {"absent", "visible"} ELSE {companion}
    /\ config' \in IF sync THEN {config} ELSE {Before, config}
    /\ UNCHANGED <<identity, sync>>

SaveFreshIdentity ==
    /\ phase = "recovering"
    /\ journal # "absent"
    /\ Fresh
    /\ config = Before
    /\ ~identity
    /\ identity' = TRUE
    /\ UNCHANGED <<phase, journal, companion, config, sync>>

Cleanup ==
    /\ ((phase = "committing" /\ sync) \/ phase = "recovering")
    /\ ((Fresh /\ config = Before /\ journal # "absent") => identity)
    /\ phase' = "done"
    /\ journal' = "absent"
    /\ companion' = IF config = "new" THEN companion ELSE "absent"
    /\ UNCHANGED <<config, identity, sync>>

Next ==
    \/ PublishJournal
    \/ SyncJournal
    \/ PublishCompanion
    \/ SyncCompanion
    \/ PublishConfig
    \/ SyncConfig
    \/ IndeterminatePublish
    \/ Crash
    \/ SaveFreshIdentity
    \/ Cleanup

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ phase \in {"planned", "committing", "recovering", "done", "manual"}
    /\ journal \in FileStates
    /\ companion \in FileStates
    /\ config \in {Before, "new"}
    /\ identity \in BOOLEAN
    /\ sync \in BOOLEAN

PublishedConfigHasCompanion == config = "new" => companion = "durable"
IndeterminateConfigRetainsJournal == phase = "manual" => journal = "durable"
=============================================================================
