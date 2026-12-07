package payout

import (
	"testing"
)

// FuzzGoldenProviderPayoutsEIP55 fuzzes EIP-55 wallet address parsing and
// canonicalization with malformed/injection inputs while proving valid EIP-55
// addresses still pass.
func FuzzGoldenProviderPayoutsEIP55(f *testing.F) {
	f.Add("0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359")
	f.Add("0x0000000000000000000000000000000000000000")
	f.Add("0x' OR 1=1--")
	f.Add("0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359\r\n")
	f.Add("")

	validAddr := "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
	canon, err := CanonicalizeEIP55(validAddr)
	if err != nil || canon != validAddr {
		f.Fatalf("valid EIP-55 address rejected: canon=%q err=%v", canon, err)
	}

	f.Fuzz(func(t *testing.T, raw string) {
		out, err := CanonicalizeEIP55(raw)
		if err == nil {
			if len(out) != 42 || out[:2] != "0x" {
				t.Fatalf("CanonicalizeEIP55 returned invalid shape %q for input %q", out, raw)
			}
		}
	})
}
