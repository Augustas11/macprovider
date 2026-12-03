------------------------------ MODULE ParserFraming ------------------------------
\* Fail-closed streaming framing.
\* The LFM framer commits a call only when the end marker arrives inside the
\* cap. A cap breach or trailing junk moves to failed and leaves no call.
\* Harmony's return token is terminal: a later token fails closed. The two
\* machines share a step only so one TLC run covers both; they do not share
\* state.

VARIABLES frame, calls, harmony

Init == frame = "scanning" /\ calls = 0 /\ harmony = "open"

FeedStart ==
  /\ frame = "scanning"
  /\ frame' = "inFrame"
  /\ UNCHANGED <<calls, harmony>>

FeedEnd ==
  /\ frame = "inFrame"
  /\ frame' = "closed"
  /\ calls' = 1
  /\ UNCHANGED harmony

FeedCap ==
  /\ frame \in {"scanning", "inFrame"}
  /\ frame' = "failed"
  /\ calls' = 0
  /\ UNCHANGED harmony

FeedJunk ==
  /\ frame = "closed"
  /\ frame' = "failed"
  /\ calls' = 0
  /\ UNCHANGED harmony

HarmonyToken ==
  /\ harmony = "open"
  /\ UNCHANGED <<frame, calls, harmony>>

HarmonyReturn ==
  /\ harmony = "open"
  /\ harmony' = "terminal"
  /\ UNCHANGED <<frame, calls>>

HarmonyAfterTerminal ==
  /\ harmony = "terminal"
  /\ harmony' = "failed"
  /\ UNCHANGED <<frame, calls>>

\* The successful end state has nothing left to do. Mid-frame states do not
\* stutter: a missing edge there is a deadlock, which TLC reports.
Stop ==
  /\ frame \in {"closed", "failed"}
  /\ harmony \in {"terminal", "failed"}
  /\ UNCHANGED <<frame, calls, harmony>>

Next ==
  \/ FeedStart \/ FeedEnd \/ FeedCap \/ FeedJunk
  \/ HarmonyReturn \/ HarmonyAfterTerminal
  \/ Stop

vars == <<frame, calls, harmony>>
Spec == Init /\ [][Next]_vars

FailClosed == frame = "failed" => calls = 0
ClosedMeansCall == frame = "closed" => calls = 1
HarmonyType == harmony \in {"open", "terminal", "failed"}

=============================================================================
