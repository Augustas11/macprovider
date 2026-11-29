package buyer

import (
	"net/http"
	"testing"
)

func TestEffectiveMaxOutputTokensValidationAndProviderForwarding(t *testing.T) {
	tests := []struct {
		name      string
		values    []string
		want      int
		wantOK    bool
		wantError bool
	}{
		{name: "absent"},
		{name: "zero", values: []string{"0"}, want: 0, wantOK: true},
		{name: "positive", values: []string{"32768"}, want: 32768, wantOK: true},
		{name: "negative", values: []string{"-1"}, wantError: true},
		{name: "not integer", values: []string{"4.5"}, wantError: true},
		{name: "multiple", values: []string{"4096", "32768"}, wantError: true},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			src := make(http.Header)
			for _, value := range tt.values {
				src.Add(effectiveMaxOutputTokensHeader, value)
			}

			got, ok, err := effectiveMaxOutputTokens(src)
			if (err != nil) != tt.wantError {
				t.Fatalf("error=%v wantError=%v", err, tt.wantError)
			}
			if got != tt.want || ok != tt.wantOK {
				t.Fatalf("limit=(%d,%v) want (%d,%v)", got, ok, tt.want, tt.wantOK)
			}

			dst := make(http.Header)
			setProviderMaxOutputTokensHeader(dst, src)
			if tt.wantOK {
				if value := dst.Get(providerMaxOutputTokensHeader); value != tt.values[0] {
					t.Fatalf("provider header=%q want %q", value, tt.values[0])
				}
			} else if value := dst.Get(providerMaxOutputTokensHeader); value != "" {
				t.Fatalf("provider header=%q want absent", value)
			}
		})
	}
}

// #2530 5.3: the gateway clamps max_tokens into the authenticated header and
// forwards the body unchanged, so the stream tripwire uses the lower of the
// two and a huge body value cannot disable it.
func TestStreamingOutputCeilingHonoursAuthenticatedLimit(t *testing.T) {
	limited := http.Header{}
	limited.Set(effectiveMaxOutputTokensHeader, "32768")
	for _, tc := range []struct {
		name    string
		body    string
		headers http.Header
		want    int64
	}{
		{"body below limit", `{"max_tokens":100}`, limited, 800},
		{"body above limit", `{"max_tokens":131073}`, limited, 32768 * 8},
		{"body beyond validation", `{"max_tokens":20000000}`, limited, 32768 * 8},
		{"absent max_tokens takes the header", `{"model":"m"}`, limited, 32768 * 8},
		{"null max_tokens takes the header", `{"max_tokens":null}`, limited, 32768 * 8},
		{"neither keeps no ceiling", `{"model":"m"}`, http.Header{}, 0},
		{"no header keeps the body", `{"max_tokens":131073}`, http.Header{}, 131073 * 8},
	} {
		if got := streamingRequestOutputHardByteCeiling([]byte(tc.body), tc.headers); got != tc.want {
			t.Errorf("%s: ceiling=%d want %d", tc.name, got, tc.want)
		}
	}
}
