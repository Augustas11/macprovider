package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/augstar/macprovider-relayblind"
)

const (
	privacyClassHeader              = "X-MacProvider-Privacy-Class"
	privacyAssuranceHeader          = "X-MacProvider-Privacy-Assurance"
	privacyResponseEncryptionHeader = "X-MacProvider-Response-Encryption"
	privacyModeHeader               = "X-MacProvider-Privacy-Mode"

	defaultListenAddr     = "127.0.0.1:11436"
	defaultUpstreamURL    = "https://api.malibu.tech"
	defaultOutputTokenCap = 4096
	maxSSELineBytes       = 2 << 20
	sseDone               = "data: [DONE]\n\n"
	// streamEndTimeout bounds the wait for the relay to end a finished stream.
	// It must exceed the gateway's own 5 s wait for the coordinator.
	streamEndTimeout = 10 * time.Second

	trustFetchTimeout  = 10 * time.Second
	maxReleaseFileSize = 1 << 20
	// releaseSigningKeyPEM is ops/pearl-updater/release-signing-public.pem.
	releaseSigningKeyPEM = `-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwwd0Vzj35OP8DlZU+0lUa8vI9gHK
09J48LDizWScsH6rutnZLkKnGQ4X5Q8lT9L5mglF8Ba0DDoUXKrFfSAX4Q==
-----END PUBLIC KEY-----
`
)

// releaseURLs hold each release's signed metadata; %s is the version. Malibu's
// copy appears before the first provider runs the build, GitHub's only once the
// release is public. Neither host is trusted: the signature is.
var releaseURLs = []string{
	"https://download.malibu.tech/releases/identity/v%s.json",
	"https://github.com/Augustas11/macprovider/releases/download/v%s/pearl-release.json",
}

// terminalEvents end a successful reply. Callers hang up on them.
var terminalEvents = []string{
	"data: [DONE]\n",
	"event: message_stop\n",
	"event: response.completed\n",
	"event: response.incomplete\n",
}

type proxyConfig struct {
	ListenAddr         string
	UpstreamBaseURL    string
	APIKey             string
	DirectoryPublicKey ed25519.PublicKey
	PoolID             string
	DefaultOutputCap   int64
	HTTPClient         *http.Client
	Now                func() time.Time

	// Set only by tests. Defaults: releaseURLs, the Malibu release key and
	// Apple's App Attest root.
	ReleaseURLs       []string
	ReleaseSigningKey *ecdsa.PublicKey
	AppAttestRoot     *x509.Certificate
}

type privacyProxy struct {
	cfg proxyConfig

	// refresh admits one directory refresh at a time, so every log head is
	// checked against the one before it. It guards the three fields below.
	refresh     chan struct{}
	cachedDir   relayblind.IdentityDirectory
	cachedUntil time.Time
	logHead     *relayblind.DirectoryLogHead

	buildMu sync.Mutex
	builds  map[string]relayblind.ApprovedCDHashEntry // by binary version
}

