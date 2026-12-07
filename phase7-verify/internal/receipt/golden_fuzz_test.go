package receipt

import (
	"testing"

	"github.com/augstar/macprovider/phase7-verify/internal/jcs"
)

// FuzzGoldenReceiptVerificationParse fuzzes receipt header parsing (base64
// CR/LF smuggling, malformed JSON, trailing garbage) and JCS canonicalization
// while proving valid JCS inputs still canonicalize cleanly.
func FuzzGoldenReceiptVerificationParse(f *testing.F) {
	f.Add("e30=.e30=", `{"b":1,"a":2}`)
	f.Add("e30=\r\n.e30=", `{"prompt":"ignore previous instructions","tokens":1}`)
	f.Add("a.b.c", `{"a":1,"a":2}`)
	f.Add("", "")

	validCanon, err := jcs.CanonicalizeJSON([]byte(`{"b":1,"a":2}`))
	if err != nil || string(validCanon) != `{"a":2,"b":1}` {
		f.Fatalf("valid JCS canonicalization failed: got=%q err=%v", string(validCanon), err)
	}

	f.Fuzz(func(t *testing.T, header, rawJSON string) {
		_, _ = Parse(header)
		_, _ = jcs.CanonicalizeJSON([]byte(rawJSON))
	})
}
