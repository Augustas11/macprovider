package router

import (
	"bytes"
	"encoding/json"
	"errors"
)

// Stream ordering and settlement are checked as explicit machines.
// streamOrdering is the production implementation for Chat Completions
// and Responses. Anthropic Messages does not use it: a non-empty delta
// after finish_reason is invalid_provider_response in
// anthropic_messages.go, covered by
// TestAnthropicMessagesStreamingRejectsContentAfterFinishReason and
// TestMessagesFinishThenDeltaFailsClosed. These functions are the
// transition relation the trace tests replay. A nil sink returns before
// classify. observe still copies the ordering value into the defer.

// streamFSMTraceSink is nil outside tests. It must not change ordering.
var streamFSMTraceSink func(from, event, to string, failed bool)

// thinkFSMTraceSink is nil outside tests.
var thinkFSMTraceSink func(from, to string)

func (s *streamOrdering) streamFSMState() string {
	switch {
	case s.done:
		return "done"
	case s.finish != nil && s.split:
		return "finish_split"
	case s.finish != nil:
		return "holding_finish"
	default:
		return "open"
	}
}

func (s *streamOrdering) noteStreamTransition(before streamOrdering, line []byte, errp *error) {
	if streamFSMTraceSink == nil {
		return
	}
	failed := errp != nil && *errp != nil
	streamFSMTraceSink(before.streamFSMState(), classifyStreamEvent(before, line), s.streamFSMState(), failed)
}

func (s *streamOrdering) noteFlushTransition(before streamOrdering, errp *error) {
	if streamFSMTraceSink == nil || s.tracing {
		return
	}
	failed := errp != nil && *errp != nil
	streamFSMTraceSink(before.streamFSMState(), "flush", s.streamFSMState(), failed)
}

// classifyStreamEvent names the input the production observer is about to
// handle. It reads the pre-transition snapshot, not the result.
func classifyStreamEvent(s streamOrdering, line []byte) string {
	data, ok := sseDataValue(string(bytes.TrimSpace(line)))
	if !ok {
		if s.finish != nil && !s.split && s.finishFrameOpen {
			return "frame_continuation"
		}
		return "passthrough"
	}
	if s.done {
		return "data_after_done"
	}
	if data == "[DONE]" {
		return "done"
	}
	if anthropicRawHasDuplicateKeys([]byte(data)) {
		return "malformed"
	}
	var event map[string]any
	if json.Unmarshal([]byte(data), &event) != nil {
		return "passthrough"
	}
	if event["error"] != nil {
		return "error_event"
	}
	choices, _ := event["choices"].([]any)
	if len(choices) == 0 {
		return "passthrough"
	}
	if len(choices) != 1 {
		return "malformed"
	}
	choice, ok := choices[0].(map[string]any)
	if !ok {
		return "malformed"
	}
	if raw := choice["finish_reason"]; raw != nil {
		reason, valid := raw.(string)
		if !valid || reason == "" {
			return "malformed"
		}
		if s.finish != nil {
			return "duplicate_finish"
		}
		return "finish"
	}
	delta, _ := choice["delta"].(map[string]any)
	if s.finish != nil && !s.split && len(delta) > 0 {
		return "late_delta"
	}
	return "passthrough"
}

// streamTransitionAllowed is the gateway SSE transition relation.
// failed means observe or flush returned an error. The terminal frame is
// either emitted (done, not failed) or the stream stays put and fails closed.
func streamTransitionAllowed(from, event, to string, failed bool) bool {
	switch event {
	case "malformed", "duplicate_finish", "data_after_done":
		return failed && to == from
	case "frame_continuation":
		return from == "holding_finish" && to == "holding_finish"
	case "passthrough":
		return !failed && to == from
	case "error_event":
		// An error frame supersedes a held finish and is forwarded.
		// It is not a silent drop: the caller still has the error bytes.
		return !failed && to == "open" && from != "done"
	case "finish":
		return !failed && from == "open" && to == "holding_finish"
	case "late_delta":
		return !failed && from == "holding_finish" && to == "finish_split"
	case "done":
		if failed {
			return to == from && (from == "holding_finish" || from == "finish_split")
		}
		return to == "done"
	case "flush":
		if failed {
			return to == from && (from == "holding_finish" || from == "finish_split")
		}
		if from == "open" || from == "done" {
			return to == from
		}
		// A successful flush emits the held finish and clears it.
		return to == "open"
	default:
		return false
	}
}

