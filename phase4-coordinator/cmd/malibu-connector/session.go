package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"

	gobwas "github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
	"github.com/augstar/macprovider-coordinator/internal/ws"
)

const (
	heartbeatInterval = 5 * time.Second
	// The coordinator ends an hour-old session that cannot re-key in place.
	// Reconnecting earlier, at the first idle moment, usually keeps that from
	// landing on a buyer's request.
	sessionMaxAge = 45 * time.Minute
	// readTimeout ends a connection whose peer stopped answering pings.
	readTimeout = 60 * time.Second
	// drainTimeout is how long a stopping connector lets requests finish.
	drainTimeout = 80 * time.Second
	// closeTimeout is how long the coordinator gets to close a drained session.
	closeTimeout = 5 * time.Second
)

// lockedConn makes each Write whole: the heartbeat, every request and the pong
// replies of the read loop share one connection.
type lockedConn struct {
	net.Conn
	mu sync.Mutex
}

func (c *lockedConn) Write(b []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	_ = c.SetWriteDeadline(time.Now().Add(30 * time.Second))
	n, err := c.Conn.Write(b)
	if err != nil {
		// Part of a frame may be out, so nothing can follow it.
		c.Close()
	}
	return n, err
}

func (c *lockedConn) Read(b []byte) (int, error) {
	_ = c.SetReadDeadline(time.Now().Add(readTimeout))
	return c.Conn.Read(b)
}

type session struct {
	o    options
	rt   *engine
	conn *lockedConn
	// assignedID and keys belong to this connection's encrypted leg.
	assignedID string
	keys       tier2.PillarBKeyMaterial
	nextC2P    uint64

	// sealMu keeps the sequence number order equal to the write order.
	sealMu  sync.Mutex
	nextP2C uint64

	mu       sync.Mutex
	active   map[string]context.CancelCauseFunc
	draining bool
	served   int
	busy     time.Duration
	wg       sync.WaitGroup
}

// connect dials the coordinator and completes the auth v2 exchange.
func connect(ctx context.Context, o options, rt *engine) (*session, error) {
	if err := rt.check(ctx); err != nil {
		return nil, err
	}
	dialer := gobwas.Dialer{Timeout: 15 * time.Second, Header: gobwas.HandshakeHeaderHTTP(http.Header{"Authorization": {"Bearer " + o.token}})}
	raw, buffered, _, err := dialer.Dial(ctx, "ws"+strings.TrimPrefix(o.coordinator, "http")+"/ws/provider")
	if err != nil {
		return nil, err
	}
	if buffered != nil {
		// The coordinator never speaks first.
		gobwas.PutReader(buffered)
	}
	s := &session{o: o, rt: rt, conn: &lockedConn{Conn: raw}, active: map[string]context.CancelCauseFunc{}}
	stop := context.AfterFunc(ctx, func() { raw.Close() })
	defer stop()
	if err := s.authenticate(); err != nil {
		raw.Close()
		return nil, err
	}
	return s, nil
}

