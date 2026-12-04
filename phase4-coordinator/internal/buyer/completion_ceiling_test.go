package buyer

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestReportedCompletionCeiling(t *testing.T) {
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", nil)
	reported := int64(1_000_000)
	ceiling := func(body string) int64 {
		return *nonStreamLedgerCompletionEstimate(r, &reported, nil, []byte(body))
	}
	plain := ceiling(`{"choices":[{"message":{"content":"Hello there"}}]}`)
	padded := ceiling(`{"x":"` + strings.Repeat("pad ", 5000) + `","choices":[{"message":{"content":"Hello there","y":"` + strings.Repeat("pad ", 5000) + `"}}]}` + strings.Repeat(" ", 5000))
	if plain != padded || plain > 100 {
		t.Fatalf("plain=%d padded=%d: padding must not raise the ceiling", plain, padded)
	}
	// Reasoning and tool-call text count; the same reasoning under both names counts once.
	think := strings.Repeat("think about it ", 200)
	one := ceiling(`{"choices":[{"message":{"content":"","reasoning_content":"` + think + `"}}]}`)
	both := ceiling(`{"choices":[{"message":{"content":null,"reasoning":"` + think + `","reasoning_content":"` + think + `"}}]}`)
	if one != both || one < 600 {
		t.Fatalf("one=%d both=%d", one, both)
	}
	if got := ceiling(`{"choices":[{"message":{"tool_calls":[{"function":{"name":"f","arguments":"` + think + `"}}]}}]}`); got < 600 {
		t.Fatalf("tool call ceiling=%d", got)
	}
	// Only what the client reads counts: message here, delta in a stream.
	hidden := strings.Repeat("hidden words ", 5000)
	if got := ceiling(`{"choices":[{"message":{"content":"Hello there"},"delta":{"content":"` + hidden + `"}},{"message":{"content":"` + hidden + `"}}]}`); got != plain {
		t.Fatalf("hidden text raised the ceiling to %d", got)
	}
	if got := sseGeneratedText([]byte(`data: {"choices":[{"message":{"content":"` + hidden + `"},"delta":{"content":"Hi"}}]}`)); got != "Hi" {
		t.Fatalf("hidden message counted: %d bytes", len(got))
	}
	for _, body := range []string{
		`{"choices":[{"message":{"content":"Hello there"}}],"Choices":[{"message":{"content":"` + hidden + `"}}]}`,
		`{"choices":[{"message":{"content":"Hello there","Content":"` + hidden + `"}}]}`,
	} {
		if got := ceiling(body); got != plain {
			t.Fatalf("a misspelled key raised the ceiling to %d", got)
		}
	}
	if got := sseGeneratedText([]byte(`data: {"choices":[{"index":1,"delta":{"content":"` + hidden + `"}}]}`)); got != "" {
		t.Fatalf("a second choice counted: %d bytes", len(got))
	}
	// Many small parallel calls: about 24 tokens each in the XML tool format.
	call := `{"function":{"name":"get_time","arguments":"{\"tz\":\"UTC\"}"}}`
	if got := ceiling(`{"choices":[{"message":{"tool_calls":[` + strings.Repeat(call+",", 49) + call + `]}}]}`); got < 50*36 {
		t.Fatalf("parallel tool call ceiling=%d", got)
	}
	r.Header.Set(effectiveMaxOutputTokensHeader, "20")
	if got := ceiling(`{"choices":[{"message":{"content":"` + think + `"}}]}`); got != 20 {
		t.Fatalf("limited ceiling=%d, want the output limit", got)
	}
}