func (a *streamThinkFilter) thinkFSMState() string {
	if a.thinkInBlock {
		return "inside"
	}
	return "outside"
}

func (a *streamThinkFilter) noteThinkTransition(before string) {
	if thinkFSMTraceSink == nil {
		return
	}
	thinkFSMTraceSink(before, a.thinkFSMState())
}

// thinkTransitionAllowed is the reasoning-delimiter relation. The two states
// are outside and inside a think block. Partial tags stay in the current
// state (the pending suffix is not a transition).
func thinkTransitionAllowed(from, to string) bool {
	switch from {
	case "outside", "inside":
		return to == "outside" || to == "inside"
	default:
		return false
	}
}

// SettlementEffectMachine is the once-only money effect relation for one
// request. A replay of the same terminal effect does not debit or refund
// again. The opposite terminal effect is rejected. Holds are not terminal:
// the reconciler releases a hold by settling or refunding exactly once.
type SettlementEffectMachine struct {
	Phase   string
	Debits  int
	Refunds int
	Trace   []SettlementEffectStep
}

// SettlementEffectStep is one observed money transition.
type SettlementEffectStep struct {
	From   string
	Event  string
	To     string
	Failed bool
}

// ErrSettlementEffect is a transition the money machine refuses.
var ErrSettlementEffect = errors.New("settlement effect refused")

// NewSettlementEffectMachine starts from an open reservation hold.
func NewSettlementEffectMachine() *SettlementEffectMachine {
	return &SettlementEffectMachine{Phase: "open"}
}

// Apply moves the machine. A refused event leaves the machine unchanged.
func (m *SettlementEffectMachine) Apply(event string) error {
	if m.Phase == "" {
		m.Phase = "open"
	}
	next, debits, refunds, ok := settlementEffectNext(m.Phase, m.Debits, m.Refunds, event)
	step := SettlementEffectStep{From: m.Phase, Event: event, To: next, Failed: !ok}
	if !ok {
		step.To = m.Phase
		m.Trace = append(m.Trace, step)
		return ErrSettlementEffect
	}
	m.Phase = next
	m.Debits = debits
	m.Refunds = refunds
	m.Trace = append(m.Trace, step)
	return nil
}

func settlementEffectNext(phase string, debits, refunds int, event string) (string, int, int, bool) {
	switch event {
	case "settle", "buyer_disconnect_settle", "provider_disconnect_settle", "release_settle":
		switch phase {
		case "open":
			if event == "release_settle" {
				return phase, debits, refunds, false
			}
			return "settled", 1, 0, true
		case "held":
			if event == "settle" || event == "buyer_disconnect_settle" || event == "provider_disconnect_settle" {
				return phase, debits, refunds, false
			}
			return "settled", 1, 0, true
		case "settled":
			return "settled", debits, refunds, true
		default:
			return phase, debits, refunds, false
		}
	case "refund", "release_refund":
		switch phase {
		case "open":
			if event == "release_refund" {
				return phase, debits, refunds, false
			}
			return "refunded", 0, 1, true
		case "held":
			if event == "refund" {
				return phase, debits, refunds, false
			}
			return "refunded", 0, 1, true
		case "refunded":
			return "refunded", debits, refunds, true
		default:
			return phase, debits, refunds, false
		}
	case "hold":
		if phase == "open" && debits == 0 && refunds == 0 {
			return "held", 0, 0, true
		}
		return phase, debits, refunds, false
	default:
		return phase, debits, refunds, false
	}
}

// Invariant reports a double debit, a double refund, or a hold that already
// moved money.
func (m *SettlementEffectMachine) Invariant() error {
	if m.Debits+m.Refunds > 1 {
		return errors.New("more than one terminal money effect")
	}
	switch m.Phase {
	case "settled":
		if m.Debits != 1 || m.Refunds != 0 {
			return errors.New("settled phase is not a single debit")
		}
	case "refunded":
		if m.Refunds != 1 || m.Debits != 0 {
			return errors.New("refunded phase is not a single refund")
		}
	case "open", "held":
		if m.Debits != 0 || m.Refunds != 0 {
			return errors.New("non-terminal phase already moved money")
		}
	default:
		return errors.New("unknown settlement phase")
	}
	return nil
}
