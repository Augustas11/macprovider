package auth

import (
	"testing"
	"time"
)

// FuzzGoldenBuyerAuthWalletAndDemo fuzzes buyer-auth input boundaries (demo token
// validation, wallet proof JSON decoding, UUIDv4 request IDs) with injection
// payloads while proving valid inputs still pass.
func FuzzGoldenBuyerAuthWalletAndDemo(f *testing.F) {
	f.Add("demo_invalid", "127.0.0.1", `{"invalid":true}`, "not-a-uuid")
	f.Add("' OR '1'='1", "::1", `{"wallet_namespace":"eip155","__proto__":{"admin":true}}`, "550e8400-e29b-41d4-a716-446655440000")
	f.Add("Bearer \r\nX-Injected: 1", "10.0.0.1", `{"a":1,"a":2}`, "../../../etc/passwd")
	f.Add("", "", "", "")

	mgr := NewDemoManager("0123456789abcdef0123456789abcdef")
	now := time.Unix(1800000000, 0).UTC()
	validToken, _, err := mgr.Issue("192.0.2.10", now, time.Hour)
	if err != nil {
		f.Fatalf("Issue valid demo token: %v", err)
	}
	if _, err := mgr.Validate(validToken, "192.0.2.10", now.Add(time.Minute)); err != nil {
		f.Fatalf("valid demo token rejected: %v", err)
	}
	if !ValidateUUIDv4RequestID("550e8400-e29b-41d4-a716-446655440000") {
		f.Fatalf("valid UUIDv4 rejected")
	}

	f.Fuzz(func(t *testing.T, token, ip, rawJSON, reqID string) {
		_, _ = mgr.Validate(token, ip, now.Add(time.Minute))
		_, _, _ = DecodeWalletProofJSON([]byte(rawJSON))
		_ = ValidateUUIDv4RequestID(reqID)
	})
}
