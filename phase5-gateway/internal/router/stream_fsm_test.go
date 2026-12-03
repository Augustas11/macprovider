package router

import (
	"bytes"
	"math/rand"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestStreamFSMOrderingReplayMatchesTransitionTable(t *testing.T) {
	lines := [][]byte{
		[]byte("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"}}]}\n"),
		[]byte("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n"),
		[]byte("\n"),
		[]byte("data: [DONE]\n"),
	}
	steps := replayStreamOrdering(t, lines, false)
	if len(steps) != len(lines) {
		t.Fatalf("steps=%d lines=%d", len(steps), len(lines))
	}
	var sawDone bool
	for _, step := range steps {
		if step.event == "done" {
			sawDone = true
			if step.failed || step.to != "done" {
				t.Fatalf("terminal frame not emitted: %+v", step)
			}
		}
	}
	if !sawDone {
		t.Fatal("DONE was dropped")
	}
}

func TestStreamFSMErrorFrameIsForwardedNotDropped(t *testing.T) {
	var ordering streamOrdering
	line := []byte("data: {\"error\":{\"message\":\"boom\",\"code\":\"provider_error\"}}\n")
	out, err := ordering.observe(line)
	if err != nil {
		t.Fatal(err)
	}
	if len(out) != 1 || !bytes.Equal(out[0], line) {
		t.Fatalf("error frame dropped: %q", out)
	}
	if ordering.streamFSMState() != "open" {
		t.Fatalf("state=%s", ordering.streamFSMState())
	}
}

func TestStreamFSMHeldFinishSurvivesUntilDone(t *testing.T) {
	var ordering streamOrdering
	finish := []byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n")
	out, err := ordering.observe(finish)
	if err != nil || len(out) != 0 {
		t.Fatalf("finish emitted early out=%q err=%v", out, err)
	}
	done := []byte("data: [DONE]\n")
	out, err = ordering.observe(done)
	if err != nil {
		t.Fatal(err)
	}
	joined := string(bytes.Join(out, nil))
	if !strings.Contains(joined, "finish_reason") || !strings.Contains(joined, "[DONE]") {
		t.Fatalf("terminal frames dropped: %q", joined)
	}
}

func TestStreamFSMIncompleteToolFailsClosed(t *testing.T) {
	var ordering streamOrdering
	tool := []byte("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}}]}\n")
	if _, err := ordering.observe(tool); err != nil {
		t.Fatal(err)
	}
	length := []byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n")
	if _, err := ordering.observe(length); err != nil {
		t.Fatal(err)
	}
	_, err := ordering.observe([]byte("data: [DONE]\n"))
	if err == nil {
		t.Fatal("incomplete tool call was closed as success")
	}
	if ordering.done {
		t.Fatal("failed close still marked the stream done")
	}
}

func TestStreamFSMErrorClearsStickySplit(t *testing.T) {
	var ordering streamOrdering
	finish := []byte("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1}}\n")
	late := []byte("data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n")
	errLine := []byte("data: {\"error\":{\"message\":\"x\"}}\n")
	if _, err := ordering.observe(finish); err != nil {
		t.Fatal(err)
	}
	if _, err := ordering.observe(late); err != nil {
		t.Fatal(err)
	}
	if !ordering.split {
		t.Fatal("late delta did not split the held finish")
	}
	out, err := ordering.observe(errLine)
	if err != nil || len(out) != 1 || !bytes.Equal(out[0], errLine) {
		t.Fatalf("error frame=%q err=%v", out, err)
	}
	if ordering.split || ordering.finish != nil {
		t.Fatal("error left a split finish behind")
	}
	if _, err := ordering.observe(finish); err != nil {
		t.Fatal(err)
	}
	if ordering.split {
		t.Fatal("new finish inherited the discarded split")
	}
	out, err = ordering.observe([]byte("data: [DONE]\n"))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(bytes.Join(out, nil), finish) {
		t.Fatalf("raw finish dropped: %q", out)
	}
}

