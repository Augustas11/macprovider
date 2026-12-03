------------------------------ MODULE RowKVCount -----------------------------
\* Eight-slot safety check for RowKVMTP.
\* Slots are identical, and NoLeak does not name a slot, so a state is the
\* count of slots in each phase and block-count. `used` is updated by the
\* action. It has to stay equal to the blocks those counts imply, and it
\* cannot pass the pool. That is the same invariant as the labeled spec,
\* on all 8 slots, without labeling them.

EXTENDS Integers

CONSTANTS SlotCount, Pool

Kinds == {"e", "z", "a", "f", "w", "d1", "p1", "c1", "m"}

VARIABLES n, used

vars == <<n, used>>

One == n["a"] + n["f"] + n["w"] + n["d1"] + n["p1"] + n["c1"]
Two == n["m"]
Implied == One + 2 * Two
CountSum == n["e"] + n["z"] + One + Two

\* Prefix refs: one per occupied row, none on empty or released.
PrefixRefs == CountSum - n["e"] - n["z"]

Init ==
  /\ n = [k \in Kinds |-> IF k = "e" THEN SlotCount ELSE 0]
  /\ used = 0

Move(src, dst, delta) ==
  /\ src # dst
  /\ n[src] >= 1
  /\ used + delta >= 0
  /\ used + delta <= Pool
  /\ n' = [n EXCEPT ![src] = @ - 1, ![dst] = @ + 1]
  /\ used' = used + delta

\* Admit takes one block. The pool guard is the same as RowKVMTP.
Admit ==
  \/ Move("e", "a", 1)
  \/ Move("z", "a", 1)

BeginPrefill == Move("a", "f", 0)
PrefillDone == Move("f", "d1", 0)
Propose == Move("d1", "m", 1)
\* Accept returns the borrowed block, so the row can propose again.
Accept == Move("m", "d1", -1)
Reject == Move("m", "w", -1)
RewindDone == Move("w", "d1", 0)
Preempt ==
  \/ Move("f", "p1", 0)
  \/ Move("d1", "p1", 0)
Resume ==
  \/ Move("p1", "d1", 0)

\* Cancel of an open proposal returns the borrowed block.
Cancel ==
  \/ Move("a", "c1", 0)
  \/ Move("f", "c1", 0)
  \/ Move("d1", "c1", 0)
  \/ Move("w", "c1", 0)
  \/ Move("p1", "c1", 0)
  \/ Move("m", "c1", -1)

Release ==
  \/ Move("c1", "z", -1)

Next ==
  \/ Admit \/ BeginPrefill \/ PrefillDone \/ Propose \/ Accept \/ Reject
  \/ RewindDone \/ Preempt \/ Resume \/ Cancel \/ Release

Spec == Init /\ [][Next]_vars

NoLeak ==
  /\ used = Implied
  /\ used <= Pool
  /\ used >= 0
  /\ CountSum = SlotCount
  /\ PrefixRefs = SlotCount - n["e"] - n["z"]
  /\ \A k \in Kinds : n[k] >= 0

=============================================================================