func (s *session) authenticate() error {
	private, public, err := tier2.NewX25519Keypair()
	if err != nil {
		return err
	}
	hostname, _ := os.Hostname()
	models := []string{s.o.model}
	initial := s.metrics()
	for k, v := range map[string]any{
		"type":                          "auth_request",
		"version":                       2,
		"stage":                         "initial",
		"provider_id":                   s.o.providerID,
		"hostname":                      hostname,
		"binary_version":                s.o.version,
		"compatibility_set_id":          s.o.releaseID,
		"runtime_source":                s.rt.runtimeSource,
		"provider_ecdh_public_key":      base64.RawURLEncoding.EncodeToString(public),
		"provider_receipt_public_key":   base64.StdEncoding.EncodeToString(s.o.receiptKey.Public().(ed25519.PublicKey)),
		"provider_admission_public_key": base64.StdEncoding.EncodeToString(s.o.identityKey.Public().(ed25519.PublicKey)),
		"supported_models":              models,
		"publishes_supported_models":    true,
		"tier2_capabilities": map[string]any{
			"encrypted_leg": true, "attestation": false, "aead_suites": []string{tier2.PillarBAEADA256GCM},
			"response_chunk_plaintext_envelope": true, "trusted_pool_v1": true,
			"ws_max_message_bytes": ws.MaxProviderWSMaxMessageBytes,
		},
	} {
		initial[k] = v
	}
	initialRaw, err := json.Marshal(initial)
	if err != nil {
		return err
	}
	if err := s.write(initialRaw); err != nil {
		return err
	}
	var challenge struct {
		Type          string `json:"type"`
		AuthAttemptID string `json:"auth_attempt_id"`
		AssignedID    string `json:"assigned_id"`
		ECDHPublicKey string `json:"coordinator_ecdh_public_key"`
	}
	if err := s.read(&challenge); err != nil {
		return err
	}
	if challenge.Type != "auth_challenge" {
		return fmt.Errorf("coordinator answered %s", challenge.Type)
	}
	transcript, err := transcriptSHA256(initialRaw)
	if err != nil {
		return err
	}
	signed, err := billing.CanonicalJSON(map[string]any{
		"auth_attempt_id":          challenge.AuthAttemptID,
		"provider_id":              s.o.providerID,
		"binary_version":           s.o.version,
		"provider_ecdh_public_key": initial["provider_ecdh_public_key"],
		"transcript_sha256":        transcript,
	})
	if err != nil {
		return err
	}
	if err := s.send(map[string]any{
		"type": "auth_request", "version": 2, "stage": "proof",
		"auth_attempt_id":                      challenge.AuthAttemptID,
		"provider_id":                          s.o.providerID,
		"attestation_token":                    nil,
		"supported_models":                     models,
		"publishes_supported_models":           true,
		"identity_signature":                   base64.StdEncoding.EncodeToString(ed25519.Sign(s.o.identityKey, signed)),
		"identity_signature_transcript_sha256": transcript,
	}); err != nil {
		return err
	}
	var response struct {
		Status     string `json:"status"`
		AssignedID string `json:"assigned_id"`
		Error      any    `json:"error"`
		Tier2      struct {
			EncryptedLeg struct {
				Enabled bool `json:"enabled"`
			} `json:"encrypted_leg"`
		} `json:"tier2_session"`
	}
	if err := s.read(&response); err != nil {
		return err
	}
	if response.Status != "accepted" {
		return fmt.Errorf("coordinator refused the session: %v", response.Error)
	}
	if !response.Tier2.EncryptedLeg.Enabled {
		return errors.New("coordinator did not enable the encrypted leg")
	}
	if s.assignedID = response.AssignedID; s.assignedID == "" {
		s.assignedID = challenge.AssignedID
	}
	peer, peerRaw, err := tier2.ParseX25519PublicKey(challenge.ECDHPublicKey)
	if err != nil {
		return err
	}
	shared, err := private.ECDH(peer)
	if err != nil {
		return err
	}
	if s.keys, err = tier2.DerivePillarBKeysFromSharedSecret(shared, s.o.providerID, s.assignedID, public, peerRaw, tier2.PillarBAEADA256GCM); err != nil {
		return err
	}
	return s.sendReady()
}

// transcriptSHA256 hashes the initial frame the way the coordinator reads it.
func transcriptSHA256(frame []byte) (string, error) {
	dec := json.NewDecoder(bytes.NewReader(frame))
	dec.UseNumber()
	var raw map[string]any
	if err := dec.Decode(&raw); err != nil {
		return "", err
	}
	canonical, err := billing.CanonicalJSON(raw)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(canonical)
	return base64.StdEncoding.EncodeToString(sum[:]), nil
}

// metrics is the capacity block that the handshake, state updates and
// heartbeats share.
func (s *session) metrics() map[string]any {
	limits := s.rt.capacity()
	m := map[string]any{
		"model_id": s.o.model, "model_hash": s.rt.hash, "model_hash_algorithm": s.rt.hashAlgorithm,
		"model_params_b": s.rt.paramsB, "ram_gb": ramGB(),
		"max_context_tokens": limits.contextTokens, "max_concurrency": limits.slots,
		"throughput_tps_estimate": limits.tps,
	}
	if chip := nvidiaGPUChip(); chip != "" {
		m["hardware_summary"] = map[string]any{"chip": chip}
	}
	return m
}

