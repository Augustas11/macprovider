package ws_test

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/auth"
	"github.com/augstar/macprovider-coordinator/internal/config"
	providerws "github.com/augstar/macprovider-coordinator/internal/ws"
	gobwas "github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
)

// Idle tokenless sockets used to be able to fill the shared pre-login pool
// and lock out providers holding valid tokens (close 4429
// too_many_unauthenticated_connections). The shipped limits are 64 global
// slots and 4 per IP; these tests use 8 and 2 to keep socket counts low.
const (
	overflowGlobalSlots = 8
	overflowPerIP       = 2
)

type overflowHarness struct {
	url   string
	h     providerHarness
	store *auth.Store
	token string
	// clockOffset shifts the server clock so tests can step past the
	// per-provider re-dial interval without sleeping.
	clockOffset *atomic.Int64
}

func newOverflowHarness(t *testing.T) overflowHarness {
	t.Helper()
	store, err := auth.OpenStore(filepath.Join(t.TempDir(), "coordinator.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	_, token, err := store.IssueToken(context.Background(), "good-provider", "good")
	if err != nil {
		t.Fatal(err)
	}
	establishToken(t, store, "good-provider")
	offset := &atomic.Int64{}
	now := func() time.Time { return time.Now().UTC().Add(time.Duration(offset.Load())) }
	h := newProviderHarnessWithServerOptions(t, store, []providerws.Option{providerws.WithNow(now)}, func(cfg *config.Config) {
		cfg.WS.MaxUnauthenticatedConn = overflowGlobalSlots
		cfg.WS.MaxUnauthenticatedConnPerIP = overflowPerIP
		cfg.Auth.RequireProviderTokens = true
		cfg.Auth.AllowTokenlessProvisionalBootstrap = true
		cfg.Providers = nil
	})
	t.Cleanup(h.HTTP.Close)
	return overflowHarness{url: wsURL(h.HTTP.URL), h: h, store: store, token: token, clockOffset: offset}
}

// establishToken makes providerID's active token look like an established
// provider's: used, and created two days ago.
func establishToken(t *testing.T, store *auth.Store, providerID string) {
	t.Helper()
	old := time.Now().UTC().Add(-48 * time.Hour).Format(time.RFC3339)
	if _, err := store.DB().ExecContext(context.Background(),
		`UPDATE provider_tokens SET created_at = ?, last_used_at = ? WHERE provider_id = ? AND revoked_at IS NULL`,
		old, old, providerID); err != nil {
		t.Fatal(err)
	}
}

// fillUnauthPool opens overflowGlobalSlots idle tokenless sockets spread over
// distinct IPs so no per-IP cap trips, and waits until all are accounted.
func (o overflowHarness) fillUnauthPool(t *testing.T) {
	t.Helper()
	for i := 0; i < overflowGlobalSlots; i++ {
		hd := http.Header{"X-Real-IP": []string{fmt.Sprintf("203.0.113.%d", 1+i/overflowPerIP)}}
		c, _, _, err := gobwas.Dialer{Header: gobwas.HandshakeHeaderHTTP(hd)}.Dial(context.Background(), o.url)
		if err != nil {
			t.Fatalf("dial idle %d: %v", i, err)
		}
		t.Cleanup(func() { _ = c.Close() })
	}
	eventually(t, func() bool {
		return o.h.Provider.UnauthenticatedPerIPSnapshot() >= overflowGlobalSlots
	})
}

type overflowResult struct {
	ack    bool
	code   gobwas.StatusCode
	reason string
	other  string
}

// overflowDial opens a provider socket with the given bearer token and IP,
// optionally sends hello, and reports a hello_ack or the close frame.
func overflowDial(t *testing.T, url, token, ip string, hello map[string]any) (net.Conn, overflowResult) {
	t.Helper()
	hd := http.Header{"X-Real-IP": []string{ip}}
	if token != "" {
		hd.Set("Authorization", "Bearer "+token)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, br, _, err := gobwas.Dialer{Header: gobwas.HandshakeHeaderHTTP(hd)}.Dial(ctx, url)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	t.Cleanup(func() { _ = c.Close() })
	if hello == nil {
		return c, overflowResult{}
	}
	return c, overflowExchange(t, c, br, hello)
}

func overflowExchange(t *testing.T, c net.Conn, br *bufio.Reader, hello map[string]any) overflowResult {
	t.Helper()
	var reader io.Reader = c
	if br != nil && br.Buffered() > 0 {
		reader = io.MultiReader(br, c)
	}
	// A refusal may already be on the wire; a failed write is fine then.
	_ = wsutil.WriteClientText(c, mustJSON(hello))
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	for {
		frame, err := gobwas.ReadFrame(reader)
		if err != nil {
			return overflowResult{other: "read: " + err.Error()}
		}
		if frame.Header.Masked {
			gobwas.Cipher(frame.Payload, frame.Header.Mask, 0)
		}
		switch frame.Header.OpCode {
		case gobwas.OpClose:
			code, reason := gobwas.ParseCloseFrameData(frame.Payload)
			return overflowResult{code: code, reason: reason}
		case gobwas.OpText:
			var msg struct {
				Type string `json:"type"`
			}
			if err := json.Unmarshal(frame.Payload, &msg); err == nil && msg.Type == "hello_ack" {
				return overflowResult{ack: true}
			}
			return overflowResult{other: string(frame.Payload)}
		}
	}
}

func junkProviderToken() string { return strings.Repeat("ab", 32) }

// Repro: 16 IPs x 4 idle sockets fill the shared pool, then a provider with a
// valid token still connects.
func TestProviderValidTokenConnectsWhenUnauthPoolFull(t *testing.T) {
	o := newOverflowHarness(t)
	o.fillUnauthPool(t)

	_, res := overflowDial(t, o.url, o.token, "198.51.100.10", validHello("good-provider"))
	if !res.ack {
		t.Fatalf("valid-token provider under idle flood: got %+v, want hello_ack", res)
	}
}

// A forged token of the right shape, a malformed token and no token all stay
// refused under the same flood, before any write-transaction store work, and
// do not leak overflow slots.
func TestProviderJunkTokenGetsNoBypassWhenUnauthPoolFull(t *testing.T) {
	o := newOverflowHarness(t)
	o.fillUnauthPool(t)

	cases := []struct{ name, token string }{
		{"forged_well_formed", junkProviderToken()},
		{"malformed", "garbage-token"},
		{"uppercase_hex", strings.ToUpper(o.token)},
		{"tokenless", ""},
	}
	for i, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ip := fmt.Sprintf("198.51.100.%d", 20+i)
			_, res := overflowDial(t, o.url, tc.token, ip, validHello("good-provider"))
			if res.ack || res.code != providerws.ClosePoolFull || res.reason != "too_many_unauthenticated_connections" {
				t.Fatalf("got %+v, want pool-full close", res)
			}
		})
	}

	// More forged attempts than the overflow pool has slots: each releases
	// its slot, so the valid provider still gets in afterwards.
	for i := 0; i < 10; i++ {
		_, res := overflowDial(t, o.url, junkProviderToken(), fmt.Sprintf("198.51.100.%d", 40+i%2), validHello("good-provider"))
		if res.ack {
			t.Fatalf("forged token %d was admitted", i)
		}
	}
	_, res := overflowDial(t, o.url, o.token, "198.51.100.42", validHello("good-provider"))
	if !res.ack {
		t.Fatalf("valid-token provider after forged attempts: got %+v, want hello_ack", res)
	}
}

