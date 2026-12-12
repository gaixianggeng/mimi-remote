------------------------ MODULE AgyHistorySettlement ------------------------
EXTENDS Naturals, Sequences
CONSTANT UseOrigin

\* Three native turns have identities 1..3. A failed attempt with identity 0
\* takes one public ordinal and shifts the remaining native turns by one.
VARIABLES direction, insertion, anchor, inclusive, phase, page
vars == <<direction, insertion, anchor, inclusive, phase, page>>

Init ==
    /\ direction \in {"asc", "desc"}
    /\ insertion \in 1..4
    /\ anchor \in 1..3
    /\ inclusive \in BOOLEAN
    /\ phase = "issued"
    /\ page = <<>>

Ordinal(i, n) == IF direction = "asc" THEN i ELSE n + 1 - i
Origin(id) == IF id < insertion THEN id ELSE IF id = insertion THEN 0 ELSE id - 1
After == [i \in 1..4 |-> Origin(Ordinal(i, 4))]
Position == Ordinal(anchor, 3)
Matches(i) == IF UseOrigin THEN After[i] = anchor ELSE Ordinal(i, 4) = anchor
Located == IF Matches(Position) THEN Position ELSE CHOOSE i \in 1..4 : Matches(i)

Settle ==
    /\ phase = "issued"
    /\ phase' = "revised"
    /\ UNCHANGED <<direction, insertion, anchor, inclusive, page>>

Resume ==
    /\ phase = "revised"
    /\ phase' = "read"
    /\ page' = SubSeq(After, IF inclusive THEN Located ELSE Located + 1, 4)
    /\ UNCHANGED <<direction, insertion, anchor, inclusive>>

Next == Settle \/ Resume
Spec == Init /\ [][Next]_vars

\* Reference page starts at the original native entry (backwards cursor)
\* or just beyond it (next cursor), irrespective of reused public ordinals.
Original == Ordinal(IF anchor < insertion THEN anchor ELSE anchor + 1, 4)
NoSkippedOrRepeatedEntry ==
    phase = "read" => page = SubSeq(After, IF inclusive THEN Original ELSE Original + 1, 4)
=============================================================================