func newPrivacyProxy(cfg proxyConfig) (*privacyProxy, error) {
	if cfg.UpstreamBaseURL == "" {
		cfg.UpstreamBaseURL = defaultUpstreamURL
	}
	u, err := url.Parse(strings.TrimRight(cfg.UpstreamBaseURL, "/"))
	if err != nil || u.Host == "" || (u.Scheme != "https" && !isLoopbackHost(u.Hostname())) {
		return nil, errors.New("upstream-url must be https (or http on loopback)")
	}
	if len(cfg.DirectoryPublicKey) != ed25519.PublicKeySize {
		return nil, errors.New("directory-public-key must be a 32-byte Ed25519 public key")
	}
	if cfg.DefaultOutputCap <= 0 {
		cfg.DefaultOutputCap = defaultOutputTokenCap
	}
	if cfg.HTTPClient == nil {
		cfg.HTTPClient = &http.Client{Timeout: 0}
	}
	if cfg.Now == nil {
		cfg.Now = func() time.Time { return time.Now().UTC() }
	}
	if cfg.ReleaseURLs == nil {
		cfg.ReleaseURLs = releaseURLs
	}
	if cfg.ReleaseSigningKey == nil {
		if cfg.ReleaseSigningKey, err = relayblind.ParseReleaseSigningPublicKey([]byte(releaseSigningKeyPEM)); err != nil {
			return nil, err
		}
	}
	return &privacyProxy{cfg: cfg, refresh: make(chan struct{}, 1), builds: map[string]relayblind.ApprovedCDHashEntry{}}, nil
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func (p *privacyProxy) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"status":"ok","privacy_class":"operator_constrained_beta_v1","assurance":"code_bound_attested"}`))
	})
	mux.HandleFunc("/v1/models", p.handleModels)
	mux.HandleFunc("/v1/chat/completions", func(w http.ResponseWriter, r *http.Request) {
		p.handleInference(w, r, relayblind.EndpointChatCompletions, "/v1/chat/completions")
	})
	mux.HandleFunc("/v1/responses", func(w http.ResponseWriter, r *http.Request) {
		p.handleInference(w, r, relayblind.EndpointResponses, "/v1/responses")
	})
	mux.HandleFunc("/v1/messages", func(w http.ResponseWriter, r *http.Request) {
		p.handleInference(w, r, relayblind.EndpointMessages, "/v1/messages")
	})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !localCaller(r) {
			writeProxyError(w, http.StatusForbidden, "forbidden", "Only local callers may use this proxy")
			return
		}
		mux.ServeHTTP(w, r)
	})
}

// localCaller refuses web pages from other sites, which could otherwise spend
// the buyer's API key through the browser (also by DNS rebinding).
func localCaller(r *http.Request) bool {
	host := url.URL{Host: r.Host}
	if !isLoopbackHost(host.Hostname()) {
		return false
	}
	origin := r.Header.Get("Origin")
	if origin == "" {
		return true
	}
	u, err := url.Parse(origin)
	return err == nil && isLoopbackHost(u.Hostname())
}

func (p *privacyProxy) bearerForRequest(r *http.Request) string {
	if p.cfg.APIKey != "" {
		return p.cfg.APIKey
	}
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		return strings.TrimSpace(auth[7:])
	}
	return ""
}

func (p *privacyProxy) handleModels(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeProxyError(w, http.StatusMethodNotAllowed, "method_not_allowed", "Method not allowed")
		return
	}
	req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, strings.TrimRight(p.cfg.UpstreamBaseURL, "/")+"/v1/models", nil)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	if key := p.bearerForRequest(r); key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	resp, err := p.cfg.HTTPClient.Do(req)
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "upstream_unreachable", err.Error())
		return
	}
	defer resp.Body.Close()
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, io.LimitReader(resp.Body, 4<<20))
}

func (p *privacyProxy) fetchDirectory(ctx context.Context, bearer string) (relayblind.IdentityDirectory, error) {
	select {
	case p.refresh <- struct{}{}:
		defer func() { <-p.refresh }()
	case <-ctx.Done():
		return relayblind.IdentityDirectory{}, ctx.Err()
	}
	now := p.cfg.Now()
	if now.Before(p.cachedUntil) && len(p.cachedDir.Entries) > 0 {
		return p.cachedDir, nil
	}

	upstream := strings.TrimRight(p.cfg.UpstreamBaseURL, "/") + "/v1/privacy-class/directory"
	raw, err := p.get(ctx, upstream, bearer, relayblind.MaxIdentityDirectoryBytes)
	if err != nil {
		return relayblind.IdentityDirectory{}, fmt.Errorf("directory: %w", err)
	}
	dir, err := relayblind.VerifyIdentityDirectory(raw, p.cfg.DirectoryPublicKey, now)
	if err != nil {
		return relayblind.IdentityDirectory{}, err
	}
	// The directory must be in the append-only log, and the log must extend
	// the one this process saw before (SPEC-049-R028).
	logURL := upstream + "/log?limit=16"
	if p.logHead != nil {
		logURL += fmt.Sprintf("&from_size=%d", p.logHead.TreeSize)
	}
	logRaw, err := p.get(ctx, logURL, bearer, relayblind.MaxDirectoryLogResponseBytes)
	if err != nil {
		return relayblind.IdentityDirectory{}, fmt.Errorf("directory log: %w", err)
	}
	head, err := relayblind.VerifyDirectoryLogResponse(logRaw, raw, p.cfg.DirectoryPublicKey, p.logHead)
	if err != nil {
		return relayblind.IdentityDirectory{}, err
	}
	p.logHead = &head
	p.cachedDir = dir
	exp := time.Unix(dir.ExpiresAtUnix, 0).UTC()
	if capTime := now.Add(30 * time.Second); capTime.Before(exp) {
		exp = capTime
	}
	p.cachedUntil = exp
	return dir, nil
}

// get fetches url within trustFetchTimeout. An empty bearer sends none.
func (p *privacyProxy) get(ctx context.Context, url, bearer string, maxBytes int64) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, trustFetchTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
		req.Header.Set("Cache-Control", "no-store")
	}
	resp, err := p.cfg.HTTPClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("status %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxBytes+1))
	if err == nil && int64(len(raw)) > maxBytes {
		err = errors.New("response too large")
	}
	return raw, err
}

// approvedBuild returns the provider build that the signed release metadata of
// version approves. The release key is not on the coordinator host, so the
// coordinator cannot approve a build of its own.
func (p *privacyProxy) approvedBuild(ctx context.Context, version string) (relayblind.ApprovedCDHashEntry, error) {
	if !relayblind.ValidReleaseVersion(version) {
		return relayblind.ApprovedCDHashEntry{}, errors.New("provider build is not a release")
	}
	p.buildMu.Lock()
	build, ok := p.builds[version]
	p.buildMu.Unlock()
	if ok {
		return build, nil
	}
	// The reservation this build serves lasts at most 30 s.
	ctx, cancel := context.WithTimeout(ctx, 2*trustFetchTimeout)
	defer cancel()
	var err error
	for _, format := range p.cfg.ReleaseURLs {
		if build, err = p.fetchBuild(ctx, fmt.Sprintf(format, version)); err != nil {
			continue
		}
		if build.BinaryVersion != version {
			err = errors.New("signed metadata names another version")
			continue
		}
		p.buildMu.Lock()
		p.builds[version] = build
		p.buildMu.Unlock()
		return build, nil
	}
	return relayblind.ApprovedCDHashEntry{}, fmt.Errorf("release %s: %w", version, err)
}

func (p *privacyProxy) fetchBuild(ctx context.Context, url string) (relayblind.ApprovedCDHashEntry, error) {
	payload, err := p.get(ctx, url, "", maxReleaseFileSize)
	if err != nil {
		return relayblind.ApprovedCDHashEntry{}, err
	}
	signature, err := p.get(ctx, url+".sig", "", maxReleaseFileSize)
	if err != nil {
		return relayblind.ApprovedCDHashEntry{}, err
	}
	return relayblind.VerifyReleaseCodeIdentity(payload, signature, p.cfg.ReleaseSigningKey)
}

type parsedBuyerInput struct {
	Model           string
	Stream          bool
	MaxOutputTokens int64
}

func parseBuyerInput(body []byte, family string, defaultOutputCap int64) (parsedBuyerInput, error) {
	var raw map[string]any
	if err := json.Unmarshal(body, &raw); err != nil {
		return parsedBuyerInput{}, errors.New("request body must be valid JSON")
	}
	model, _ := raw["model"].(string)
	model = strings.TrimSpace(model)
	if model == "" {
		return parsedBuyerInput{}, errors.New("model is required")
	}
	stream, _ := raw["stream"].(bool)
	var outCap int64
	for _, key := range []string{"max_completion_tokens", "max_output_tokens", "max_tokens"} {
		if v, ok := raw[key]; ok && v != nil {
			if f, ok := v.(float64); ok && f > 0 {
				outCap = int64(f)
				break
			}
		}
	}
	if outCap <= 0 {
		if family == relayblind.EndpointMessages {
			return parsedBuyerInput{}, errors.New("max_tokens is required for /v1/messages")
		}
		outCap = defaultOutputCap
	}
	return parsedBuyerInput{
		Model:           model,
		Stream:          stream,
		MaxOutputTokens: outCap,
	}, nil
}

func (p *privacyProxy) handleInference(w http.ResponseWriter, r *http.Request, family, upstreamPath string) {
	if r.Method != http.MethodPost {
		writeProxyError(w, http.StatusMethodNotAllowed, "method_not_allowed", "Method not allowed")
		return
	}
	bearer := p.bearerForRequest(r)
	if bearer == "" {
		writeProxyError(w, http.StatusUnauthorized, "unauthorized", "Missing buyer API key")
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, int64(relayblind.MaxEncryptedRequestBytes)+1))
	if err != nil {
		writeProxyError(w, http.StatusBadRequest, "invalid_request", "Could not read request body")
		return
	}
	if len(body) == 0 || len(body) > relayblind.MaxEncryptedRequestBytes {
		writeProxyError(w, http.StatusRequestEntityTooLarge, "request_too_large", "Request exceeds relay-blind byte limit")
		return
	}
	input, err := parseBuyerInput(body, family, p.cfg.DefaultOutputCap)
	if err != nil {
		writeProxyError(w, http.StatusBadRequest, "invalid_request", err.Error())
		return
	}
	// SPEC-041-R003 v0.8.0 (H1): pad request to power-of-two bucket.
	padded, err := relayblind.PadRequestPayload(body, relayblind.MaxEncryptedRequestBytes)
	if err != nil {
		writeProxyError(w, http.StatusRequestEntityTooLarge, "request_too_large", err.Error())
		return
	}
	dir, err := p.fetchDirectory(r.Context(), bearer)
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_directory_rejected", err.Error())
		return
	}
	requires := relayblind.RequiredCapabilitiesForFamily(body, family)
	resReq := relayblind.ReservationRequest{
		EndpointFamily:  family,
		Model:           input.Model,
		Stream:          input.Stream,
		MaxOutputTokens: input.MaxOutputTokens,
		// 1 token per 2 bytes plus overhead. The relays read this bound, so it
		// comes from the padded size, never from the prompt's own length.
		InputTokenUpperBound:  int64(len(padded)/2) + 256,
		EncryptedRequestBytes: int64(len(padded)),
		Requires:              requires,
	}
	resBody, _ := json.Marshal(resReq)
	reservation, err := p.reserve(r.Context(), bearer, resBody)
	if err != nil {
		writeProxyError(w, http.StatusServiceUnavailable, "privacy_reservation_failed", err.Error())
		return
	}
	if err := reservation.MatchesRequest(resReq); err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_reservation_mismatch", err.Error())
		return
	}
	// SPEC-049-R032 item 4.
	if reservation.PoolID != p.cfg.PoolID {
		writeProxyError(w, http.StatusBadGateway, "privacy_reservation_mismatch", "reservation names another pool")
		return
	}
	if reservation.PrivacyKeyAttestation == nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_key_attestation_rejected", "missing key attestation")
		return
	}
	build, err := p.approvedBuild(r.Context(), reservation.PrivacyKeyAttestation.BinaryVersion)
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_build_rejected", err.Error())
		return
	}
	now := p.cfg.Now() // after the fetch above, which can take seconds
	if reservation.ExpiresAtUnix <= now.Unix() {
		writeProxyError(w, http.StatusBadGateway, "privacy_reservation_expired", "route reservation expired")
		return
	}
	pin, err := dir.PinForRecord(reservation.KeyRecord, input.Model)
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_identity_rejected", err.Error())
		return
	}
	if err := pin.VerifyRecord(reservation.KeyRecord, now); err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_key_record_rejected", err.Error())
		return
	}
	// Nothing is encrypted to this key until Apple's attestation vouches for it
	// together with a build that the signed release metadata approves.
	approved := &relayblind.ApprovedCDHashList{Entries: []relayblind.ApprovedCDHashEntry{build}}
	if err := relayblind.VerifyPrivacyReservation(reservation, pin, dir.SEFingerprintForRecord(reservation.KeyRecord),
		relayblind.PrivacyAssuranceCodeBound, approved, build.TeamID, p.cfg.AppAttestRoot, now); err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_key_attestation_rejected", err.Error())
		return
	}

	providerPub, err := reservation.KeyRecord.EncryptionPublicKey()
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_key_invalid", err.Error())
		return
	}
	ephemeral, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	buyerKey := ephemeral.Bytes()
	ephemeral = nil
	defer zeroSlice(buyerKey)

	replayNonce := make([]byte, 32)
	if _, err := io.ReadFull(rand.Reader, replayNonce); err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	reqID, err := randomRequestID()
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	env, err := reservation.NewEnvelope(reqID, now, replayNonce)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	env.Requires = requires
	env, err = env.Encrypt(padded, providerPub, buyerKey)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	envBytes, err := json.Marshal(env)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	respKeys, err := env.DeriveBuyerResponseKeys(buyerKey, providerPub)
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	defer func() {
		zeroSlice(respKeys.Key[:])
		zeroSlice(respKeys.NoncePrefix[:])
	}()
	digestSum := sha256.Sum256(envBytes)
	envDigest := base64.RawURLEncoding.EncodeToString(digestSum[:])

	// A caller that leaves mid-reply cancels the upstream request. Once the
	// final frame is verified it no longer does: callers hang up at the
	// terminal event, before the coordinator has recorded the provider's end frame.
	upCtx, cancelUp := context.WithCancel(context.WithoutCancel(r.Context()))
	defer cancelUp()
	detachCaller := context.AfterFunc(r.Context(), cancelUp)
	defer detachCaller()
	upReq, err := http.NewRequestWithContext(upCtx, http.MethodPost, strings.TrimRight(p.cfg.UpstreamBaseURL, "/")+upstreamPath, bytes.NewReader(envBytes))
	if err != nil {
		writeProxyError(w, http.StatusInternalServerError, "proxy_error", err.Error())
		return
	}
	upReq.Header.Set("Authorization", "Bearer "+bearer)
	upReq.Header.Set("Content-Type", "application/json")
	upReq.Header.Set("X-Request-ID", reqID)
	upReq.Header.Set(privacyModeHeader, "relay_blind_required")
	upReq.Header.Set(privacyClassHeader, relayblind.PrivacyClassV1)
	if p.cfg.PoolID != "" {
		upReq.Header.Set("X-MacProvider-Pool-Select", p.cfg.PoolID)
	}
	upResp, err := p.cfg.HTTPClient.Do(upReq)
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_dispatch_failed", "upstream dispatch failed; do not resubmit")
		return
	}
	defer upResp.Body.Close()
	if upResp.StatusCode != http.StatusOK {
		errBody, _ := io.ReadAll(io.LimitReader(upResp.Body, 64<<10))
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(upResp.StatusCode)
		_, _ = w.Write(errBody)
		return
	}
	if err := verifyResponsePrivacyHeaders(upResp.Header); err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_headers_rejected", err.Error()+"; do not resubmit")
		return
	}

	// Copy verified privacy disclosure headers to caller.
	w.Header().Set(privacyClassHeader, relayblind.PrivacyClassV1)
	w.Header().Set(privacyAssuranceHeader, relayblind.PrivacyAssuranceCodeBound)
	w.Header().Set(privacyResponseEncryptionHeader, relayblind.PrivacyResponseEncryption)

	if input.Stream {
		p.streamDecrypt(w, upResp.Body, respKeys, envDigest, env.KID, env.RequestID, func() {
			detachCaller()
			time.AfterFunc(streamEndTimeout, cancelUp)
		})
		return
	}
	p.nonStreamDecrypt(w, upResp.Body, respKeys, envDigest, env.KID, env.RequestID)
}

func (p *privacyProxy) reserve(ctx context.Context, bearer string, body []byte) (relayblind.ReservationResponse, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(p.cfg.UpstreamBaseURL, "/")+"/v1/relay-blind/route-reservations", bytes.NewReader(body))
	if err != nil {
		return relayblind.ReservationResponse{}, err
	}
	reqID, err := randomRequestID()
	if err != nil {
		return relayblind.ReservationResponse{}, err
	}
	req.Header.Set("Authorization", "Bearer "+bearer)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Request-ID", reqID)
	req.Header.Set(privacyClassHeader, relayblind.PrivacyClassV1)
	req.Header.Set(relayblind.PrivacyAssuranceRequiredHeader, relayblind.PrivacyAssuranceCodeBound)
	if p.cfg.PoolID != "" {
		req.Header.Set("X-MacProvider-Pool-Select", p.cfg.PoolID)
	}
	resp, err := p.cfg.HTTPClient.Do(req)
	if err != nil {
		return relayblind.ReservationResponse{}, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return relayblind.ReservationResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return relayblind.ReservationResponse{}, fmt.Errorf("reservation status %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	return relayblind.ParseReservationResponse(raw)
}

func verifyResponsePrivacyHeaders(h http.Header) error {
	if got := h.Values(privacyClassHeader); len(got) != 1 || got[0] != relayblind.PrivacyClassV1 {
		return errors.New("missing or invalid X-MacProvider-Privacy-Class")
	}
	if got := h.Values(privacyAssuranceHeader); len(got) != 1 || got[0] != relayblind.PrivacyAssuranceCodeBound {
		return errors.New("missing or invalid X-MacProvider-Privacy-Assurance")
	}
	if got := h.Values(privacyResponseEncryptionHeader); len(got) != 1 || got[0] != relayblind.PrivacyResponseEncryption {
		return errors.New("missing or invalid X-MacProvider-Response-Encryption")
	}
	return nil
}

// streamDecrypt reads encrypted SSE PrivacyFrames from upstream, verifies
// contiguous sequence numbers, decrypts + unpads each frame with AEAD, and
// immediately flushes decrypted bytes to the caller as frames arrive. It calls
// onFinal once the final frame is verified, then reads upstream to EOF so the
// relay can finish its own accounting.
func (p *privacyProxy) streamDecrypt(w http.ResponseWriter, body io.Reader, keys relayblind.ResponseKeys, envDigest, kid, requestID string, onFinal func()) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)

	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 64<<10), maxSSELineBytes)

	var nextSeq uint64
	sawFinal := false
	var held []byte // terminal event, released once the whole stream verifies
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, ":") {
			continue
		}
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "[DONE]" {
			break
		}
		var probe struct {
			Object string `json:"object"`
		}
		if err := json.Unmarshal([]byte(payload), &probe); err != nil {
			continue
		}
		if probe.Object != relayblind.PrivacyFrameObject {
			// Clear usage chunk from relay; ignore here (usage verified in final frame).
			continue
		}
		if sawFinal {
			emitSSEError(w, flusher, "frame received after final; do not resubmit")
			return
		}
		frame, err := relayblind.ParsePrivacyFrame([]byte(payload))
		if err != nil || frame.Seq != nextSeq {
			emitSSEError(w, flusher, "invalid privacy frame sequence; do not resubmit")
			return
		}
		plain, err := relayblind.OpenFrame(keys, envDigest, kid, requestID, true, frame)
		if err != nil {
			emitSSEError(w, flusher, "privacy frame authentication failed; do not resubmit")
			return
		}
		nextSeq++
		if frame.Final {
			sawFinal = true
			onFinal()
			finalObj, err := relayblind.ParsePrivacyFinal(plain)
			if err != nil || finalObj.Status != "complete" {
				emitSSEError(w, flusher, "privacy stream did not complete; do not resubmit")
				_, _ = io.Copy(io.Discard, body)
				return
			}
			continue
		}
		// Release decrypted SSE events immediately to caller, up to the terminal event.
		n := 0
		if len(held) == 0 {
			n = terminalStart(plain)
			_, _ = w.Write(plain[:n])
		}
		held = append(held, plain[n:]...)
		if flusher != nil {
			flusher.Flush()
		}
	}
	if !sawFinal {
		emitSSEError(w, flusher, "privacy stream truncated before final frame; do not resubmit")
		return
	}
	if !bytes.HasSuffix(held, []byte(sseDone)) {
		held = append(held, sseDone...)
	}
	_, _ = w.Write(held)
	if flusher != nil {
		flusher.Flush()
	}
	_, _ = io.Copy(io.Discard, body)
}

// terminalStart returns the offset of the first terminal event in b, or len(b).
// JSON escapes newlines, so reply text cannot look like one.
func terminalStart(b []byte) int {
	for off := 0; off < len(b); {
		for _, event := range terminalEvents {
			if bytes.HasPrefix(b[off:], []byte(event)) {
				return off
			}
		}
		next := bytes.Index(b[off:], []byte("\n\n"))
		if next < 0 {
			break
		}
		off += next + 2
	}
	return len(b)
}

func emitSSEError(w http.ResponseWriter, flusher http.Flusher, msg string) {
	b, _ := json.Marshal(map[string]any{
		"error": map[string]any{
			"type":      "api_error",
			"code":      "privacy_stream_verification_failed",
			"message":   msg,
			"retryable": false,
		},
	})
	_, _ = w.Write([]byte("data: "))
	_, _ = w.Write(b)
	_, _ = w.Write([]byte("\n\ndata: [DONE]\n\n"))
	if flusher != nil {
		flusher.Flush()
	}
}

func (p *privacyProxy) nonStreamDecrypt(w http.ResponseWriter, body io.Reader, keys relayblind.ResponseKeys, envDigest, kid, requestID string) {
	raw, err := io.ReadAll(io.LimitReader(body, 4<<20))
	if err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_read_failed", "could not read upstream response; do not resubmit")
		return
	}
	var resp struct {
		Frames []json.RawMessage `json:"frames"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil || len(resp.Frames) == 0 {
		writeProxyError(w, http.StatusBadGateway, "privacy_response_invalid", "invalid privacy response envelope; do not resubmit")
		return
	}
	frames := make([]relayblind.PrivacyFrame, 0, len(resp.Frames))
	for _, rf := range resp.Frames {
		f, err := relayblind.ParsePrivacyFrame(rf)
		if err != nil {
			writeProxyError(w, http.StatusBadGateway, "privacy_frame_invalid", "malformed privacy frame; do not resubmit")
			return
		}
		frames = append(frames, f)
	}
	if err := relayblind.ValidatePrivacyFrameSequence(frames); err != nil {
		writeProxyError(w, http.StatusBadGateway, "privacy_sequence_invalid", "invalid privacy frame sequence; do not resubmit")
		return
	}
	var out bytes.Buffer
	for _, f := range frames {
		plain, err := relayblind.OpenFrame(keys, envDigest, kid, requestID, false, f)
		if err != nil {
			writeProxyError(w, http.StatusBadGateway, "privacy_decrypt_failed", "privacy frame authentication failed; do not resubmit")
			return
		}
		if f.Final {
			finalObj, err := relayblind.ParsePrivacyFinal(plain)
			if err != nil || finalObj.Status != "complete" {
				writeProxyError(w, http.StatusBadGateway, "privacy_incomplete", "privacy response did not complete; do not resubmit")
				return
			}
			continue
		}
		out.Write(plain)
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(out.Bytes())
}

