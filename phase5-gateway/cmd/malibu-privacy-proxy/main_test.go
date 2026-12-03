package main

import (
	"bufio"
	"bytes"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/augstar/macprovider-relayblind"
)

func TestMalibuPrivacyProxyStreamsFramesIncrementally(t *testing.T) {
	const chat, done = "/v1/chat/completions", "data: [DONE]\n\n"
	for _, tc := range []streamCase{
		{name: "caller reads to EOF", path: chat, terminal: done},
		{name: "caller hangs up at [DONE]", path: chat, terminal: done, hangUpAt: "data: [DONE]"},
		{name: "caller hangs up at message_stop", path: "/v1/messages", terminal: "event: message_stop\ndata: {}\n\n", hangUpAt: "event: message_stop"},
		{name: "caller hangs up at response.completed", path: "/v1/responses", terminal: "event: response.completed\ndata: {}\n\n" + done, hangUpAt: "event: response.completed"},
		{name: "provider reports an error", path: chat, terminal: done, status: "error"},
		{name: "relay adds a frame after final", path: chat, terminal: done, extraFrame: true},
		{name: "caller leaves mid-reply", path: chat, terminal: done, leaveEarly: true},
	} {
		t.Run(tc.name, func(t *testing.T) { testStreamThroughProxy(t, tc) })
	}
}

type streamCase struct {
	name, path string
	terminal   string // the provider's encrypted end of reply
	hangUpAt   string // line at which the caller closes; empty reads to EOF
	status     string // final frame status; empty means complete
	leaveEarly bool   // caller closes after the first frame
	extraFrame bool   // relay repeats a frame after the final one
}

