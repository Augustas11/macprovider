package auth

import (
	"testing"
	"time"
)

func TestNormalizeDemoIP(t *testing.T) {
	tests := []struct {
		name string
		raw  string
		want string
	}{
		{name: "ipv4", raw: "198.51.100.7", want: "198.51.100.7"},
		{name: "ipv6_masks_to_prefix", raw: "2001:db8:abcd:12:1111:2222:3333:4444", want: "2001:db8:abcd:12::/64"},
		{name: "ipv6_compressed_masks_to_prefix", raw: "2001:db8:abcd:12::99", want: "2001:db8:abcd:12::/64"},
		{name: "invalid", raw: "not an ip", want: "not an ip"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := normalizeDemoIP(tc.raw); got != tc.want {
				t.Fatalf("normalizeDemoIP(%q)=%q, want %q", tc.raw, got, tc.want)
			}
		})
	}
}

func TestDemoTokenAllowsIPv6PrivacyAddressWithinSame64(t *testing.T) {
	manager := NewDemoManager("secret")
	now := time.Unix(1717200000, 0)
	token, _, err := manager.Issue("2001:db8:abcd:12:1111:2222:3333:4444", now, time.Hour)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}

	payload, err := manager.Validate(token, "2001:db8:abcd:12:ffff:eeee:dddd:cccc", now.Add(time.Minute))
	if err != nil {
		t.Fatalf("validate same /64: %v", err)
	}
	if payload.IP != "2001:db8:abcd:12::/64" {
		t.Fatalf("payload ip=%q", payload.IP)
	}
	if _, err := manager.Validate(token, "2001:db8:abcd:13::1", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("validate different /64 err=%v, want ErrInvalidDemoToken", err)
	}
}

func TestDemoTokenWithCookieAndSubnetFallback(t *testing.T) {
	manager := NewDemoManager("secret")
	now := time.Unix(1717200000, 0)
	tokA, cookieA, _, err := manager.IssueWithCookie("198.51.100.7", now, time.Hour)
	if err != nil {
		t.Fatalf("IssueWithCookie A: %v", err)
	}
	tokB, cookieB, _, err := manager.IssueWithCookie("203.0.113.9", now, time.Hour)
	if err != nil {
		t.Fatalf("IssueWithCookie B: %v", err)
	}

	// Matching cookie succeeds across completely different IPs & address families.
	payload, err := manager.ValidateWithCookie(tokA, cookieA, true, "2001:db8:ffff::1", now.Add(time.Minute))
	if err != nil || payload.IP != "198.51.100.7" {
		t.Fatalf("cookie validation across IPv4->IPv6 failed: payload=%+v err=%v", payload, err)
	}

	// Same /24 without cookie succeeds (subnet fallback); IPv4-mapped IPv6 and different /24 checked cleanly.
	if _, err := manager.ValidateWithCookie(tokA, "", false, "198.51.100.250", now.Add(time.Minute)); err != nil {
		t.Fatalf("same /24 without cookie should succeed: %v", err)
	}
	if _, err := manager.ValidateWithCookie(tokA, "", false, "::ffff:198.51.100.250", now.Add(time.Minute)); err != nil {
		t.Fatalf("same IPv4-mapped IPv6 /24 without cookie should succeed: %v", err)
	}
	if _, err := manager.ValidateWithCookie(tokA, "", false, "198.51.101.7", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("different /24 without cookie err=%v, want ErrInvalidDemoToken", err)
	}

	// Present-but-empty cookie fails closed even from the exact same IP.
	if _, err := manager.ValidateWithCookie(tokA, "", true, "198.51.100.7", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("present empty cookie same IP err=%v, want ErrInvalidDemoToken", err)
	}

	// Mismatched or forged cookie fails closed EVEN from the exact same IP!
	if _, err := manager.ValidateWithCookie(tokA, cookieB, true, "198.51.100.7", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("mismatched cookie same IP err=%v, want ErrInvalidDemoToken", err)
	}
	if _, err := manager.ValidateWithCookie(tokB, cookieA, true, "203.0.113.9", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("mismatched cookie B same IP err=%v, want ErrInvalidDemoToken", err)
	}
	if _, err := manager.ValidateWithCookie(tokA, "forged.cookie", true, "198.51.100.7", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("forged cookie same IP err=%v, want ErrInvalidDemoToken", err)
	}

	// v1 token + cookie rejected; expired token/cookie rejected; invalid non-IP rejected.
	tokV1, _, err := manager.Issue("198.51.100.7", now, time.Hour)
	if err != nil {
		t.Fatalf("Issue v1: %v", err)
	}
	if _, err := manager.ValidateWithCookie(tokV1, cookieA, true, "198.51.100.7", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("v1 token + cookie err=%v, want ErrInvalidDemoToken", err)
	}
	if _, err := manager.ValidateWithCookie(tokA, cookieA, true, "2001:db8:ffff::1", now.Add(2*time.Hour)); err != ErrInvalidDemoToken {
		t.Fatalf("expired cookie err=%v, want ErrInvalidDemoToken", err)
	}
	if _, err := manager.ValidateWithCookie(tokA, "", false, "not-an-ip", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("non-ip client err=%v, want ErrInvalidDemoToken", err)
	}

	// Domain separation: token cannot substitute for cookie and cookie cannot substitute for token.
	if _, err := manager.ValidateWithCookie(tokA, tokA, true, "198.51.100.7", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("token used as cookie err=%v, want ErrInvalidDemoToken", err)
	}
	if _, err := manager.ValidateWithCookie(cookieB, cookieB, true, "203.0.113.9", now.Add(time.Minute)); err != ErrInvalidDemoToken {
		t.Fatalf("cookie used as token err=%v, want ErrInvalidDemoToken", err)
	}
}