func TestStreamFSMErrorKeepsToolPromotion(t *testing.T) {
	var ordering streamOrdering
	tool := []byte("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}}]}\n")
	finish := []byte("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1}}\n")
	late := []byte("data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n")
	errLine := []byte("data: {\"error\":{\"message\":\"x\"}}\n")
	for _, line := range [][]byte{tool, finish, late, errLine, finish} {
		if _, err := ordering.observe(line); err != nil {
			t.Fatal(err)
		}
	}
	out, err := ordering.observe([]byte("data: [DONE]\n"))
	if err != nil {
		t.Fatal(err)
	}
	joined := bytes.Join(out, nil)
	if !bytes.Contains(joined, []byte(`"finish_reason":"tool_calls"`)) {
		t.Fatalf("tool promotion dropped: %q", joined)
	}
	if bytes.Contains(joined, finish) {
		t.Fatalf("stop finish was forwarded raw while tools is set: %q", joined)
	}

	var length streamOrdering
	lengthLine := []byte("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n")
	for _, line := range [][]byte{tool, errLine, lengthLine} {
		if _, err := length.observe(line); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := length.observe([]byte("data: [DONE]\n")); err == nil || length.done {
		t.Fatal("length after a tool delta and an error was closed as success")
	}
}

func TestMessagesFinishThenDeltaFailsClosed(t *testing.T) {
	rec := httptest.NewRecorder()
	adapter := &anthropicMessagesAdapter{dst: rec, requestID: "33333333-3333-4333-8333-000000000261"}
	adapter.handleChatStreamLine(`data: {"id":"c","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}`)
	if adapter.hasStreamInvalid() {
		t.Fatalf("finish alone failed: %s", adapter.invalidMessage())
	}
	adapter.handleChatStreamLine(`data: {"id":"c","model":"m","choices":[{"index":0,"delta":{"content":"late"}}]}`)
	if !adapter.hasStreamInvalid() || !strings.Contains(adapter.invalidMessage(), "after finish_reason") {
		t.Fatalf("message=%q body=%s", adapter.invalidMessage(), rec.Body.String())
	}
}

func TestStreamFSMDataAfterDoneFailsClosed(t *testing.T) {
	var ordering streamOrdering
	if _, err := ordering.observe([]byte("data: [DONE]\n")); err != nil {
		t.Fatal(err)
	}
	_, err := ordering.observe([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"late\"}}]}\n"))
	if err == nil {
		t.Fatal("data after DONE was accepted")
	}
}

func TestStreamFSMRandomLinesStayInTransitionTable(t *testing.T) {
	catalog := [][]byte{
		[]byte(": keep-alive\n"),
		[]byte("\n"),
		[]byte("data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n"),
		[]byte("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}}]}\n"),
		[]byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n"),
		[]byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n"),
		[]byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n"),
		[]byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"content_filter\"}]}\n"),
		[]byte("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"nope\"}]}\n"),
		[]byte("data: {\"choices\":[{},{}]}\n"),
		[]byte("data: {\"error\":{\"message\":\"x\"}}\n"),
		[]byte("data: [DONE]\n"),
		[]byte("data: not-json\n"),
		[]byte("data: {\"choices\":[{\"delta\":{\"content\":\"late\"}}]}\n"),
		[]byte("data: {\"choices\":[{\"finish_reason\":1}]}\n"),
	}
	rng := rand.New(rand.NewSource(2583))
	for trial := 0; trial < 40; trial++ {
		var ordering streamOrdering
		if trial%2 == 0 {
			ordering.preserveIncompleteTools = true
		}
		n := 1 + rng.Intn(12)
		lines := make([][]byte, n)
		for i := 0; i < n; i++ {
			lines[i] = catalog[rng.Intn(len(catalog))]
		}
		replayStreamOrdering(t, lines, ordering.preserveIncompleteTools)
	}
}