// Tokens anyone can mint through tokenless provisional bootstrap get no
// overflow slot, even after they have been used once; an established token
// still does.
func TestProviderProvisionalTokenGetsNoOverflowSlot(t *testing.T) {
	o := newOverflowHarness(t)
	ctx := context.Background()
	_, fresh, err := o.store.IssueSelfServeToken(ctx, "fresh-provider", "fresh", "", auth.ReferralPolicy{})
	if err != nil {
		t.Fatal(err)
	}
	_, used, err := o.store.IssueSelfServeToken(ctx, "used-provider", "used", "", auth.ReferralPolicy{})
	if err != nil {
		t.Fatal(err)
	}
	if err := o.store.MarkTokenUsed(ctx, used); err != nil {
		t.Fatal(err)
	}
	o.fillUnauthPool(t)

	for i, tc := range []struct{ name, token, providerID string }{
		{"fresh_self_minted", fresh, "fresh-provider"},
		{"used_but_new", used, "used-provider"},
	} {
		_, res := overflowDial(t, o.url, tc.token, fmt.Sprintf("198.51.100.%d", 70+i), validHello(tc.providerID))
		if res.ack || res.code != providerws.ClosePoolFull || res.reason != "too_many_unauthenticated_connections" {
			t.Fatalf("%s: got %+v, want pool-full close", tc.name, res)
		}
	}
	_, res := overflowDial(t, o.url, o.token, "198.51.100.72", validHello("good-provider"))
	if !res.ack {
		t.Fatalf("established token: got %+v, want hello_ack", res)
	}
}