// testStreamThroughProxy also checks that the proxy keeps the upstream request
// open until the relay ends it. The coordinator records the provider's end
// frame last; a proxy that closes early turns a delivered reply into a
// disconnect.
func testStreamThroughProxy(t *testing.T, tc streamCase) {
	now := time.Now().UTC().Truncate(time.Second)
	dirPub, dirPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	idPub, idPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	provX25519, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	keyRec, err := relayblind.NewSignedKeyRecordForFamilies(
		provX25519.PublicKey().Bytes(),
		idPriv,
		[]string{"test-model"},
		[]string{relayblind.EndpointChatCompletions, relayblind.EndpointMessages, relayblind.EndpointResponses},
		uint64(relayblind.MaxEncryptedRequestBytes),
		now.Add(-60*time.Second),
		now.Add(1800*time.Second),
	)
	if err != nil {
		t.Fatal(err)
	}
	att := relayblind.PrivacyKeyAttestation{
		Version:         relayblind.PrivacyKeyAttestationVersion,
		KeyRecordDigest: keyRec.KeyRecordDigest,
		PrivacyClass:    relayblind.PrivacyClassV1,
		Assurance:       relayblind.PrivacyAssurance,
		BinaryVersion:   "1.8.304",
		CodeCDHash:      strings.Repeat("a", 40),
		NotBeforeUnix:   keyRec.NotBeforeUnix,
		ExpiresAtUnix:   keyRec.ExpiresAtUnix,
	}
	attFraming, err := att.Framing()
	if err != nil {
		t.Fatal(err)
	}
	attSig := base64.RawURLEncoding.EncodeToString(ed25519.Sign(idPriv, attFraming))
	seFP := sha256.Sum256([]byte("se-pub"))
	dirBytes, err := relayblind.SignIdentityDirectory(relayblind.IdentityDirectory{
		Version:       relayblind.IdentityDirectoryVersion,
		PrivacyClass:  relayblind.PrivacyClassV1,
		IssuedAtUnix:  now.Unix() - 10,
		ExpiresAtUnix: now.Unix() + 300,
		Entries: []relayblind.IdentityDirectoryEntry{{
			IdentityPublicKey:      base64.RawURLEncoding.EncodeToString(idPub),
			Fingerprint:            relayblind.PublicKeyFingerprint(idPub),
			SEPublicKeyFingerprint: base64.RawURLEncoding.EncodeToString(seFP[:]),
			Source:                 relayblind.IdentityDirectorySourceEnrolled,
			EnrolledAtUnix:         now.Unix() - 60,
		}},
	}, dirPriv)
	if err != nil {
		t.Fatal(err)
	}

	// Gate channel proves frame 0 is released to caller BEFORE frame 1 is sent by upstream!
	releaseSecondFrame := make(chan struct{})
	upstreamCut := make(chan bool, 1)
	var seenPaddedBytes int64
	var seenDecryptedPrompt string

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/privacy-class/directory":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write(dirBytes)
		case "/v1/relay-blind/route-reservations":
			if r.Header.Get(relayblind.PrivacyAssuranceRequiredHeader) != relayblind.PrivacyAssuranceCodeBound {
				t.Errorf("missing code_bound_attested requirement header")
			}
			body, _ := io.ReadAll(r.Body)
			req, err := relayblind.ParseReservationRequest(body)
			if err != nil {
				t.Errorf("ParseReservationRequest: %v", err)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			seenPaddedBytes = req.EncryptedRequestBytes
			provBind := make([]byte, 32)
			buyerBind := make([]byte, 32)
			_, _ = rand.Read(provBind)
			_, _ = rand.Read(buyerBind)
			res := relayblind.ReservationResponse{
				Version:                        relayblind.PrivacyReservationVersion,
				ProviderBinding:                base64.RawURLEncoding.EncodeToString(provBind),
				BuyerBinding:                   base64.RawURLEncoding.EncodeToString(buyerBind),
				KeyRecordDigest:                keyRec.KeyRecordDigest,
				KeyRecord:                      keyRec,
				KID:                            keyRec.KID,
				EndpointFamily:                 req.EndpointFamily,
				Model:                          req.Model,
				ProviderModel:                  req.Model,
				Stream:                         req.Stream,
				MaxEncryptedRequestBytes:       relayblind.MaxEncryptedRequestBytes,
				MaxOutputTokens:                req.MaxOutputTokens,
				InputTokenUpperBound:           req.InputTokenUpperBound,
				ReservationTokenCap:            req.InputTokenUpperBound + req.MaxOutputTokens,
				ExpiresAtUnix:                  now.Unix() + 30,
				CachePolicy:                    "no-store",
				FailoverPolicy:                 "disabled",
				PrivacyClass:                   relayblind.PrivacyClassV1,
				PrivacyAssurance:               relayblind.PrivacyAssuranceCodeBound,
				PrivacyKeyAttestation:          &att,
				PrivacyKeyAttestationSignature: attSig,
				PrivacyPostureVerifiedAtUnix:   now.Unix() - 5,
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(res)
		case tc.path:
			rawEnv, _ := io.ReadAll(r.Body)
			env, err := relayblind.ParseEnvelope(rawEnv)
			if err != nil {
				t.Errorf("ParseEnvelope: %v", err)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			plainReq, err := env.Decrypt(provX25519.Bytes())
			if err != nil {
				t.Errorf("Decrypt: %v", err)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			seenDecryptedPrompt = string(plainReq)
			digestSum := sha256.Sum256(rawEnv)
			envDigest := base64.RawURLEncoding.EncodeToString(digestSum[:])
			buyerPubBytes, _ := base64.RawURLEncoding.DecodeString(env.BuyerEphemeralPublicKey)
			buyerPub, _ := ecdh.X25519().NewPublicKey(buyerPubBytes)
			shared, _ := provX25519.ECDH(buyerPub)
			aad, _ := env.AAD()
			respKeys, err := relayblind.DeriveResponseKeys(shared, aad)
			if err != nil {
				t.Errorf("DeriveProviderResponseKeys: %v", err)
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			w.Header().Set("Content-Type", "text/event-stream")
			w.Header().Set(privacyClassHeader, relayblind.PrivacyClassV1)
			w.Header().Set(privacyAssuranceHeader, relayblind.PrivacyAssuranceCodeBound)
			w.Header().Set(privacyResponseEncryptionHeader, relayblind.PrivacyResponseEncryption)
			w.WriteHeader(http.StatusOK)
			flusher := w.(http.Flusher)

			// Emit padded frame 0 immediately.
			p0, _ := relayblind.PadResponsePayload([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n"), relayblind.MaxEncryptedRequestBytes)
			f0, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, true, 0, false, p0)
			b0, _ := json.Marshal(f0)
			_, _ = w.Write([]byte("data: " + string(b0) + "\n\n"))
			flusher.Flush()

			// Wait until caller confirms it already received frame 0!
			select {
			case <-releaseSecondFrame:
			case <-r.Context().Done():
				upstreamCut <- true
				return
			}

			p1, _ := relayblind.PadResponsePayload([]byte("data: {\"choices\":[{\"delta\":{\"content\":\" world\"}}]}\n\n"+tc.terminal), relayblind.MaxEncryptedRequestBytes)
			f1, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, true, 1, false, p1)
			b1, _ := json.Marshal(f1)
			_, _ = w.Write([]byte("data: " + string(b1) + "\n\n"))
			flusher.Flush()

			// A caller that already saw the terminal event would hang up here.
			select {
			case <-r.Context().Done():
				upstreamCut <- true
				return
			case <-time.After(200 * time.Millisecond):
			}

			status := tc.status
			if status == "" {
				status = "complete"
			}
			finalPlain, _ := json.Marshal(relayblind.PrivacyFinal{
				Version:          relayblind.PrivacyFinalVersion,
				Status:           status,
				PromptTokens:     5,
				CompletionTokens: 2,
			})
			pf, _ := relayblind.PadResponsePayload(finalPlain, relayblind.MaxEncryptedRequestBytes)
			ff, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, true, 2, true, pf)
			bf, _ := json.Marshal(ff)
			_, _ = w.Write([]byte("data: " + string(bf) + "\n\n"))
			if tc.extraFrame {
				_, _ = w.Write([]byte("data: " + string(b1) + "\n\n"))
			}
			_, _ = w.Write([]byte("data: [DONE]\n\n"))
			flusher.Flush()
			select {
			case <-r.Context().Done():
				upstreamCut <- true
			case <-time.After(500 * time.Millisecond):
				upstreamCut <- false
			}
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer upstream.Close()

	proxy, err := newPrivacyProxy(proxyConfig{
		UpstreamBaseURL:    upstream.URL,
		APIKey:             "mp_test_key",
		DirectoryPublicKey: dirPub,
		Now:                func() time.Time { return now },
	})
	if err != nil {
		t.Fatal(err)
	}
	sidecar := httptest.NewServer(proxy.Handler())
	defer sidecar.Close()

	reqBody := `{"model":"test-model","stream":true,"max_tokens":16,"messages":[{"role":"user","content":"secret canary"}]}`
	resp, err := http.Post(sidecar.URL+tc.path, "application/json", strings.NewReader(reqBody))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(resp.Body)
		t.Fatalf("status=%d body=%s", resp.StatusCode, string(b))
	}

	scanner := bufio.NewScanner(resp.Body)
	var firstLine string
	for scanner.Scan() {
		if line := scanner.Text(); strings.HasPrefix(line, "data:") {
			firstLine = line
			break
		}
	}
	if !strings.Contains(firstLine, "Hello") {
		t.Fatalf("expected frame 0 immediately before upstream finished, got %q", firstLine)
	}
	if tc.leaveEarly {
		_ = resp.Body.Close()
		select {
		case <-upstreamCut:
		case <-time.After(5 * time.Second):
			close(releaseSecondFrame)
			t.Fatal("upstream request outlived a caller that left mid-reply")
		}
		return
	}
	// Now unblock frame 1 and final frame!
	close(releaseSecondFrame)

	var rest bytes.Buffer
	for scanner.Scan() {
		rest.WriteString(scanner.Text())
		rest.WriteByte('\n')
		if tc.hangUpAt != "" && scanner.Text() == tc.hangUpAt {
			_ = resp.Body.Close()
			break
		}
	}
	if cut := <-upstreamCut; cut && !tc.extraFrame {
		t.Fatal("proxy closed the upstream request before the coordinator ended it")
	}
	if !strings.Contains(rest.String(), " world") || !strings.Contains(rest.String(), tc.hangUpAt) {
		t.Fatalf("expected second frame and terminal event, got %q", rest.String())
	}
	if n := strings.Count(rest.String(), "[DONE]"); tc.hangUpAt == "" && n != 1 {
		t.Fatalf("caller saw %d [DONE] markers, want 1", n)
	}
	if failed := strings.Contains(rest.String(), "privacy_stream_verification_failed"); failed != (tc.status == "error" || tc.extraFrame) {
		t.Fatalf("verification error reported = %v, got %q", failed, rest.String())
	}
	// Verify request was padded to a power-of-two bucket (256 bytes) and decrypted cleanly.
	if seenPaddedBytes != 256 {
		t.Fatalf("encrypted_request_bytes=%d, want 256 (power-of-two bucket)", seenPaddedBytes)
	}
	if seenDecryptedPrompt != reqBody {
		t.Fatalf("decrypted prompt=%q want %q", seenDecryptedPrompt, reqBody)
	}
}

// isGatewayAcceptedUUIDv4 mirrors phase5-gateway/internal/router.isUUIDLike so
// tests catch any X-Request-ID format the gateway middleware would replace.
func isGatewayAcceptedUUIDv4(v string) bool {
	if len(v) != 36 {
		return false
	}
	for i, ch := range v {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if ch != '-' {
				return false
			}
			continue
		}
		if (ch < '0' || ch > '9') && (ch < 'a' || ch > 'f') && (ch < 'A' || ch > 'F') {
			return false
		}
	}
	if v[14] != '4' {
		return false
	}
	variant := v[19]
	return variant == '8' || variant == '9' || variant == 'a' || variant == 'b' || variant == 'A' || variant == 'B'
}

func TestMalibuPrivacyProxySetsMatchingUUIDv4RequestID(t *testing.T) {
	now := time.Now().UTC().Truncate(time.Second)
	dirPub, dirPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	idPub, idPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	provX25519, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	keyRec, err := relayblind.NewSignedKeyRecord(
		provX25519.PublicKey().Bytes(),
		idPriv,
		[]string{"test-model"},
		uint64(relayblind.MaxEncryptedRequestBytes),
		now.Add(-60*time.Second),
		now.Add(1800*time.Second),
	)
	if err != nil {
		t.Fatal(err)
	}
	att := relayblind.PrivacyKeyAttestation{
		Version:         relayblind.PrivacyKeyAttestationVersion,
		KeyRecordDigest: keyRec.KeyRecordDigest,
		PrivacyClass:    relayblind.PrivacyClassV1,
		Assurance:       relayblind.PrivacyAssurance,
		BinaryVersion:   "1.8.305",
		CodeCDHash:      strings.Repeat("a", 40),
		NotBeforeUnix:   keyRec.NotBeforeUnix,
		ExpiresAtUnix:   keyRec.ExpiresAtUnix,
	}
	attFraming, err := att.Framing()
	if err != nil {
		t.Fatal(err)
	}
	attSig := base64.RawURLEncoding.EncodeToString(ed25519.Sign(idPriv, attFraming))
	seFP := sha256.Sum256([]byte("se-pub"))
	dirBytes, err := relayblind.SignIdentityDirectory(relayblind.IdentityDirectory{
		Version:       relayblind.IdentityDirectoryVersion,
		PrivacyClass:  relayblind.PrivacyClassV1,
		IssuedAtUnix:  now.Unix() - 10,
		ExpiresAtUnix: now.Unix() + 300,
		Entries: []relayblind.IdentityDirectoryEntry{{
			IdentityPublicKey:      base64.RawURLEncoding.EncodeToString(idPub),
			Fingerprint:            relayblind.PublicKeyFingerprint(idPub),
			SEPublicKeyFingerprint: base64.RawURLEncoding.EncodeToString(seFP[:]),
			Source:                 relayblind.IdentityDirectorySourceEnrolled,
			EnrolledAtUnix:         now.Unix() - 60,
		}},
	}, dirPriv)
	if err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		name   string
		stream bool
	}{
		{name: "non_streaming", stream: false},
		{name: "streaming", stream: true},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var (
				seenReserveReqID string
				seenHeaderReqID  string
				seenEnvReqID     string
				seenPrivacyMode  string
				seenPrivacyClass string
			)

			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/v1/privacy-class/directory":
					w.Header().Set("Content-Type", "application/json")
					_, _ = w.Write(dirBytes)
				case "/v1/relay-blind/route-reservations":
					seenReserveReqID = r.Header.Get("X-Request-ID")
					body, _ := io.ReadAll(r.Body)
					req, err := relayblind.ParseReservationRequest(body)
					if err != nil {
						t.Errorf("ParseReservationRequest: %v", err)
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					provBind := make([]byte, 32)
					buyerBind := make([]byte, 32)
					_, _ = rand.Read(provBind)
					_, _ = rand.Read(buyerBind)
					res := relayblind.ReservationResponse{
						Version:                        relayblind.PrivacyReservationVersion,
						ProviderBinding:                base64.RawURLEncoding.EncodeToString(provBind),
						BuyerBinding:                   base64.RawURLEncoding.EncodeToString(buyerBind),
						KeyRecordDigest:                keyRec.KeyRecordDigest,
						KeyRecord:                      keyRec,
						KID:                            keyRec.KID,
						EndpointFamily:                 req.EndpointFamily,
						Model:                          req.Model,
						ProviderModel:                  req.Model,
						Stream:                         req.Stream,
						MaxEncryptedRequestBytes:       relayblind.MaxEncryptedRequestBytes,
						MaxOutputTokens:                req.MaxOutputTokens,
						InputTokenUpperBound:           req.InputTokenUpperBound,
						ReservationTokenCap:            req.InputTokenUpperBound + req.MaxOutputTokens,
						ExpiresAtUnix:                  now.Unix() + 30,
						CachePolicy:                    "no-store",
						FailoverPolicy:                 "disabled",
						PrivacyClass:                   relayblind.PrivacyClassV1,
						PrivacyAssurance:               relayblind.PrivacyAssuranceCodeBound,
						PrivacyKeyAttestation:          &att,
						PrivacyKeyAttestationSignature: attSig,
						PrivacyPostureVerifiedAtUnix:   now.Unix() - 5,
					}
					w.Header().Set("Content-Type", "application/json")
					_ = json.NewEncoder(w).Encode(res)
				case "/v1/chat/completions":
					seenHeaderReqID = r.Header.Get("X-Request-ID")
					seenPrivacyMode = r.Header.Get(privacyModeHeader)
					seenPrivacyClass = r.Header.Get(privacyClassHeader)
					rawEnv, _ := io.ReadAll(r.Body)
					env, err := relayblind.ParseEnvelope(rawEnv)
					if err != nil {
						t.Errorf("ParseEnvelope: %v", err)
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					seenEnvReqID = env.RequestID
					// Mirror the gateway's middleware + dispatchRelayBlindChat check.
					if !isGatewayAcceptedUUIDv4(seenHeaderReqID) || seenEnvReqID != seenHeaderReqID {
						w.WriteHeader(http.StatusBadRequest)
						_, _ = w.Write([]byte(`{"error":{"code":"relay_blind_envelope_invalid","message":"Envelope request ID must match X-Request-ID"}}`))
						return
					}
					digestSum := sha256.Sum256(rawEnv)
					envDigest := base64.RawURLEncoding.EncodeToString(digestSum[:])
					buyerPubBytes, _ := base64.RawURLEncoding.DecodeString(env.BuyerEphemeralPublicKey)
					buyerPub, _ := ecdh.X25519().NewPublicKey(buyerPubBytes)
					shared, _ := provX25519.ECDH(buyerPub)
					aad, _ := env.AAD()
					respKeys, err := relayblind.DeriveResponseKeys(shared, aad)
					if err != nil {
						t.Errorf("DeriveResponseKeys: %v", err)
						w.WriteHeader(http.StatusInternalServerError)
						return
					}
					w.Header().Set(privacyClassHeader, relayblind.PrivacyClassV1)
					w.Header().Set(privacyAssuranceHeader, relayblind.PrivacyAssuranceCodeBound)
					w.Header().Set(privacyResponseEncryptionHeader, relayblind.PrivacyResponseEncryption)

					finalPlain, _ := json.Marshal(relayblind.PrivacyFinal{
						Version:          relayblind.PrivacyFinalVersion,
						Status:           "complete",
						PromptTokens:     4,
						CompletionTokens: 1,
					})
					pf, _ := relayblind.PadResponsePayload(finalPlain, relayblind.MaxEncryptedRequestBytes)

					if tc.stream {
						w.Header().Set("Content-Type", "text/event-stream")
						w.WriteHeader(http.StatusOK)
						p0, _ := relayblind.PadResponsePayload([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n"), relayblind.MaxEncryptedRequestBytes)
						f0, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, true, 0, false, p0)
						ff, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, true, 1, true, pf)
						b0, _ := json.Marshal(f0)
						bf, _ := json.Marshal(ff)
						_, _ = w.Write([]byte("data: " + string(b0) + "\n\n"))
						_, _ = w.Write([]byte("data: " + string(bf) + "\n\n"))
						_, _ = w.Write([]byte("data: [DONE]\n\n"))
						return
					}

					w.Header().Set("Content-Type", "application/json")
					w.WriteHeader(http.StatusOK)
					p0, _ := relayblind.PadResponsePayload([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`), relayblind.MaxEncryptedRequestBytes)
					f0, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, false, 0, false, p0)
					ff, _ := relayblind.SealFrame(respKeys, envDigest, env.KID, env.RequestID, false, 1, true, pf)
					_ = json.NewEncoder(w).Encode(map[string]any{"frames": []relayblind.PrivacyFrame{f0, ff}})
				default:
					w.WriteHeader(http.StatusNotFound)
				}
			}))
			defer upstream.Close()

			proxy, err := newPrivacyProxy(proxyConfig{
				UpstreamBaseURL:    upstream.URL,
				APIKey:             "mp_test_key",
				DirectoryPublicKey: dirPub,
				Now:                func() time.Time { return now },
			})
			if err != nil {
				t.Fatal(err)
			}
			sidecar := httptest.NewServer(proxy.Handler())
			defer sidecar.Close()

			reqBody := `{"model":"test-model","stream":false,"messages":[{"role":"user","content":"ping"}]}`
			if tc.stream {
				reqBody = `{"model":"test-model","stream":true,"messages":[{"role":"user","content":"ping"}]}`
			}
			resp, err := http.Post(sidecar.URL+"/v1/chat/completions", "application/json", strings.NewReader(reqBody))
			if err != nil {
				t.Fatal(err)
			}
			defer resp.Body.Close()
			respBytes, err := io.ReadAll(resp.Body)
			if err != nil {
				t.Fatal(err)
			}
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("status=%d body=%s", resp.StatusCode, string(respBytes))
			}
			if !strings.Contains(string(respBytes), `"ok"`) {
				t.Fatalf("unexpected decrypted response body: %s", string(respBytes))
			}
			if !isGatewayAcceptedUUIDv4(seenReserveReqID) {
				t.Fatalf("reservation X-Request-ID=%q is not a gateway-accepted UUIDv4", seenReserveReqID)
			}
			if !isGatewayAcceptedUUIDv4(seenHeaderReqID) {
				t.Fatalf("inference X-Request-ID=%q is not a gateway-accepted UUIDv4", seenHeaderReqID)
			}
			if seenHeaderReqID != seenEnvReqID {
				t.Fatalf("X-Request-ID=%q does not match envelope request_id=%q", seenHeaderReqID, seenEnvReqID)
			}
			if seenReserveReqID == seenHeaderReqID {
				t.Fatalf("reservation and inference reused the same X-Request-ID %q", seenHeaderReqID)
			}
			if seenPrivacyMode != "relay_blind_required" {
				t.Fatalf("X-MacProvider-Privacy-Mode=%q want relay_blind_required", seenPrivacyMode)
			}
			if seenPrivacyClass != relayblind.PrivacyClassV1 {
				t.Fatalf("X-MacProvider-Privacy-Class=%q want %q", seenPrivacyClass, relayblind.PrivacyClassV1)
			}
		})
	}
}
