------------------------------ MODULE GatewayStream ------------------------------
\* In-memory settlement relation checked by SettlementEffectMachine.
\* WriteEffect does not call this spec. A crash re-drive still appends
\* a journal record. Live idempotency of that key is EnsureUsageEvent
\* inside redriveSettlementEffect.
\* A direct settle or refund is enabled only from open. A hold leaves
\* through release_settle or release_refund. The same terminal effect
\* stutters. The opposite effect is not enabled.

EXTENDS Integers

VARIABLES phase, debits, refunds

TypeOK ==
  /\ phase \in {"open", "held", "settled", "refunded"}
  /\ debits \in {0, 1}
  /\ refunds \in {0, 1}

Init == phase = "open" /\ debits = 0 /\ refunds = 0

\* Same-effect replay is a stutter. The opposite effect is not enabled.
\* Settle from held is refused, matching settlementEffectNext.
Settle ==
  \/ /\ phase = "open"
     /\ phase' = "settled" /\ debits' = 1 /\ UNCHANGED refunds
  \/ /\ phase = "settled"
     /\ UNCHANGED <<phase, debits, refunds>>

ReleaseSettle ==
  /\ phase = "held"
  /\ phase' = "settled" /\ debits' = 1 /\ UNCHANGED refunds

Refund ==
  \/ /\ phase = "open"
     /\ phase' = "refunded" /\ refunds' = 1 /\ UNCHANGED debits
  \/ /\ phase = "refunded"
     /\ UNCHANGED <<phase, debits, refunds>>

ReleaseRefund ==
  /\ phase = "held"
  /\ phase' = "refunded" /\ refunds' = 1 /\ UNCHANGED debits

Hold ==
  /\ phase = "open"
  /\ phase' = "held"
  /\ UNCHANGED <<debits, refunds>>

Next == Settle \/ ReleaseSettle \/ Refund \/ ReleaseRefund \/ Hold

vars == <<phase, debits, refunds>>
Spec == Init /\ [][Next]_vars

MoneySafe ==
  /\ debits + refunds <= 1
  /\ phase = "settled" => debits = 1 /\ refunds = 0
  /\ phase = "refunded" => refunds = 1 /\ debits = 0
  /\ phase \in {"open", "held"} => debits = 0 /\ refunds = 0

=============================================================================
