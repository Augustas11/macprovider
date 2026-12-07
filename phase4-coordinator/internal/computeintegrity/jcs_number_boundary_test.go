package computeintegrity

import (
	"encoding/json"
	"testing"
)

// Issue #2312: verify computeintegrity delegates int64 boundary canonicalization
// to the single canonical internal/jcs owner (ADR-002).
func TestCanonicalJSONNumberInt64Boundary(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"9007199254740991", "9007199254740991"},
		{"-9007199254740991", "-9007199254740991"},
		{"9007199254740992", "9007199254740992"},
		{"-9007199254740992", "-9007199254740992"},
		{"9223372036854775807", "9223372036854775807"},
		{"-9223372036854775808", "-9223372036854775808"},
		{"9223372036854775808", "9223372036854776000"},
	}
	for _, tc := range cases {
		got, err := jcsCanonical(json.Number(tc.in))
		if err != nil {
			t.Fatalf("jcsCanonical(%s): %v", tc.in, err)
		}
		if string(got) != tc.want {
			t.Errorf("jcsCanonical(%s) = %s, want %s", tc.in, string(got), tc.want)
		}
	}
}
