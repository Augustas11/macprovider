package auth

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
	"time"
)

const (
	// DemoCookieName carries the signed HttpOnly demo-session binding cookie
	// so browser sessions survive edge proxy / CDN egress IP changes.
	DemoCookieName = "mp_demo_session"

	demoCookieHMACPrefix = "demo-cookie-v1:"
)

var ErrInvalidDemoToken = errors.New("invalid demo token")

type DemoManager struct {
	secret []byte
}

type DemoPayload struct {
	Version int    `json:"v"`
	SID     string `json:"sid,omitempty"`
	IP      string `json:"ip"`
	Issued  int64  `json:"iat"`
	Expires int64  `json:"exp"`
}

type demoCookiePayload struct {
	Version int    `json:"v"`
	SID     string `json:"sid"`
	Expires int64  `json:"exp"`
}

func NewDemoManager(secret string) DemoManager {
	return DemoManager{secret: []byte(secret)}
}

func (m DemoManager) Issue(clientIP string, now time.Time, ttl time.Duration) (string, time.Time, error) {
	token, _, expires, err := m.IssueWithCookie(clientIP, now, ttl)
	return token, expires, err
}

func (m DemoManager) IssueWithCookie(clientIP string, now time.Time, ttl time.Duration) (string, string, time.Time, error) {
	if ttl <= 0 || ttl > 24*time.Hour {
		ttl = 24 * time.Hour
	}
	var sidBytes [16]byte
	if _, err := rand.Read(sidBytes[:]); err != nil {
		return "", "", time.Time{}, err
	}
	sid := hex.EncodeToString(sidBytes[:])
	expires := now.UTC().Add(ttl)

	payload := DemoPayload{
		Version: 2,
		SID:     sid,
		IP:      normalizeDemoIP(clientIP),
		Issued:  now.UTC().Unix(),
		Expires: expires.Unix(),
	}
	payloadBytes, err := json.Marshal(payload)
	if err != nil {
		return "", "", time.Time{}, err
	}
	encodedPayload := base64.RawURLEncoding.EncodeToString(payloadBytes)
	sig := m.sign([]byte(encodedPayload))
	token := encodedPayload + "." + base64.RawURLEncoding.EncodeToString(sig)

	cPayload := demoCookiePayload{
		Version: 2,
		SID:     sid,
		Expires: expires.Unix(),
	}
	cookieBytes, err := json.Marshal(cPayload)
	if err != nil {
		return "", "", time.Time{}, err
	}
	encodedCookie := base64.RawURLEncoding.EncodeToString(cookieBytes)
	cookieSig := m.signCookie([]byte(encodedCookie))
	cookieValue := encodedCookie + "." + base64.RawURLEncoding.EncodeToString(cookieSig)
	return token, cookieValue, expires, nil
}

func (m DemoManager) Validate(token, clientIP string, now time.Time) (DemoPayload, error) {
	return m.ValidateWithCookie(token, "", false, clientIP, now)
}

func (m DemoManager) ValidateWithCookie(token, cookieValue string, cookiePresent bool, clientIP string, now time.Time) (DemoPayload, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 2 {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	expected := m.sign([]byte(parts[0]))
	got, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil || !hmac.Equal(expected, got) {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	var payload DemoPayload
	if err := json.Unmarshal(payloadBytes, &payload); err != nil {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	nowUnix := now.UTC().Unix()
	if (payload.Version != 1 && payload.Version != 2) || nowUnix >= payload.Expires {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	if payload.Version == 2 && payload.SID == "" {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	if cookiePresent || cookieValue != "" {
		// Fail closed whenever a cookie is supplied: never fall back to IP.
		if err := m.validateCookieBinding(cookieValue, payload, nowUnix); err != nil {
			return DemoPayload{}, ErrInvalidDemoToken
		}
		return payload, nil
	}
	tokenSubnet := demoSubnet(payload.IP)
	reqSubnet := demoSubnet(clientIP)
	if tokenSubnet == "" || reqSubnet == "" || tokenSubnet != reqSubnet {
		return DemoPayload{}, ErrInvalidDemoToken
	}
	return payload, nil
}

func (m DemoManager) validateCookieBinding(cookieValue string, payload DemoPayload, nowUnix int64) error {
	if payload.Version != 2 || payload.SID == "" {
		return ErrInvalidDemoToken
	}
	parts := strings.Split(cookieValue, ".")
	if len(parts) != 2 {
		return ErrInvalidDemoToken
	}
	expected := m.signCookie([]byte(parts[0]))
	got, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil || !hmac.Equal(expected, got) {
		return ErrInvalidDemoToken
	}
	cookieBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return ErrInvalidDemoToken
	}
	var cPayload demoCookiePayload
	if err := json.Unmarshal(cookieBytes, &cPayload); err != nil {
		return ErrInvalidDemoToken
	}
	if cPayload.Version != 2 || cPayload.SID == "" || nowUnix >= cPayload.Expires {
		return ErrInvalidDemoToken
	}
	if !hmac.Equal([]byte(cPayload.SID), []byte(payload.SID)) {
		return ErrInvalidDemoToken
	}
	return nil
}

func (m DemoManager) sign(payload []byte) []byte {
	mac := hmac.New(sha256.New, m.secret)
	_, _ = mac.Write(payload)
	return mac.Sum(nil)
}

func (m DemoManager) signCookie(payload []byte) []byte {
	mac := hmac.New(sha256.New, m.secret)
	_, _ = mac.Write([]byte(demoCookieHMACPrefix))
	_, _ = mac.Write(payload)
	return mac.Sum(nil)
}

func normalizeDemoIP(raw string) string {
	addr, err := netip.ParseAddr(strings.TrimSpace(raw))
	if err != nil {
		return raw
	}
	addr = addr.Unmap()
	if addr.Is4() {
		return addr.String()
	}
	return netip.PrefixFrom(addr, 64).Masked().String()
}

func demoSubnet(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if pfx, err := netip.ParsePrefix(trimmed); err == nil {
		return pfx.Masked().String()
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil {
		return ""
	}
	addr = addr.Unmap()
	if addr.Is4() {
		return netip.PrefixFrom(addr, 24).Masked().String()
	}
	return netip.PrefixFrom(addr, 64).Masked().String()
}