func writeProxyError(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]any{
			"type":      "invalid_request_error",
			"code":      code,
			"message":   message,
			"retryable": false,
		},
	})
}

// randomRequestID generates a canonical lowercase UUIDv4 so the gateway's
// X-Request-ID middleware preserves it verbatim and matches env.RequestID.
func randomRequestID() (string, error) {
	var raw [16]byte
	if _, err := io.ReadFull(rand.Reader, raw[:]); err != nil {
		return "", err
	}
	raw[6] = (raw[6] & 0x0f) | 0x40
	raw[8] = (raw[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", raw[0:4], raw[4:6], raw[6:8], raw[8:10], raw[10:16]), nil
}

func zeroSlice(b []byte) {
	for i := range b {
		b[i] = 0
	}
}

func main() {
	var (
		listenAddr   string
		upstreamURL  string
		dirPubKeyB64 string
		apiKeyEnv    string
		poolID       string
		outputCap    int64
	)
	flag.StringVar(&listenAddr, "listen", defaultListenAddr, "loopback listen address (e.g. 127.0.0.1:11436)")
	flag.StringVar(&upstreamURL, "upstream-url", defaultUpstreamURL, "Malibu gateway base URL")
	flag.StringVar(&dirPubKeyB64, "directory-public-key", os.Getenv("MACPROVIDER_PRIVACY_DIRECTORY_PUBLIC_KEY"), "pinned base64url Ed25519 directory public key")
	flag.StringVar(&apiKeyEnv, "api-key-env", "MACPROVIDER_API_KEY", "env var holding buyer API key (optional if callers pass Authorization: Bearer)")
	flag.StringVar(&poolID, "pool", "", "optional authorized Trusted Pool ID")
	flag.Int64Var(&outputCap, "default-max-output-tokens", defaultOutputTokenCap, "default max_output_tokens when omitted by caller")
	flag.Parse()

	host, _, err := net.SplitHostPort(listenAddr)
	if err != nil || !isLoopbackHost(host) {
		fmt.Fprintf(os.Stderr, "malibu-privacy-proxy: --listen must bind to a loopback address (got %q)\n", listenAddr)
		os.Exit(2)
	}
	pubBytes, err := base64.RawURLEncoding.Strict().DecodeString(strings.TrimSpace(dirPubKeyB64))
	if err != nil || len(pubBytes) != ed25519.PublicKeySize {
		fmt.Fprintf(os.Stderr, "malibu-privacy-proxy: --directory-public-key must be canonical base64url 32-byte Ed25519 public key\n")
		os.Exit(2)
	}
	proxy, err := newPrivacyProxy(proxyConfig{
		ListenAddr:         listenAddr,
		UpstreamBaseURL:    upstreamURL,
		APIKey:             strings.TrimSpace(os.Getenv(apiKeyEnv)),
		DirectoryPublicKey: ed25519.PublicKey(pubBytes),
		PoolID:             strings.TrimSpace(poolID),
		DefaultOutputCap:   outputCap,
	})
	if err != nil {
		fmt.Fprintf(os.Stderr, "malibu-privacy-proxy: %v\n", err)
		os.Exit(2)
	}
	srv := &http.Server{
		Addr:              listenAddr,
		Handler:           proxy.Handler(),
		ReadHeaderTimeout: 15 * time.Second,
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go func() {
		<-ctx.Done()
		shutCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutCtx)
	}()
	slog.Info("malibu-privacy-proxy listening", "addr", listenAddr, "upstream", upstreamURL, "assurance", relayblind.PrivacyAssuranceCodeBound)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		fmt.Fprintf(os.Stderr, "malibu-privacy-proxy: %v\n", err)
		os.Exit(1)
	}
}
