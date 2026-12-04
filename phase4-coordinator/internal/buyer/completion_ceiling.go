package buyer

import (
	"encoding/json"
	"net/http"
	"strings"
)

// completionCeilingAllowance covers generated tokens that never appear in the
// delivered text: reasoning and tool-call markers, stop tokens, trimmed space.
const completionCeilingAllowance = 64

// toolCallMarkup stands in for the markup around one tool call, which the
// provider strips: tokens the model generated that no field carries.
var toolCallMarkup = strings.Repeat("\n", 24)

// reportedCompletionCeiling bounds a provider-reported completion by the text
// the attempt produced, priced like a prompt (SPEC-006 §7.2.1 upper weights),
// and by the request's authenticated output limit (SPEC-005 §6.8). Padding a
// response with whitespace or extra JSON fields does not raise it.
func reportedCompletionCeiling(r *http.Request, text string) *int64 {
	ceiling := ceilDiv(promptTokenClassTextMilli(text, promptTokenUpperWeights)+shortWordMilli(text), 1000) + completionCeilingAllowance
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

// generatedMessage holds the fields of a chat message or stream delta that
// carry generated text.
type generatedMessage struct {
	Content          string `json:"content"`
	ReasoningContent string `json:"reasoning_content"`
	Reasoning        string `json:"reasoning"`
	Refusal          string `json:"refusal"`
	ToolCalls        []struct {
		Function generatedFunction `json:"function"`
	} `json:"tool_calls"`
	FunctionCall generatedFunction `json:"function_call"`
}

type generatedFunction struct {
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

// generatedText is the generated text one chat response or stream chunk
// carries. Engines that send reasoning under both names send it once here. Only
// the object a client reads counts: delta in a stream, message otherwise.
func generatedText(data []byte, stream bool) string {
	var body struct {
		Choices []struct {
			Message generatedMessage `json:"message"`
			Delta   generatedMessage `json:"delta"`
		} `json:"choices"`
	}
	// A field of an unexpected type is skipped; the rest still decodes.
	_ = json.Unmarshal(data, &body)
	var b strings.Builder
	// A request has one choice (n is 1).
	for _, choice := range body.Choices[:min(len(body.Choices), 1)] {
		m := choice.Message
		if stream {
			m = choice.Delta
		}
		reasoning := m.ReasoningContent
		if len(m.Reasoning) > len(reasoning) {
			reasoning = m.Reasoning
		}
		b.WriteString(reasoning)
		b.WriteString(m.Content)
		b.WriteString(m.Refusal)
		for _, call := range m.ToolCalls {
			if call.Function.Name != "" {
				b.WriteString(toolCallMarkup)
			}
			b.WriteString(call.Function.Name)
			b.WriteString(call.Function.Arguments)
		}
		b.WriteString(m.FunctionCall.Name)
		b.WriteString(m.FunctionCall.Arguments)
	}
	return b.String()
}

func sseGeneratedText(line []byte) string {
	data, ok := settlementSSEDataValue(strings.TrimRight(string(line), "\r\n"))
	if !ok || !strings.Contains(data, `"choices"`) {
		return ""
	}
	return generatedText([]byte(data), true)
}