// capacity adds the live slot counts and the work done since the last report.
func (s *session) capacity(resetCounters bool) map[string]any {
	m := s.metrics()
	s.mu.Lock()
	defer s.mu.Unlock()
	slots := m["max_concurrency"].(int)
	m["slots_total"], m["slots_free"] = slots, max(slots-len(s.active), 0)
	m["requests_served_since_last"] = s.served
	m["avg_latency_ms_since_last"], m["throughput_tps_since_last"] = 0.0, 0.0
	if s.served > 0 {
		m["avg_latency_ms_since_last"] = float64(s.busy.Milliseconds()) / float64(s.served)
		m["throughput_tps_since_last"] = m["throughput_tps_estimate"]
	}
	if resetCounters {
		s.served, s.busy = 0, 0
	}
	return m
}

func (s *session) sendReady() error {
	return s.send(map[string]any{"type": "state_update", "state": "ready", "metrics_snapshot": s.capacity(false)})
}

func (s *session) heartbeat() error {
	hb := s.capacity(true)
	hb["type"], hb["status"] = "heartbeat", "ready"
	s.mu.Lock()
	if s.draining {
		hb["status"] = "draining"
	} else if hb["slots_free"] == 0 {
		hb["status"] = "busy"
	}
	s.mu.Unlock()
	if err := s.send(hb); err != nil {
		return err
	}
	return s.writeFrame(gobwas.NewPingFrame(nil))
}

// renewal reports why an idle session should be replaced: connect starts a new
// one only once the engine serves the pinned model.
func (s *session) renewal(ctx context.Context, started time.Time) error {
	s.mu.Lock()
	idle := len(s.active) == 0 && !s.draining
	s.mu.Unlock()
	if !idle {
		return nil
	}
	if time.Since(started) > sessionMaxAge {
		return errors.New("renewing the encrypted session")
	}
	return s.rt.check(ctx)
}

// run serves until the connection ends. When stop ends, it takes no new work
// and lets active requests finish first.
func (s *session) run(stop context.Context) error {
	ctx, cancel := context.WithCancelCause(context.WithoutCancel(stop))
	defer s.wg.Wait()
	defer cancel(nil)
	defer s.conn.Close()
	context.AfterFunc(ctx, func() { s.conn.Close() })
	leave := func(reason error) {
		log.Printf("leaving: %v", reason)
		time.AfterFunc(drainTimeout, func() { cancel(reason) })
		s.drain()
		// The coordinator closes first, so the last response is never cut off.
		time.AfterFunc(closeTimeout, func() { cancel(reason) })
	}
	defer context.AfterFunc(stop, func() { leave(errors.New("stopped")) })()
	started := time.Now()
	go func() {
		tick := time.NewTicker(heartbeatInterval)
		defer tick.Stop()
		for {
			if err := s.renewal(ctx, started); err != nil {
				go leave(err)
			}
			if err := s.heartbeat(); err != nil {
				cancel(err)
				return
			}
			select {
			case <-ctx.Done():
				return
			case <-tick.C:
			}
		}
	}()
	for {
		frame, err := wsutil.ReadServerText(s.conn)
		if cause := context.Cause(ctx); cause != nil {
			return cause
		}
		if err != nil {
			return err
		}
		if err := s.handle(ctx, frame); err != nil {
			return err
		}
	}
}