// One provider ID holds at most one overflow slot and gets at most one
// overflow admission per 30 s, so a re-dial loop cannot hold the pool.
func TestProviderOverflowRedialIsThrottledPerProvider(t *testing.T) {
	o := newOverflowHarness(t)
	o.fillUnauthPool(t)

	idle, _ := overflowDial(t, o.url, o.token, "198.51.100.50", nil)
	// The handler checks the token after the upgrade returns; give it time
	// to take the overflow slot before the second dial.
	time.Sleep(200 * time.Millisecond)
	_, res := overflowDial(t, o.url, o.token, "198.51.100.51", validHello("good-provider"))
	if res.ack || res.code != providerws.ClosePoolFull || res.reason != "too_many_unauthenticated_connections" {
		t.Fatalf("second overflow socket for the same provider: got %+v, want pool-full close", res)
	}
	_ = idle.Close()
	// The held slot is gone, but the re-dial interval has not passed.
	time.Sleep(200 * time.Millisecond)
	_, res = overflowDial(t, o.url, o.token, "198.51.100.52", validHello("good-provider"))
	if res.ack || res.code != providerws.ClosePoolFull {
		t.Fatalf("re-dial inside 30 s: got %+v, want pool-full close", res)
	}
	o.clockOffset.Store(int64(31 * time.Second))
	_, res = overflowDial(t, o.url, o.token, "198.51.100.53", validHello("good-provider"))
	if !res.ack {
		t.Fatalf("re-dial after 30 s: got %+v, want hello_ack", res)
	}
}

// An overflow-admitted socket that sends no hello is closed after the short
// pre-hello deadline, releasing its slot.
func TestProviderOverflowPreHelloDeadline(t *testing.T) {
	o := newOverflowHarness(t)
	o.fillUnauthPool(t)

	c, _ := overflowDial(t, o.url, o.token, "198.51.100.55", nil)
	start := time.Now()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	for {
		frame, err := gobwas.ReadFrame(c)
		if err != nil || frame.Header.OpCode == gobwas.OpClose {
			break
		}
	}
	if elapsed := time.Since(start); elapsed > 6*time.Second {
		t.Fatalf("idle overflow socket closed after %v, want about 3 s", elapsed)
	}
}

// With room in the shared pool nothing changes: a valid token connects, a
// forged one is refused with invalid_token, and per-IP limits still apply.
func TestProviderUnauthPoolNotFullBehaviourUnchanged(t *testing.T) {
	o := newOverflowHarness(t)

	_, res := overflowDial(t, o.url, o.token, "198.51.100.60", validHello("good-provider"))
	if !res.ack {
		t.Fatalf("valid token, pool not full: got %+v, want hello_ack", res)
	}
	_, res = overflowDial(t, o.url, junkProviderToken(), "198.51.100.61", validHello("good-provider"))
	if res.ack || res.code != providerws.CloseInvalidToken || res.reason != "invalid_token" {
		t.Fatalf("forged token, pool not full: got %+v, want invalid_token", res)
	}

	for i := 0; i < overflowPerIP; i++ {
		overflowDial(t, o.url, "", "198.51.100.62", nil)
	}
	eventually(t, func() bool {
		return o.h.Provider.UnauthenticatedPerIPSnapshot() >= overflowPerIP
	})
	_, res = overflowDial(t, o.url, o.token, "198.51.100.62", validHello("good-provider"))
	if res.ack || res.code != providerws.ClosePoolFull || res.reason != "too_many_unauthenticated_connections_per_ip" {
		t.Fatalf("valid token over per-IP cap: got %+v, want per-IP close", res)
	}
}

// The short overflow deadline bounds the whole handshake: a v2 provider that
// sends its auth_request and then stalls before the proof is still closed
// about 3 s after admission, not after the normal handshake timeout.
func TestProviderOverflowDeadlineCoversV2Handshake(t *testing.T) {
	o := newOverflowHarness(t)
	o.fillUnauthPool(t)

	start := time.Now()
	c, _ := overflowDial(t, o.url, o.token, "198.51.100.56", nil)
	if err := wsutil.WriteClientText(c, mustJSON(validAuthInitialWithFreshKey(t, "good-provider"))); err != nil {
		t.Fatalf("write auth_request: %v", err)
	}
	_ = c.SetReadDeadline(time.Now().Add(15 * time.Second))
	for {
		frame, err := gobwas.ReadFrame(c)
		if err != nil || frame.Header.OpCode == gobwas.OpClose {
			break
		}
	}
	if elapsed := time.Since(start); elapsed > 6*time.Second {
		t.Fatalf("stalled v2 overflow handshake closed after %v, want about 3 s", elapsed)
	}
}
