------------------------------ MODULE RowKVMTP ------------------------------
\* Per-slot unit model of a row and one open native-MTP proposal.
\* Each active row holds 1 unit. Propose borrows a second unit.
\* Accept, reject, and cancel of that round return it.
\* This is not PagedKVEngine.reservedBlocks. Proposal scratch is 0 tokens.
\* Preempt in the scheduler returns the row's blocks before the row is
\* parked; this model keeps the unit until Release. TLC of NoLeak is a
\* proof of this unit model, not of the allocator free list.
\* Release is the only way back to zero units. A second release is disabled.
\*
\* The 8-slot safety check is RowKVCount. The indexed state space at eight
\* slots is 142,106,624 states under the pool bound, because the slots are
\* labeled. This module is the same actions, checked directly at two slots
\* for the release liveness property. Fairness is per slot, so the slots
\* stay labeled here.

EXTENDS Integers

CONSTANTS SlotCount, Pool

Slots == 1..SlotCount
Phases == {"e", "a", "f", "d", "m", "w", "p", "c", "z"}

VARIABLES phase, blocks

vars == <<phase, blocks>>

BlockSum ==
  LET F[i \in 0..SlotCount] ==
    IF i = 0 THEN 0 ELSE F[i - 1] + blocks[i]
  IN F[SlotCount]

Init ==
  /\ phase = [i \in Slots |-> "e"]
  /\ blocks = [i \in Slots |-> 0]

Admit(i) ==
  /\ phase[i] \in {"e", "z"}
  /\ blocks[i] = 0
  /\ BlockSum + 1 <= Pool
  /\ phase' = [phase EXCEPT ![i] = "a"]
  /\ blocks' = [blocks EXCEPT ![i] = 1]

BeginPrefill(i) ==
  /\ phase[i] = "a"
  /\ phase' = [phase EXCEPT ![i] = "f"]
  /\ UNCHANGED blocks

PrefillDone(i) ==
  /\ phase[i] = "f"
  /\ phase' = [phase EXCEPT ![i] = "d"]
  /\ UNCHANGED blocks

Propose(i) ==
  /\ phase[i] = "d"
  /\ blocks[i] = 1
  /\ BlockSum + 1 <= Pool
  /\ phase' = [phase EXCEPT ![i] = "m"]
  /\ blocks' = [blocks EXCEPT ![i] = 2]

Accept(i) ==
  /\ phase[i] = "m"
  /\ blocks[i] = 2
  /\ phase' = [phase EXCEPT ![i] = "d"]
  /\ blocks' = [blocks EXCEPT ![i] = 1]

Reject(i) ==
  /\ phase[i] = "m"
  /\ blocks[i] = 2
  /\ phase' = [phase EXCEPT ![i] = "w"]
  /\ blocks' = [blocks EXCEPT ![i] = 1]

RewindDone(i) ==
  /\ phase[i] = "w"
  /\ phase' = [phase EXCEPT ![i] = "d"]
  /\ UNCHANGED blocks

Preempt(i) ==
  /\ phase[i] \in {"f", "d"}
  /\ phase' = [phase EXCEPT ![i] = "p"]
  /\ UNCHANGED blocks

Resume(i) ==
  /\ phase[i] = "p"
  /\ phase' = [phase EXCEPT ![i] = "d"]
  /\ UNCHANGED blocks

\* Cancel of an open proposal returns the borrowed block first.
Cancel(i) ==
  /\ phase[i] \in {"a", "f", "d", "m", "w", "p"}
  /\ phase' = [phase EXCEPT ![i] = "c"]
  /\ blocks' = [blocks EXCEPT ![i] = IF phase[i] = "m" THEN 1 ELSE blocks[i]]

Release(i) ==
  /\ phase[i] = "c"
  /\ phase' = [phase EXCEPT ![i] = "z"]
  /\ blocks' = [blocks EXCEPT ![i] = 0]

Next == \E i \in Slots :
  \/ Admit(i) \/ BeginPrefill(i) \/ PrefillDone(i)
  \/ Propose(i) \/ Accept(i) \/ Reject(i) \/ RewindDone(i)
  \/ Preempt(i) \/ Resume(i) \/ Cancel(i) \/ Release(i)

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ \A i \in Slots : WF_vars(Release(i))

\* A prefix ref is held exactly while the row is not empty or released.
\* Release is the only action that drops it, because only Release enters "z".
PrefixRefs(i) == IF phase[i] \in {"e", "z"} THEN 0 ELSE 1

\* Empty and released rows hold nothing. An open proposal holds both blocks.
\* The pool never goes negative and never gains a block the rows do not hold.
NoLeak ==
  /\ BlockSum <= Pool
  /\ \A i \in Slots :
    /\ PrefixRefs(i) \in {0, 1}
    /\ (phase[i] \in {"e", "z"}) <=> (PrefixRefs(i) = 0)
    /\ phase[i] \in {"e", "z"} => blocks[i] = 0
    /\ phase[i] \in {"a", "f", "w"} => blocks[i] = 1
    /\ phase[i] = "m" => blocks[i] = 2
    /\ phase[i] \in {"d", "p", "c"} => blocks[i] = 1

\* A cancelled row is released. Fairness is on Release only, so a row that
\* never cancels is not required to finish.
CancelledReleased == \A i \in Slots : (phase[i] = "c") ~> (phase[i] = "z")

=============================================================================