func (s *session) handle(ctx context.Context, frame []byte) error {
	var head struct {
		Type            string `json:"type"`
		RequestID       string `json:"request_id"`
		EstimatedTokens int    `json:"estimated_tokens"`
		DeliveredBytes  int64  `json:"delivered_output_bytes"`
	}
	if err := json.Unmarshal(frame, &head); err != nil {
		return err
	}
	switch head.Type {
	case "inference_request":
		return s.accept(ctx, frame)
	case "cancel_request":
		s.mu.Lock()
		if stop := s.active[head.RequestID]; stop != nil {
			stop(buyerCancelled(head.DeliveredBytes))
		}
		s.mu.Unlock()
	case "preflight":
		limits := s.rt.capacity()
		ack := ws.PreflightAck{Type: "preflight_ack", RequestID: head.RequestID, MaxContextTokens: limits.contextTokens}
		s.mu.Lock()
		switch {
		case s.draining:
			ack.Reason = string(ws.PreflightRejectionDraining)
		case len(s.active) >= limits.slots:
			ack.Reason = string(ws.PreflightRejectionQueueFull)
		case head.EstimatedTokens > limits.contextTokens:
			ack.Reason = string(ws.PreflightRejectionContextExceedsCapacity)
		default:
			ack.Accepted = true
		}
		s.mu.Unlock()
		return s.send(ack)
	case "warm_up":
		return s.sendReady()
	case "drain":
		go s.drain()
	}
	return nil
}

// drain refuses new requests and returns when the active ones have finished.
// The coordinator closes the connection on "complete".
func (s *session) drain() {
	s.mu.Lock()
	s.draining = true
	inflight := len(s.active)
	s.mu.Unlock()
	_ = s.send(ws.DrainStatus{Type: "drain_status", Phase: "starting", InflightRequests: inflight})
	s.wg.Wait()
	_ = s.send(ws.DrainStatus{Type: "drain_status", Phase: "complete"})
}

// buyerCancelled is why a request ended: the buyer left after receiving this
// many canonical output bytes (SPEC-015 §N.7). 0 means nothing to bill.
type buyerCancelled int64

func (buyerCancelled) Error() string { return "the buyer disconnected" }

type inferenceRequest struct {
	RequestID  string                        `json:"request_id"`
	Stream     bool                          `json:"stream"`
	Encrypted  bool                          `json:"encrypted"`
	Enc        tier2.AEADEnvelopeBody        `json:"enc"`
	Settlement *ws.SettlementReceiptMetadata `json:"settlement"`

	Body            string `json:"-"`
	MaxOutputTokens *int   `json:"-"`
	Conversation    string `json:"-"`
}

// accept opens one sealed request on the read loop, which keeps the sequence
// check in arrival order, and serves it on its own goroutine.
func (s *session) accept(ctx context.Context, frame []byte) error {
	var req inferenceRequest
	if err := json.Unmarshal(frame, &req); err != nil {
		return err
	}
	if !req.Encrypted || req.Enc.Seq < s.nextC2P {
		return errors.New("plaintext or replayed inference_request")
	}
	plaintext, err := tier2.OpenPillarBFrame(s.keys.C2PKey, s.keys.C2PNonceBase, s.keys.KeyID, req.Enc.Seq, s.aad("inference_request", "c2p", &req, req.Enc.Seq), tier2.AEADEnvelope{Encrypted: true, Enc: req.Enc})
	if err != nil {
		return err
	}
	s.nextC2P = req.Enc.Seq + 1
	var inner struct {
		Body            string `json:"body"`
		MaxOutputTokens *int   `json:"max_output_tokens"`
		BodyEncoding    string `json:"body_encoding"`
		Conversation    string `json:"conversation_key"`
	}
	if err := json.Unmarshal(plaintext, &inner); err != nil {
		return err
	}
	if inner.BodyEncoding != "" {
		return s.end(&req, ws.InferenceResponseEnd{Status: "error_internal", Error: "unsupported body encoding"})
	}
	req.Body, req.MaxOutputTokens, req.Conversation = inner.Body, inner.MaxOutputTokens, inner.Conversation

	slots := s.rt.capacity().slots
	s.mu.Lock()
	if s.draining || len(s.active) >= slots || s.active[req.RequestID] != nil {
		s.mu.Unlock()
		return s.end(&req, ws.InferenceResponseEnd{Status: "error_queue_full"})
	}
	ctx, cancel := context.WithCancelCause(ctx)
	s.active[req.RequestID] = cancel
	s.wg.Add(1)
	s.mu.Unlock()
	go func() {
		defer s.wg.Done()
		defer cancel(nil)
		started := time.Now()
		end := s.serve(ctx, &req)
		s.mu.Lock()
		delete(s.active, req.RequestID)
		if end.Status == "complete" {
			s.served++
			s.busy += time.Since(started)
		}
		s.mu.Unlock()
		if err := s.end(&req, end); err != nil {
			log.Printf("request %s: %v", req.RequestID, err)
		}
	}()
	return nil
}