func TestThinkFilterFSMSplitMatchesWhole(t *testing.T) {
	fixtures := []string{
		"hello",
		"<think>secret</think>visible",
		"before<think>secret</think>after",
		"<think>secret",
		"visible<thi",
		"<think>a</think><think>b</think>c",
		"partial </thi",
		"<think>line\n</think>done",
	}
	for _, fixture := range fixtures {
		want := filterThinkWhole(fixture)
		for split := 0; split <= len(fixture); split++ {
			var filter streamThinkFilter
			var trace []string
			thinkFSMTraceSink = func(from, to string) {
				trace = append(trace, from+"->"+to)
			}
			got := filter.filterThinkContent(fixture[:split]) + filter.filterThinkContent(fixture[split:])
			got += filter.flushThinkRemainder()
			thinkFSMTraceSink = nil
			if got != want {
				t.Fatalf("split %d of %q\n got %q\nwant %q", split, fixture, got, want)
			}
			for _, step := range trace {
				parts := strings.Split(step, "->")
				if !thinkTransitionAllowed(parts[0], parts[1]) {
					t.Fatalf("think transition %s", step)
				}
			}
			if strings.Contains(got, "<think>") || strings.Contains(got, "</think>") {
				t.Fatalf("tag leaked: %q", got)
			}
		}
	}
}

func TestSettlementEffectMachineSingleTerminal(t *testing.T) {
	// failAt is the first event the machine must refuse. Earlier events commit.
	cases := []struct {
		events []string
		failAt int
	}{
		{[]string{"settle", "settle", "refund"}, 2},
		{[]string{"buyer_disconnect_settle", "settle", "refund"}, 2},
		{[]string{"provider_disconnect_settle", "provider_disconnect_settle", "hold"}, 2},
		{[]string{"refund", "refund", "settle"}, 2},
		{[]string{"hold", "release_settle", "release_refund"}, 2},
		{[]string{"hold", "release_refund", "release_settle"}, 2},
		{[]string{"hold", "settle"}, 1},
		{[]string{"release_settle"}, 0},
		{[]string{"release_refund"}, 0},
	}
	for i, script := range cases {
		machine := NewSettlementEffectMachine()
		failedAt := -1
		for n, event := range script.events {
			err := machine.Apply(event)
			if err != nil {
				failedAt = n
				break
			}
			if err := machine.Invariant(); err != nil {
				t.Fatalf("case %d after %s: %v", i, event, err)
			}
		}
		if failedAt != script.failAt {
			t.Fatalf("case %d failed at %d want %d machine=%+v", i, failedAt, script.failAt, machine)
		}
		if err := machine.Invariant(); err != nil {
			t.Fatalf("case %d invariant: %v", i, err)
		}
		if machine.Debits+machine.Refunds > 1 {
			t.Fatalf("case %d double money %+v", i, machine)
		}
	}
}

// Apply is the in-memory counter. This does not call WriteEffect.
func TestSettlementEffectMachineCounterStaysSingle(t *testing.T) {
	rng := rand.New(rand.NewSource(2581))
	events := []string{"settle", "refund", "hold", "release_settle", "release_refund", "buyer_disconnect_settle", "provider_disconnect_settle"}
	for trial := 0; trial < 200; trial++ {
		machine := NewSettlementEffectMachine()
		for step := 0; step < 8; step++ {
			_ = machine.Apply(events[rng.Intn(len(events))])
			if err := machine.Invariant(); err != nil {
				t.Fatalf("trial %d step %d: %v trace=%+v", trial, step, err, machine.Trace)
			}
		}
	}
}

type streamReplayStep struct {
	event  string
	from   string
	to     string
	failed bool
}

func replayStreamOrdering(t *testing.T, lines [][]byte, preserve bool) []streamReplayStep {
	t.Helper()
	var ordering streamOrdering
	ordering.preserveIncompleteTools = preserve
	var steps []streamReplayStep
	streamFSMTraceSink = func(from, event, to string, failed bool) {
		steps = append(steps, streamReplayStep{event: event, from: from, to: to, failed: failed})
		if !streamTransitionAllowed(from, event, to, failed) {
			t.Errorf("refused transition from=%s event=%s to=%s failed=%v", from, event, to, failed)
		}
	}
	defer func() { streamFSMTraceSink = nil }()
	for _, line := range lines {
		_, _ = ordering.observe(line)
	}
	return steps
}

func filterThinkWhole(s string) string {
	var filter streamThinkFilter
	out := filter.filterThinkContent(s)
	return out + filter.flushThinkRemainder()
}
