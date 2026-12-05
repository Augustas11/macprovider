package buyer

import (
	"encoding/json"
	"net/http"
	"strings"
)

// completionCeilingAllowance covers generated tokens that never appear in the
// delivered text: reasoning and tool-call markers, stop tokens, trimmed space.
const completionCeilingAllowance = 64

// heldReasoningAllowance covers reasoning a held tool-selection stream
// generated and never sent: the provider runs the whole completion, then
// emits only the calls or the answer. It bounds what a provider can claim on
// top of the text it sent; the request's output limit still applies.
const heldReasoningAllowance = 2048

// heldReasoningTokens is the allowance for reasoning an attempt generated and
// did not send: heldReasoningAllowance for a held tool selection, else none.
func heldReasoningTokens(state *forwardState) int64 {
	if state != nil && state.toolSelection != nil {
		return heldReasoningAllowance
	}
	return 0
}

// toolCallMarkup stands in for the markup around one tool call, which the
// provider strips: tokens the model generated that no field carries.
var toolCallMarkup = strings.Repeat("\n", 24)

// reportedCompletionCeiling bounds a provider-reported completion by the text
// the attempt produced, priced like a prompt (SPEC-006 §7.2.1 upper weights),
// and by the request's authenticated output limit (SPEC-005 §6.8). Padding a
// response with whitespace or extra JSON fields does not raise it.
func reportedCompletionCeiling(r *http.Request, text string) *int64 {
	return reportedCompletionCeilingWithAllowance(r, text, 0)
}

// reportedCompletionCeilingWithAllowance is reportedCompletionCeiling plus
// extra tokens for output the provider generated and did not send.
func reportedCompletionCeilingWithAllowance(r *http.Request, text string, extra int64) *int64 {
	ceiling := ceilDiv(promptTokenClassTextMilli(text, promptTokenUpperWeights)+shortWordMilli(text), 1000) + completionCeilingAllowance + max(extra, 0)
	if limit, ok := requestOutputLimit(r); ok {
		ceiling = min(ceiling, limit)
	}
	ceiling = min(ceiling, maxRequestLogUsageTokens)
	return &ceiling
}

// shortWordMilli tops words of one or two letters up to a whole token each. A
// word never takes less, and the class weights price them by letter.
func shortWordMilli(text string) int64 {
	var milli, letters, digits int64
	flush := func() {
		if digits == 0 && letters > 0 && letters <= 2 {
			milli += 1000 - letters*400
		}
		letters, digits = 0, 0
	}
	for i := 0; i < len(text); i++ {
		switch c := text[i]; {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z':
			letters++
		case c >= '0' && c <= '9':
			digits++
		default:
			flush()
		}
	}
	flush()
	return milli
}

func requestOutputLimit(r *http.Request) (int64, bool) {
	if r == nil {
		return 0, false
	}
	limit, ok, err := effectiveMaxOutputTokens(r.Header)
	return int64(limit), err == nil && ok && limit > 0
}

// jsonObject decodes an object by exact key. A struct would also take "Content"
// for "content", which a client never reads.
func jsonObject(raw json.RawMessage) map[string]json.RawMessage {
	var object map[string]json.RawMessage
	_ = json.Unmarshal(raw, &object)
	return object
}

// jsonField returns the field as T, or its zero value when it has another type.
func jsonField[T any](object map[string]json.RawMessage, key string) T {
	var value T
	if json.Unmarshal(object[key], &value) != nil {
		var zero T
		return zero
	}
	return value
}

// generatedText is the generated text one chat response or stream chunk
// carries. Engines that send reasoning under both names send it once here. Only
// the object a client reads counts: delta in a stream, message otherwise.
func generatedText(data []byte, stream bool) string {
	// A request has one choice (n is 1), with index 0.
	choices := jsonField[[]json.RawMessage](jsonObject(data), "choices")
	if len(choices) == 0 {
		return ""
	}
	choice := jsonObject(choices[0])
	if index := string(choice["index"]); index != "" && index != "0" && index != "null" {
		return ""
	}
	m := jsonObject(choice["message"])
	if stream {
		m = jsonObject(choice["delta"])
	}
	var b strings.Builder
	reasoning := jsonField[string](m, "reasoning_content")
	if other := jsonField[string](m, "reasoning"); len(other) > len(reasoning) {
		reasoning = other
	}
	b.WriteString(reasoning)
	b.WriteString(jsonField[string](m, "content"))
	b.WriteString(jsonField[string](m, "refusal"))
	for _, call := range jsonField[[]json.RawMessage](m, "tool_calls") {
		function := jsonObject(jsonObject(call)["function"])
		name := jsonField[string](function, "name")
		if name != "" {
			b.WriteString(toolCallMarkup)
		}
		b.WriteString(name)
		b.WriteString(jsonField[string](function, "arguments"))
	}
	function := jsonObject(m["function_call"])
	b.WriteString(jsonField[string](function, "name"))
	b.WriteString(jsonField[string](function, "arguments"))
	return b.String()
}

// sseReasoningText is the reasoning one stream line carries.
func sseReasoningText(line []byte) string {
	data, ok := settlementSSEDataValue(strings.TrimRight(string(line), "\r\n"))
	if !ok || !strings.Contains(data, `"choices"`) {
		return ""
	}
	choices := jsonField[[]json.RawMessage](jsonObject([]byte(data)), "choices")
	if len(choices) == 0 {
		return ""
	}
	choice := jsonObject(choices[0])
	if index := string(choice["index"]); index != "" && index != "0" && index != "null" {
		return ""
	}
	delta := jsonObject(choice["delta"])
	return jsonField[string](delta, "reasoning_content") + jsonField[string](delta, "reasoning")
}

func sseGeneratedText(line []byte) string {
	data, ok := settlementSSEDataValue(strings.TrimRight(string(line), "\r\n"))
	if !ok || !strings.Contains(data, `"choices"`) {
		return ""
	}
	return generatedText([]byte(data), true)
}