// serve runs one request and returns its terminal frame. Only a finished
// response, or the counted part of one the buyer cancelled, carries usage and a
// receipt. Anything else is free.
func (s *session) serve(ctx context.Context, req *inferenceRequest) ws.InferenceResponseEnd {
	sent := 0
	fail := func(err error) ws.InferenceResponseEnd {
		end := ws.InferenceResponseEnd{Status: "error_internal", Error: "the engine failed the request", ChunksSent: sent}
		switch {
		case ctx.Err() != nil:
			end.Status, end.Error = "cancelled", ""
		case errors.Is(err, errModelNotLoaded):
			end.Status = "error_model_not_loaded"
		case errors.Is(err, errContextExceeded):
			end.Status, end.Error = "error_context_exceeded", err.Error()
		}
		if end.Status != "cancelled" {
			log.Printf("request %s: %v", req.RequestID, err)
		}
		return end
	}
	var body map[string]any
	dec := json.NewDecoder(strings.NewReader(req.Body))
	dec.UseNumber()
	if err := dec.Decode(&body); err != nil {
		return fail(err)
	}
	if body["model"] != s.o.model {
		return fail(errModelNotLoaded)
	}
	if body["max_tokens"] == nil {
		body["max_tokens"] = body["max_completion_tokens"]
	}
	// llama-server reads a negative limit as no limit.
	asked, err := strconv.ParseFloat(fmt.Sprint(body["max_tokens"]), 64)
	if err != nil || !(asked >= 1) {
		asked = math.MaxInt32
	}
	if limit := req.MaxOutputTokens; limit != nil {
		asked = min(asked, float64(*limit))
	}
	if delete(body, "max_tokens"); asked < math.MaxInt32 {
		body["max_tokens"] = int(asked)
	}
	if err := s.rt.check(ctx); err != nil {
		return fail(err)
	}
	chunk := func(data string) error {
		err := s.seal("inference_response_chunk", req, map[string]any{"type": "inference_response_chunk_plaintext", "seq": sent, "data": data})
		sent++
		return err
	}
	var id, created any
	out, err := s.rt.complete(ctx, body, req.Conversation, func(event map[string]any) error {
		event["model"] = s.o.model
		id, created = event["id"], event["created"]
		if !req.Stream {
			return nil
		}
		raw, err := json.Marshal(event)
		if err != nil {
			return err
		}
		return chunk("data: " + string(raw) + "\n\n")
	})
	if err != nil {
		end := fail(err)
		var left buyerCancelled
		if errors.As(context.Cause(ctx), &left) && req.Stream && out != nil {
			if part := out.delivered(int64(left)); part != nil {
				s.sign(req, &end, part, billing.TerminalStateBuyerCancel)
			}
		}
		return end
	}
	last := "data: [DONE]\n\n"
	if !req.Stream {
		message := map[string]any{"role": "assistant", "content": out.content}
		if out.reasoning != "" {
			message["reasoning_content"] = out.reasoning
		}
		if calls := out.toolCalls(); len(calls) > 0 {
			message["tool_calls"] = calls
		}
		raw, err := json.Marshal(map[string]any{
			"id": id, "object": "chat.completion", "created": created, "model": s.o.model, "usage": out.usage(),
			"choices": []any{map[string]any{"index": 0, "message": message, "finish_reason": out.finishReason}},
		})
		if err != nil {
			return fail(err)
		}
		last = string(raw)
	}
	if err := chunk(last); err != nil {
		return fail(err)
	}
	end := ws.InferenceResponseEnd{Status: "complete", ChunksSent: sent}
	s.sign(req, &end, out, billing.TerminalStateNormalDone)
	return end
}

