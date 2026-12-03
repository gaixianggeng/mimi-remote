------------------------ MODULE HarnessTurnAttribution ------------------------
CONSTANT Legacy
ASSUME Legacy \in BOOLEAN

VARIABLES turn, armed, misattributed, sentMimi
vars == <<turn, armed, misattributed, sentMimi>>

Init ==
    /\ turn = "idle"
    /\ armed = FALSE
    /\ misattributed = FALSE
    /\ sentMimi = FALSE

StartMimi ==
    /\ turn = "idle"
    /\ turn' = "mimi"
    /\ armed' = TRUE
    /\ UNCHANGED <<misattributed, sentMimi>>

StartOther ==
    /\ turn = "idle"
    /\ turn' = "other"
    /\ UNCHANGED <<armed, misattributed, sentMimi>>

EndWithoutID ==
    /\ turn # "idle"
    /\ turn' = "idle"
    /\ armed' = (Legacy /\ armed)
    /\ UNCHANGED <<misattributed, sentMimi>>

EndWithID ==
    /\ turn # "idle"
    /\ turn' = "idle"
    /\ armed' = FALSE
    /\ sentMimi' = (sentMimi \/ (armed /\ turn = "mimi"))
    /\ misattributed' = (misattributed \/ (armed /\ turn = "other"))

Next == StartMimi \/ StartOther \/ EndWithoutID \/ EndWithID
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ turn \in {"idle", "mimi", "other"}
    /\ armed \in BOOLEAN
    /\ misattributed \in BOOLEAN
    /\ sentMimi \in BOOLEAN

OnlyMimiTurnsNotify == ~misattributed
=============================================================================