// sign adds the usage of what the buyer received, and its receipt when a pool
// authorized this request.
func (s *session) sign(req *inferenceRequest, end *ws.InferenceResponseEnd, out *completion, terminalState string) {
	end.TerminalStateTSUnixMS = time.Now().UnixMilli()
	end.Usage, _ = json.Marshal(out.usage())
	if !authorized(req.Settlement, req.RequestID, s.o, s.rt) {
		return
	}
	var err error
	if end.Receipt, err = signReceipt(s.o.receiptKey, req.Settlement, s.rt.hash, out, terminalState, end.TerminalStateTSUnixMS); err != nil {
		log.Printf("request %s: no receipt: %v", req.RequestID, err)
		return
	}
	end.ReceiptPendingDeadlineSeconds = req.Settlement.PendingDeadlineSeconds
	end.LateReceiptSettlement = "not_settled"
}

func (s *session) end(req *inferenceRequest, end ws.InferenceResponseEnd) error {
	end.Type, end.RequestID = "inference_response_end", req.RequestID
	return s.seal(end.Type, req, end)
}

func (s *session) aad(frameType, direction string, req *inferenceRequest, seq uint64) tier2.AEADFrameAAD {
	return tier2.AEADFrameAAD{Type: frameType, Direction: direction, RequestID: req.RequestID, Stream: req.Stream, ProviderID: s.o.providerID, AssignedID: s.assignedID, Seq: seq}
}

func (s *session) seal(frameType string, req *inferenceRequest, payload any) error {
	plaintext, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	s.sealMu.Lock()
	defer s.sealMu.Unlock()
	envelope, err := tier2.SealPillarBFrame(s.keys.P2CKey, s.keys.P2CNonceBase, s.keys.KeyID, s.nextP2C, s.aad(frameType, "p2c", req, s.nextP2C), plaintext)
	if err != nil {
		return err
	}
	s.nextP2C++
	return s.send(map[string]any{"type": frameType, "request_id": req.RequestID, "encrypted": true, "enc": envelope.Enc})
}

func (s *session) send(v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return s.write(raw)
}

func (s *session) write(payload []byte) error {
	// Masking happens in place, so it works on a copy.
	return s.writeFrame(gobwas.NewTextFrame(bytes.Clone(payload)))
}

func (s *session) writeFrame(f gobwas.Frame) error {
	frame, err := gobwas.CompileFrame(gobwas.MaskFrameInPlace(f))
	if err != nil {
		return err
	}
	_, err = s.conn.Write(frame)
	return err
}

func (s *session) read(v any) error {
	raw, err := wsutil.ReadServerText(s.conn)
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, v)
}

// ramGB reads Linux's total memory. Elsewhere it is unknown and reported as 0.
func ramGB() int {
	raw, _ := os.ReadFile("/proc/meminfo")
	var kb int
	_, _ = fmt.Sscanf(string(raw), "MemTotal: %d kB", &kb)
	return kb >> 20
}

var (
	cachedNvidiaChipOnce sync.Once
	cachedNvidiaChip     string
)

func nvidiaGPUChip() string {
	cachedNvidiaChipOnce.Do(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		out, err := exec.CommandContext(ctx, "nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits").Output()
		if err != nil {
			return
		}
		cachedNvidiaChip = parseNvidiaSMIOutput(string(out))
	})
	return cachedNvidiaChip
}

// parseNvidiaSMIOutput formats nvidia-smi CSV lines into a bounded public-safe GPU summary string.
func parseNvidiaSMIOutput(raw string) string {
	var firstName string
	var count int
	var totalMiB int
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		parts := strings.Split(line, ",")
		if len(parts) < 2 {
			continue
		}
		name := strings.TrimSpace(parts[0])
		mib, err := strconv.Atoi(strings.TrimSpace(parts[1]))
		if name == "" || err != nil || mib <= 0 {
			continue
		}
		if firstName == "" {
			firstName = name
		}
		count++
		totalMiB += mib
	}
	if count == 0 {
		return ""
	}
	vramGB := int(math.Round(float64(totalMiB) / 1024.0))
	label := firstName
	if count > 1 {
		label = fmt.Sprintf("%dx %s", count, firstName)
	}
	if vramGB > 0 {
		label = fmt.Sprintf("%s %dGB", label, vramGB)
	}
	if len(label) > 120 {
		label = label[:120]
	}
	return label
}
