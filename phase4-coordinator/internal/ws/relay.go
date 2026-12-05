package ws

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
	"github.com/augstar/macprovider-coordinator/internal/pool"
	"github.com/augstar/macprovider-coordinator/internal/relayblind"
	"github.com/augstar/macprovider-coordinator/internal/tier2"
	gobwas "github.com/gobwas/ws"
	"github.com/gobwas/ws/wsutil"
	"github.com/google/uuid"
)

var (
	ErrRelayBackpressure         = errors.New("provider websocket write buffer full")
	ErrRelayNAKFallback          = errors.New("provider rejected ws-tunneled inference")
	ErrRelayClosed               = errors.New("provider websocket closed")
	ErrRelayTimeout              = errors.New("provider websocket inference timed out")
	ErrRelayAEADFailed           = errors.New("tier2 aead decrypt failed")
	ErrRelayBufferExceeded       = errors.New("relay_buffer_exceeded")
	ErrRelaySettlementIDMismatch = errors.New("settlement request ID mismatch")
	ErrRelayBlindEvidence        = errors.New("relay-blind validation evidence mismatch")
	errTier2C2PCounterExhausted  = errors.New("tier2 c2p frame counter exhausted")
)

// A retired request is remembered so a late provider frame for it is consumed
// quietly. The provider can keep working on a request until the request wall
// (routing.request_timeout_s) after dispatch, and a request is never retired
// before dispatch, so remembering it for the wall plus a transit grace covers
// every legitimate late frame. The floor keeps short test walls sane; the cap
// bounds memory per provider session. An entry evicted by the cap only loses
// the retired-specific checks: the frame then takes the unknown-request path,
// which also drops it without closing the session (SPEC-002 FR-P18.1).
const (
	retiredRelayRequestTTLFloor = 5 * time.Minute
	retiredRelayRequestGrace    = time.Minute
	maxRetiredRelayRequests     = 8192
)

// errTier2InactiveFrameStaleKey marks an encrypted frame for an inactive
// request that was sealed under a key epoch the session no longer holds. Its
// sequence number belongs to that old epoch, so it is dropped without touching
// the current epoch's receive window.
var errTier2InactiveFrameStaleKey = errors.New("tier2 inactive frame key epoch is not current")

func retiredRelayRequestTTL(requestWall time.Duration) time.Duration {
	if ttl := requestWall + retiredRelayRequestGrace; ttl > retiredRelayRequestTTLFloor {
		return ttl
	}
	return retiredRelayRequestTTLFloor
}

// CancelTerminalWait bounds how long a buyer handler waits for the provider's
// "cancelled" terminal frame after a buyer_disconnected cancel_request.
const CancelTerminalWait = 2 * time.Second

// cancelTerminalRekeyHold keeps a Tier-2 rekey from starting while a cancel
// terminal is still owed under the current key, so the late frame decrypts.
const cancelTerminalRekeyHold = CancelTerminalWait + time.Second
const providerDispatchWriteProbeTimeout = 500 * time.Millisecond

// Bound sparse p2c sequence gaps so multiplexed responses can arrive out of
// order without giving an admitted provider an unbounded replay-cache sink.
const tier2MaxOutOfOrderP2CFrames = 4096

var relayEndFrameAADMismatchTotal atomic.Uint64
var relayBufferExceededTotal atomic.Uint64
var relayInactiveFrameDroppedTotal atomic.Uint64

type RelayStream struct {
	RequestID   string
	Chunks      <-chan InferenceResponseChunk
	Done        <-chan InferenceResponseEnd
	Errors      <-chan error
	Validations <-chan RelayBlindValidation
	// Progress signals SPEC-001-R015 decode progress: the provider is
	// generating output it holds back (a whole tool call). It carries no
	// bytes. At most one signal is pending; a reader that ignores it loses
	// nothing.
	Progress <-chan struct{}
	// CancelTerminal yields the provider's "cancelled" terminal frame after a
	// buyer_disconnected cancel_request. The frame arrives after the request is
	// retired, and it carries the provider's buyer_cancel receipt.
	CancelTerminal <-chan InferenceResponseEnd
	// noCancelTerminal is closed when the request ended any other way, so no
	// cancel terminal can follow and AwaitCancelTerminal returns at once.
	noCancelTerminal <-chan struct{}
	cancel           func(string)
	deliveredOutput  *deliveredOutputBoundary
}

func (r *RelayStream) Cancel(reason string) {
	if r.cancel != nil {
		r.cancel(reason)
	}
}

// TrackDeliveredOutput registers how the buyer handler measures the
// canonical delivered output bytes (SPEC-015 §N.5). A buyer_disconnected
// cancel_request then carries that count, taken when the request is retired,
// as delivered_output_bytes (SPEC-001 §6.6), so the provider signs the
// prefix the buyer actually received (#1690 BUG-2).
func (r *RelayStream) TrackDeliveredOutput(bytes func() int64) {
	if r == nil || r.deliveredOutput == nil {
		return
	}
	r.deliveredOutput.mu.Lock()
	r.deliveredOutput.bytes = bytes
	r.deliveredOutput.mu.Unlock()
}

// RecordDelivered runs record, which writes bytes to the buyer and records the
// bytes the writer accepted into the state TrackDeliveredOutput measures,
// unless a buyer_disconnected cancel already sent the boundary. It reports
// whether record ran. A false return means the cancel_request was sent first,
// so record must not write: those bytes are past the delivered prefix.
//
// The write and its accounting run under the boundary lock, so a cancel
// (from the buyer handler or the relay's context watcher) seals either before
// the write or after the accepted bytes are recorded, never in between: the
// sealed boundary always equals the recorded delivered bytes.
func (r *RelayStream) RecordDelivered(record func()) bool {
	if r == nil || r.deliveredOutput == nil {
		record()
		return true
	}
	r.deliveredOutput.mu.Lock()
	defer r.deliveredOutput.mu.Unlock()
	if r.deliveredOutput.sealed {
		return false
	}
	record()
	return true
}

// NewRelayStreamForTest returns stream with a delivered-output boundary. Its
// Cancel passes onCancel the delivered_output_bytes a cancel_request for that
// reason would carry, so buyer-handler tests can observe the boundary.
func NewRelayStreamForTest(stream RelayStream, onCancel func(reason string, deliveredOutputBytes *int64)) *RelayStream {
	boundary := &deliveredOutputBoundary{}
	stream.deliveredOutput = boundary
	stream.cancel = func(reason string) { onCancel(reason, boundary.sealFor(reason)) }
	return &stream
}

// deliveredOutputBoundary is shared by the buyer handler, which records
// delivered bytes, and every cancel path, which seals it once the request is
// retired. Recording and sealing hold the same lock, so the boundary sent to
// the provider equals the prefix the buyer handler binds.
type deliveredOutputBoundary struct {
	mu     sync.Mutex
	sealed bool
	bytes  func() int64
	// expected is set at dispatch when the buyer handler will register a
	// measure (WithDeliveredOutputTracking). A cancel that wins the race
	// with that registration still sends the boundary: nothing was written
	// to the buyer yet, so it is 0, and the late registration records
	// nothing past it.
	expected bool
}

type deliveredOutputTrackingKey struct{}

// WithDeliveredOutputTracking marks a dispatch whose buyer handler will call
// TrackDeliveredOutput, so a buyer_disconnected cancel that fires before that
// registration still carries delivered_output_bytes (#1690 BUG-2).
func WithDeliveredOutputTracking(ctx context.Context) context.Context {
	return context.WithValue(ctx, deliveredOutputTrackingKey{}, true)
}

func newDeliveredOutputBoundary(ctx context.Context) *deliveredOutputBoundary {
	expected, _ := ctx.Value(deliveredOutputTrackingKey{}).(bool)
	return &deliveredOutputBoundary{expected: expected}
}

// sealFor returns the delivered byte count a cancel_request for reason
// carries and stops further recording. Only a buyer_disconnected cancel
// carries one, and only when the buyer handler registered a measure or the
// dispatch declared that it will.
func (b *deliveredOutputBoundary) sealFor(reason string) *int64 {
	if b == nil || reason != "buyer_disconnected" {
		return nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.sealed || (b.bytes == nil && !b.expected) {
		return nil
	}
	b.sealed = true
	var n int64
	if b.bytes != nil {
		n = b.bytes()
	}
	return &n
}

// AwaitCancelTerminal waits up to timeout for the provider's "cancelled"
// terminal frame that answers a buyer_disconnected cancel_request.
func (r *RelayStream) AwaitCancelTerminal(timeout time.Duration) (InferenceResponseEnd, bool) {
	if r == nil || r.CancelTerminal == nil || timeout <= 0 {
		return InferenceResponseEnd{}, false
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case end := <-r.CancelTerminal:
		return end, true
	case <-r.noCancelTerminal:
		return InferenceResponseEnd{}, false
	case <-timer.C:
		return InferenceResponseEnd{}, false
	}
}

type conversationKeyContextKey struct{}

func ContextWithConversationKey(ctx context.Context, key string) context.Context {
	key = strings.TrimSpace(key)
	if key == "" {
		return ctx
	}
	return context.WithValue(ctx, conversationKeyContextKey{}, key)
}

func ConversationKeyFromContext(ctx context.Context) string {
	key, _ := ctx.Value(conversationKeyContextKey{}).(string)
	return strings.TrimSpace(key)
}

type conversationCacheOnlyContextKey struct{}

type fleetCacheContextKey struct{}

func ContextWithFleetCache(ctx context.Context, grant FleetCacheGrant, cacheOnly bool) context.Context {
	grant.ConversationKey = strings.TrimSpace(grant.ConversationKey)
	if grant.ConversationKey == "" || grant.Generation < 1 {
		return ctx
	}
	ctx = context.WithValue(ctx, fleetCacheContextKey{}, grant)
	if cacheOnly {
		return ContextWithConversationCacheOnlyKey(ctx, grant.ConversationKey)
	}
	return ContextWithConversationKey(ctx, grant.ConversationKey)
}

func FleetCacheFromContext(ctx context.Context) *FleetCacheGrant {
	grant, ok := ctx.Value(fleetCacheContextKey{}).(FleetCacheGrant)
	if !ok || strings.TrimSpace(grant.ConversationKey) == "" || grant.Generation < 1 {
		return nil
	}
	copy := grant
	return &copy
}

// ContextWithConversationCacheOnlyKey carries a SPEC-006-R012 auto-prefix
// key and marks it cache-only, so the provider can tell it from a sticky key
// (SPEC-004 FR-SR-2, SPEC-048-R009). The marker is dropped with the key.
func ContextWithConversationCacheOnlyKey(ctx context.Context, key string) context.Context {
	key = strings.TrimSpace(key)
	if key == "" {
		return ctx
	}
	return context.WithValue(ContextWithConversationKey(ctx, key), conversationCacheOnlyContextKey{}, key)
}

// ConversationCacheOnlyFromContext reports whether the context's conversation
// key is the cache-only key it was marked with.
func ConversationCacheOnlyFromContext(ctx context.Context) bool {
	marked, _ := ctx.Value(conversationCacheOnlyContextKey{}).(string)
	key := ConversationKeyFromContext(ctx)
	return key != "" && marked == key
}

// minWireMaxOutputTokens is the lowest max_output_tokens sent to a provider.
const minWireMaxOutputTokens = 2

type maxOutputTokensContextKey struct{}

func ContextWithMaxOutputTokens(ctx context.Context, limit int) context.Context {
	if limit < 0 {
		return ctx
	}
	return context.WithValue(ctx, maxOutputTokensContextKey{}, limit)
}

func MaxOutputTokensFromContext(ctx context.Context) (int, bool) {
	limit, ok := ctx.Value(maxOutputTokensContextKey{}).(int)
	return limit, ok && limit >= 0
}

type relayActive struct {
	// tier2Epoch is the Tier-2 session this dispatch was counted against
	// (nil on a plaintext session).
	tier2Epoch          *pool.Tier2Session
	requestID           string
	stream              bool
	cancelTerminal      chan InferenceResponseEnd
	noCancelTerminal    chan struct{}
	bufferMu            sync.Mutex
	bufferedBytes       int64
	chunks              chan InferenceResponseChunk
	done                chan InferenceResponseEnd
	errs                chan error
	validations         chan RelayBlindValidation
	progress            chan struct{}
	relayBlind          *RelayBlindDispatchContext
	deliveredOutput     *deliveredOutputBoundary
	validationSeen      bool
	validationState     string
	validationErrorCode string
}

func (a *relayActive) delivered(ctx context.Context) (<-chan InferenceResponseChunk, <-chan InferenceResponseEnd) {
	outChunks := make(chan InferenceResponseChunk)
	outDone := make(chan InferenceResponseEnd, 1)
	go func() {
		defer close(outChunks)
		for chunk := range a.chunks {
			n := len([]byte(chunk.Data))
			select {
			case outChunks <- chunk:
				a.releaseBufferedBytes(n)
			case <-ctx.Done():
				a.releaseBufferedBytes(n)
				return
			}
		}
		select {
		case end := <-a.done:
			// outDone holds exactly one frame, so this never blocks. The
			// terminal is handed over even after the buyer's context ended: a
			// buyer that read a stream to its end and left still settles from
			// it (#2084 VM acceptance V-3); a random pick against ctx.Done
			// dropped it.
			outDone <- end
		default:
		}
	}()
	return outChunks, outDone
}

func (a *relayActive) reserveBufferedBytes(limit int64, n int) bool {
	if a == nil || n <= 0 || limit <= 0 {
		return true
	}
	a.bufferMu.Lock()
	defer a.bufferMu.Unlock()
	next := a.bufferedBytes + int64(n)
	if next > limit {
		return false
	}
	a.bufferedBytes = next
	return true
}

func (a *relayActive) releaseBufferedBytes(n int) {
	if a == nil || n <= 0 {
		return
	}
	a.bufferMu.Lock()
	defer a.bufferMu.Unlock()
	a.bufferedBytes -= int64(n)
	if a.bufferedBytes < 0 {
		a.bufferedBytes = 0
	}
}

func RelayEndFrameAADMismatchTotalForTest() uint64 {
	return relayEndFrameAADMismatchTotal.Load()
}

func RelayBufferExceededTotalForTest() uint64 {
	return relayBufferExceededTotal.Load()
}

func RelayInactiveFrameDroppedTotalForTest() uint64 {
	return relayInactiveFrameDroppedTotal.Load()
}

type retiredRelayRequest struct {
	stream    bool
	retiredAt time.Time
	// cancelTerminal is set only while a buyer_disconnected cancel_request
	// waits for the provider's "cancelled" terminal frame. It is one-shot.
	cancelTerminal chan InferenceResponseEnd
}

type tier2RekeyExchange struct {
	id                 string
	reason             string
	requestID          string
	oldKID             string
	coordinatorPrivate *ecdh.PrivateKey
	request            AEADRekeyRequest
	next               *pool.Tier2Session
	proof              []byte
	phase              string
	done               chan struct{}
	err                error
	setupErr           error
	failureReason      string
}

type providerSession struct {
	providerID     string
	assignedID     string
	conn           net.Conn
	writeCh        chan providerFrame
	writeLimit     time.Duration
	probeWrites    bool
	onWriteFailure func(*providerSession, error)
	closeOnce      sync.Once
	closeEventOnce sync.Once
	writeMu        sync.Mutex
	closed         bool
	activeMu       sync.Mutex
	active         map[string]*relayActive
	retired        map[string]retiredRelayRequest
	retiredTTL     time.Duration
	// inactiveLog* rate-limit relay_inactive_frame_dropped logs per session.
	inactiveLogMu         sync.Mutex
	inactiveLogAt         time.Time
	inactiveLogSuppressed uint64
	activeChanged         chan struct{}
	closedCh              chan struct{}
	httpOnly              bool
	// maxTextFrameBytes is the largest text frame the provider accepts
	// (SPEC-001-R012). enqueueFrame refuses a larger one; 0 disables the
	// check (raw control frames are never checked).
	maxTextFrameBytes int64
	tier2Mu           sync.Mutex
	tier2             *pool.Tier2Session
	rekeyMu           sync.Mutex
	rekey             *tier2RekeyExchange
	rekeyWaiters      int

	// ackPending holds text frames enqueued before the handshake ack in
	// preAck; sendHandshakeAck flushes them behind the ack. Raw control
	// frames (ping, close) pass through: the provider's WebSocket client
	// never surfaces them as the next message. Both guarded by writeMu.
	ackPending bool
	preAck     []providerFrame

	// warmModelsLog* rate-limit heartbeat_warm_models_rejected logs per
	// session like inactiveLog*, under inactiveLogMu.
	warmModelsLogAt         time.Time
	warmModelsLogSuppressed uint64
}

// providerFrame is the unit of work consumed by runWriter. Two kinds exist:
//
//   - text payloads (raw == false): JSON-ish coordinator → provider control
//     messages (hello_ack, auth_response, inference_request, cancel_request,
//     drain, etc.); written via wsutil.WriteServerText.
//
//   - pre-baked raw WS frames (raw == true): reactive PONG / Close-echo replies
//     and server-initiated Close frames. Captured upstream as the exact bytes
//     gobwas would have emitted (header + body) and written via a single
//     conn.Write so they cannot interleave with a text frame.
//
// The single runWriter goroutine has exclusive ownership of all post-handshake
// conn writes; every other caller MUST go through send / enqueueRaw.
type providerFrame struct {
	raw        bool
	payload    []byte
	writeLimit time.Duration
	result     chan error
}

type encryptedInferenceRequest struct {
	Type      string `json:"type"`
	RequestID string `json:"request_id"`
	Stream    bool   `json:"stream"`
	// ServedModelID is outer-frame routing metadata, never sealed
	// (SPEC-001-R016); see InferenceRequest.ServedModelID.
	ServedModelID string                     `json:"served_model_id,omitempty"`
	Encrypted     bool                       `json:"encrypted"`
	Enc           tier2.AEADEnvelopeBody     `json:"enc"`
	Settlement    *SettlementReceiptMetadata `json:"settlement,omitempty"`
}

type encryptedInferencePlaintext struct {
	Type            string           `json:"type"`
	Body            string           `json:"body"`
	MaxOutputTokens *int             `json:"max_output_tokens,omitempty"`
	ConversationKey string           `json:"conversation_key,omitempty"`
	FleetCache      *FleetCacheGrant `json:"fleet_cache,omitempty"`
	// ConversationCacheOnly marks ConversationKey as a cache-only auto-prefix
	// key (SPEC-004 FR-SR-2, SPEC-048-R009). Never sent without a key.
	ConversationCacheOnly bool                       `json:"conversation_cache_only,omitempty"`
	BodyEncoding          string                     `json:"body_encoding,omitempty"`
	RelayBlindContext     *RelayBlindDispatchContext `json:"relay_blind_context,omitempty"`
	PrivacyClass          string                     `json:"privacy_class,omitempty"`
	// RelayBlindSettlement is inside the SPEC-008 authenticated payload.
	RelayBlindSettlement *RelayBlindSettlementMetadata `json:"relay_blind_settlement,omitempty"`
}

type encryptedInferenceResponseChunk struct {
	Type      string                 `json:"type"`
	RequestID string                 `json:"request_id,omitempty"`
	Encrypted bool                   `json:"encrypted"`
	Enc       tier2.AEADEnvelopeBody `json:"enc"`
}

type encryptedInferenceChunkPlaintext struct {
	Type string `json:"type"`
	Seq  int    `json:"seq"`
	Data string `json:"data"`
}

type encryptedInferenceChunkPlaintextDecode struct {
	Type string  `json:"type"`
	Seq  *int    `json:"seq"`
	Data *string `json:"data"`
}

type encryptedInferenceResponseEnd struct {
	Type      string                 `json:"type"`
	RequestID string                 `json:"request_id,omitempty"`
	Encrypted bool                   `json:"encrypted"`
	Enc       tier2.AEADEnvelopeBody `json:"enc"`
}

func newProviderSession(providerID, assignedID string, conn net.Conn, bufferSize int, writeLimits ...time.Duration) *providerSession {
	if bufferSize <= 0 {
		bufferSize = 64
	}
	writeLimit := 10 * time.Second
	if len(writeLimits) > 0 && writeLimits[0] > 0 {
		writeLimit = writeLimits[0]
	}
	return &providerSession{
		providerID:    providerID,
		assignedID:    assignedID,
		conn:          conn,
		writeCh:       make(chan providerFrame, bufferSize),
		writeLimit:    writeLimit,
		active:        map[string]*relayActive{},
		retired:       map[string]retiredRelayRequest{},
		retiredTTL:    retiredRelayRequestTTLFloor,
		activeChanged: make(chan struct{}, 1),
		closedCh:      make(chan struct{}),

		maxTextFrameBytes: LegacyProviderWSMaxMessageBytes,
	}
}

func (ps *providerSession) runWriter() {
	for f := range ps.writeCh {
		writeLimit := ps.writeLimit
		if f.writeLimit > 0 && (writeLimit <= 0 || f.writeLimit < writeLimit) {
			writeLimit = f.writeLimit
		}
		_ = ps.conn.SetWriteDeadline(time.Now().Add(writeLimit))
		var err error
		if f.raw {
			// Single Write of an already-framed control reply. The header and
			// body were assembled into f.payload upstream so they cannot be
			// split across goroutines mid-frame.
			_, err = ps.conn.Write(f.payload)
		} else {
			err = wsutil.WriteServerText(ps.conn, f.payload)
		}
		ps.completeFrame(f, err)
		if err != nil {
			ps.failAll(ErrRelayClosed)
			_ = ps.conn.Close()
			if ps.onWriteFailure != nil {
				ps.onWriteFailure(ps, err)
			} else {
				ps.close()
			}
			return
		}
	}
}

func (ps *providerSession) completeFrame(f providerFrame, err error) {
	if f.result == nil {
		return
	}
	select {
	case f.result <- err:
	default:
	}
}

func (ps *providerSession) close() {
	ps.closeOnce.Do(func() {
		ps.writeMu.Lock()
		// Publish the closed-state to isOpen() (which reads closedCh lock-free)
		// BEFORE flipping ps.closed, both under writeMu. This makes isOpen() a
		// conservative signal: it can only observe closedCh-closed at-or-before
		// dispatch begins rejecting on ps.closed, so there is never a window where
		// isOpen() returns true while enqueueFrame would return ErrRelayClosed (the
		// canary floor must not count a session dispatch has already given up on).
		close(ps.closedCh)
		ps.closed = true
		close(ps.writeCh)
		ps.writeMu.Unlock()
		ps.failAll(ErrRelayClosed)
	})
}

// isOpen reports whether the session has not yet been closed. Lock-free — a
// non-blocking receive on closedCh (which close() closes) — so it is safe to call
// from under the registry lock (canaryBuyerServing / the FR-CAN22 floor). Dispatch
// to a closed-but-not-yet-deleted session returns ErrRelayClosed, so such a session
// must not count as buyer-serving.
func (ps *providerSession) isOpen() bool {
	select {
	case <-ps.closedCh:
		return false
	default:
		return true
	}
}

func (ps *providerSession) send(payload []byte) error {
	return ps.enqueueFrame(providerFrame{payload: payload})
}

func (ps *providerSession) sendProbe(payload []byte, timeout time.Duration) error {
	if err := ps.probeWriter(timeout); err != nil {
		return err
	}
	return ps.send(payload)
}

// probeWriter writes a ping and waits for it to reach the socket, when write
// probes are enabled. Encrypted dispatch runs it before sealing (#2245): a
// sealed frame must be queued in the same tier2Mu section that assigned its
// C2P sequence number, never after a wait.
func (ps *providerSession) probeWriter(timeout time.Duration) error {
	if timeout <= 0 || !ps.probeWrites {
		return nil
	}
	frame, err := providerWriteProbeFrame()
	if err != nil {
		return err
	}
	return ps.writeProbe(frame, timeout)
}

func (ps *providerSession) writeProbe(rawFrame []byte, timeout time.Duration) error {
	result := make(chan error, 1)
	if err := ps.enqueueFrame(providerFrame{raw: true, payload: rawFrame, writeLimit: timeout, result: result}); err != nil {
		return err
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case err := <-result:
		if err != nil {
			return ErrRelayClosed
		}
		return nil
	case <-timer.C:
		_ = ps.conn.Close()
		ps.close()
		return ErrRelayClosed
	}
}

func providerWriteProbeFrame() ([]byte, error) {
	var buf bytes.Buffer
	if err := gobwas.WriteFrame(&buf, gobwas.NewPingFrame([]byte("probe"))); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// sendHandshakeAck writes hello_ack / auth_response v2 ahead of every text
// frame held while the ack was pending, then lifts the hold. It waits for the
// ack frame itself to flush so a post-ack close cannot strand accepted
// credentials behind a queued close frame.
func (ps *providerSession) sendHandshakeAck(payload []byte) error {
	ackResult := make(chan error, 1)
	ps.writeMu.Lock()
	if ps.closed {
		ps.writeMu.Unlock()
		return ErrRelayClosed
	}
	held := append([]providerFrame{{payload: payload, result: ackResult}}, ps.preAck...)
	if len(held) > cap(ps.writeCh)-len(ps.writeCh) {
		ps.writeMu.Unlock()
		return ErrRelayBackpressure
	}
	for _, f := range held {
		ps.writeCh <- f
	}
	ps.ackPending = false
	ps.preAck = nil
	ps.writeMu.Unlock()
	select {
	case err := <-ackResult:
		if err != nil {
			return ErrRelayClosed
		}
		return nil
	case <-ps.closedCh:
		return ErrRelayClosed
	}
}

// enqueueRaw queues a pre-baked WS frame (header + body, already assembled by
// the caller) for runWriter to emit with a single conn.Write. Used by the
// post-handshake control-frame handler and by server-initiated Close paths so
// reactive PONG / Close / shutdown frames cannot interleave with an in-flight
// text frame from the writer.
func (ps *providerSession) enqueueRaw(rawFrame []byte) error {
	return ps.enqueueFrame(providerFrame{raw: true, payload: rawFrame})
}

func (ps *providerSession) enqueueFrame(f providerFrame) error {
	ps.writeMu.Lock()
	defer ps.writeMu.Unlock()
	if ps.closed {
		return ErrRelayClosed
	}
	if !f.raw && ps.maxTextFrameBytes > 0 && int64(len(f.payload)) > ps.maxTextFrameBytes {
		// Writing it would make the provider close the whole session
		// (SPEC-001-R012). Refuse this frame only.
		return ErrProviderFrameTooLarge
	}
	if ps.ackPending && !f.raw {
		// Leave room for the ack itself in writeCh at flush time.
		if len(ps.preAck) >= cap(ps.writeCh)-1 {
			return ErrRelayBackpressure
		}
		ps.preAck = append(ps.preAck, f)
		return nil
	}
	select {
	case ps.writeCh <- f:
		return nil
	default:
		return ErrRelayBackpressure
	}
}

func (ps *providerSession) addActive(requestID string, maxConcurrency int, stream bool) (*relayActive, error) {
	ps.activeMu.Lock()
	defer ps.activeMu.Unlock()
	if ps.httpOnly {
		return nil, ErrRelayNAKFallback
	}
	if _, exists := ps.active[requestID]; exists {
		return nil, errors.New("duplicate active request_id")
	}
	if maxConcurrency > 0 && len(ps.active) >= maxConcurrency {
		return nil, ErrRelayBackpressure
	}
	active := &relayActive{
		requestID:        requestID,
		stream:           stream,
		cancelTerminal:   make(chan InferenceResponseEnd, 1),
		noCancelTerminal: make(chan struct{}),
		chunks:           make(chan InferenceResponseChunk, 256),
		done:             make(chan InferenceResponseEnd, 1),
		errs:             make(chan error, 1),
		validations:      make(chan RelayBlindValidation, 2),
		progress:         make(chan struct{}, 1),
	}
	ps.active[requestID] = active
	return active, nil
}

func (ps *providerSession) removeActive(requestID string) (*relayActive, bool) {
	return ps.retireActive(requestID, false)
}

// retireActive removes and retires an active request in one critical
// section. armCancel keeps a one-shot slot for the provider's "cancelled"
// terminal on the retired entry, so no frame can arrive in between; any other
// retirement signals that no cancel terminal will follow.
func (ps *providerSession) retireActive(requestID string, armCancel bool) (*relayActive, bool) {
	ps.activeMu.Lock()
	active, ok := ps.active[requestID]
	if ok {
		delete(ps.active, requestID)
		ps.markRetiredLocked(active, time.Now())
		if armCancel {
			retired := ps.retired[requestID]
			retired.cancelTerminal = active.cancelTerminal
			ps.retired[requestID] = retired
		}
	}
	ps.activeMu.Unlock()
	if ok {
		if !armCancel && active.noCancelTerminal != nil {
			close(active.noCancelTerminal)
		}
		ps.signalActiveChanged()
	}
	return active, ok
}

func (ps *providerSession) markRetiredLocked(active *relayActive, now time.Time) {
	if active == nil || strings.TrimSpace(active.requestID) == "" {
		return
	}
	cutoff := now.Add(-ps.retiredTTL)
	// Eviction prefers the oldest entry without an armed cancel terminal, so a
	// burst of retirements does not cost a buyer-cancel waiter its receipt.
	oldestID, oldestArmed := "", true
	var oldestAt time.Time
	for id, retired := range ps.retired {
		if retired.retiredAt.Before(cutoff) {
			delete(ps.retired, id)
			continue
		}
		armed := retired.cancelTerminal != nil
		if oldestID == "" || (oldestArmed && !armed) || (armed == oldestArmed && retired.retiredAt.Before(oldestAt)) {
			oldestID, oldestArmed, oldestAt = id, armed, retired.retiredAt
		}
	}
	if _, replacing := ps.retired[active.requestID]; !replacing && len(ps.retired) >= maxRetiredRelayRequests {
		delete(ps.retired, oldestID)
	}
	ps.retired[active.requestID] = retiredRelayRequest{
		stream:    active.stream,
		retiredAt: now,
	}
}

func (ps *providerSession) recentlyRetired(requestID string) (retiredRelayRequest, bool) {
	ps.activeMu.Lock()
	defer ps.activeMu.Unlock()
	retired, ok := ps.retired[requestID]
	if !ok {
		return retiredRelayRequest{}, false
	}
	if time.Since(retired.retiredAt) > ps.retiredTTL {
		delete(ps.retired, requestID)
		return retiredRelayRequest{}, false
	}
	return retired, true
}

func (ps *providerSession) failActive(requestID string, err error) {
	active, ok := ps.removeActive(requestID)
	if !ok {
		return
	}
	select {
	case active.errs <- err:
	default:
	}
	close(active.chunks)
}

func (ps *providerSession) failActiveOrAll(requestID string, err error) {
	if strings.TrimSpace(requestID) == "" {
		ps.failAll(err)
		return
	}
	if _, ok := ps.activeFor(requestID); !ok {
		ps.failAll(err)
		return
	}
	ps.failActive(requestID, err)
}

func (ps *providerSession) cancelActive(requestID string, reason string, err error) bool {
	// A buyer_disconnected cancel is armed in the same critical section that
	// retires the request, before the cancel_request is sent.
	active, ok := ps.retireActive(requestID, reason == "buyer_disconnected")
	if !ok {
		return false
	}
	b, _ := json.Marshal(CancelRequest{Type: "cancel_request", RequestID: requestID, Reason: reason, DeliveredOutputBytes: active.deliveredOutput.sealFor(reason)})
	_ = ps.send(b)
	if err != nil {
		select {
		case active.errs <- err:
		default:
		}
	}
	close(active.chunks)
	return true
}

// hasPendingCancelTerminal reports whether a retired request still waits for
// its cancel terminal, which the provider encrypts under the current key.
func (ps *providerSession) hasPendingCancelTerminal() bool {
	ps.activeMu.Lock()
	defer ps.activeMu.Unlock()
	for _, retired := range ps.retired {
		if retired.cancelTerminal != nil && time.Since(retired.retiredAt) < cancelTerminalRekeyHold {
			return true
		}
	}
	return false
}

// deliverCancelTerminal hands a retired request's "cancelled" terminal frame
// to the buyer handler waiting on RelayStream.CancelTerminal. A "complete"
// terminal is delivered the same way: the provider finished before the cancel
// reached it (a buyer that closed right after the stream's final [DONE]), and
// the buyer handler decides what it settles (#2084 VM acceptance V-3). Any
// other frame, or a second one, is not delivered.
// prepare runs once the cancelled terminal is claimed for delivery, before the
// waiter receives it; the shard group attestation check (SPEC-051-R019) runs
// there so a group head's cancel receipt is verified like any other terminal.
func (ps *providerSession) deliverCancelTerminal(end InferenceResponseEnd, prepare func(InferenceResponseEnd) InferenceResponseEnd) bool {
	if end.Status != "cancelled" && end.Status != "complete" {
		return false
	}
	ps.activeMu.Lock()
	retired, ok := ps.retired[end.RequestID]
	if !ok || retired.cancelTerminal == nil || time.Since(retired.retiredAt) > ps.retiredTTL {
		ps.activeMu.Unlock()
		return false
	}
	ch := retired.cancelTerminal
	retired.cancelTerminal = nil
	ps.retired[end.RequestID] = retired
	ps.activeMu.Unlock()
	if prepare != nil {
		end = prepare(end)
	}
	select {
	case ch <- end:
	default:
	}
	ps.signalActiveChanged()
	return true
}

func (ps *providerSession) activeFor(requestID string) (*relayActive, bool) {
	ps.activeMu.Lock()
	defer ps.activeMu.Unlock()
	active, ok := ps.active[requestID]
	return active, ok
}

func (ps *providerSession) hasActive() bool {
	ps.activeMu.Lock()
	defer ps.activeMu.Unlock()
	return len(ps.active) > 0
}

func (ps *providerSession) failAll(err error) {
	ps.activeMu.Lock()
	active := make([]*relayActive, 0, len(ps.active))
	for requestID, a := range ps.active {
		active = append(active, a)
		delete(ps.active, requestID)
	}
	ps.activeMu.Unlock()
	if len(active) > 0 {
		ps.signalActiveChanged()
	}
	for _, a := range active {
		if a.noCancelTerminal != nil {
			close(a.noCancelTerminal)
		}
		select {
		case a.errs <- err:
		default:
		}
		close(a.chunks)
	}
}

func (ps *providerSession) signalActiveChanged() {
	select {
	case ps.activeChanged <- struct{}{}:
	default:
	}
}

func (ps *providerSession) useTier2Session(session *pool.Tier2Session) {
	if session == nil {
		return
	}
	ps.tier2Mu.Lock()
	if ps.tier2 == nil {
		ps.tier2 = session
	}
	ps.tier2Mu.Unlock()
}

func (ps *providerSession) tier2KeyEpochIsStale(kid string) bool {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	return ps.tier2 == nil || kid != ps.tier2.KeyID
}

func (ps *providerSession) hasTier2Session() bool {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	return ps.tier2 != nil
}

func (ps *providerSession) sealInferenceRequest(provider pool.Provider, requestID string, body []byte, stream bool, settlement *SettlementReceiptMetadata, conversationKey string) ([]byte, error) {
	return ps.sealInferenceRequestWithRelayBlind(provider, requestID, body, stream, settlement, conversationKey, nil, nil)
}

func (ps *providerSession) sealInferenceRequestWithRelayBlind(provider pool.Provider, requestID string, body []byte, stream bool, settlement *SettlementReceiptMetadata, conversationKey string, maxOutputTokens *int, relayBlind *RelayBlindDispatchContext) ([]byte, error) {
	return ps.sealInferenceRequestWithConversationCache(provider, requestID, body, stream, settlement, conversationKey, false, maxOutputTokens, relayBlind)
}

func (ps *providerSession) sealInferenceRequestWithConversationCache(provider pool.Provider, requestID string, body []byte, stream bool, settlement *SettlementReceiptMetadata, conversationKey string, conversationCacheOnly bool, maxOutputTokens *int, relayBlind *RelayBlindDispatchContext) ([]byte, error) {
	return ps.sealInferenceRequestWithFleetCache(provider, requestID, body, stream, settlement, conversationKey, conversationCacheOnly, nil, maxOutputTokens, relayBlind)
}

func (ps *providerSession) sealInferenceRequestWithFleetCache(provider pool.Provider, requestID string, body []byte, stream bool, settlement *SettlementReceiptMetadata, conversationKey string, conversationCacheOnly bool, fleetCache *FleetCacheGrant, maxOutputTokens *int, relayBlind *RelayBlindDispatchContext) ([]byte, error) {
	return ps.sealInferenceRequestFrame(provider, requestID, body, stream, settlement, conversationKey, conversationCacheOnly, fleetCache, maxOutputTokens, relayBlind, nil)
}

// sealInferenceRequestFrame builds the inference_request frame. A non-nil
// enqueue is called with the frame; for a sealed frame it runs before tier2Mu
// is released, so C2P sequence order equals write-queue order for every
// sender sharing the counter (#2245). enqueue must not block: enqueueFrame
// only takes writeMu and never waits on the network.
func (ps *providerSession) sealInferenceRequestFrame(provider pool.Provider, requestID string, body []byte, stream bool, settlement *SettlementReceiptMetadata, conversationKey string, conversationCacheOnly bool, fleetCache *FleetCacheGrant, maxOutputTokens *int, relayBlind *RelayBlindDispatchContext, enqueue func([]byte)) ([]byte, error) {
	conversationKey = strings.TrimSpace(conversationKey)
	conversationCacheOnly = conversationCacheOnly && conversationKey != ""
	ps.tier2Mu.Lock()
	session := ps.tier2
	if session == nil {
		ps.tier2Mu.Unlock()
		msg := InferenceRequest{
			Type:                  "inference_request",
			RequestID:             requestID,
			Stream:                stream,
			ServedModelID:         provider.ServedModelID,
			Body:                  string(body),
			MaxOutputTokens:       maxOutputTokens,
			Settlement:            settlement,
			ConversationKey:       conversationKey,
			FleetCache:            fleetCache,
			ConversationCacheOnly: conversationCacheOnly,
			BodyEncoding:          relayBlindBodyEncoding(relayBlind),
			RelayBlindContext:     relayBlind,
			PrivacyClass:          relayBlindPrivacyClass(relayBlind),
			RelayBlindSettlement:  relayBlindSettlementMetadata(relayBlind),
		}
		frame, err := json.Marshal(msg)
		if err != nil {
			return nil, err
		}
		if ps.maxTextFrameBytes > 0 && int64(len(frame)) > ps.maxTextFrameBytes {
			return nil, ErrProviderFrameTooLarge
		}
		if enqueue != nil {
			enqueue(frame)
		}
		return frame, nil
	}
	defer ps.tier2Mu.Unlock()
	if session.C2PCounter == ^uint64(0) {
		return nil, errTier2C2PCounterExhausted
	}
	seq := session.C2PCounter
	aad := tier2.AEADFrameAAD{
		Type:       "inference_request",
		Direction:  "c2p",
		RequestID:  requestID,
		Stream:     stream,
		ProviderID: provider.ProviderID,
		AssignedID: provider.AssignedID,
		Seq:        seq,
	}
	plaintext, err := json.Marshal(encryptedInferencePlaintext{
		Type:                  "inference_request_plaintext",
		Body:                  string(body),
		MaxOutputTokens:       maxOutputTokens,
		ConversationKey:       conversationKey,
		FleetCache:            fleetCache,
		ConversationCacheOnly: conversationCacheOnly,
		BodyEncoding:          relayBlindBodyEncoding(relayBlind),
		RelayBlindContext:     relayBlind,
		PrivacyClass:          relayBlindPrivacyClass(relayBlind),
		RelayBlindSettlement:  relayBlindSettlementMetadata(relayBlind),
	})
	if err != nil {
		return nil, err
	}
	// SPEC-001-R012: size the frame before sealing, so an over-limit request
	// spends neither the sequence number nor a nonce and the session stays
	// in step with the provider.
	if ps.maxTextFrameBytes > 0 {
		sized, err := tier2.PillarBEnvelopeBodyForSize(session.KeyID, seq, aad, len(plaintext))
		if err != nil {
			return nil, err
		}
		frame, err := json.Marshal(encryptedInferenceRequest{
			Type:          "inference_request",
			RequestID:     requestID,
			Stream:        stream,
			ServedModelID: provider.ServedModelID,
			Encrypted:     true,
			Enc:           sized,
			Settlement:    settlement,
		})
		if err != nil {
			return nil, err
		}
		if int64(len(frame)) > ps.maxTextFrameBytes {
			return nil, ErrProviderFrameTooLarge
		}
	}
	envelope, err := tier2.SealPillarBFrame(session.C2PKey, session.C2PNonceBase, session.KeyID, seq, aad, plaintext)
	if err != nil {
		return nil, err
	}
	session.C2PCounter++
	frame, err := json.Marshal(encryptedInferenceRequest{
		Type:          "inference_request",
		RequestID:     requestID,
		Stream:        stream,
		ServedModelID: provider.ServedModelID,
		Encrypted:     true,
		Enc:           envelope.Enc,
		Settlement:    settlement,
	})
	if err != nil {
		return nil, err
	}
	if enqueue != nil {
		enqueue(frame)
	}
	return frame, nil
}

func relayBlindBodyEncoding(context *RelayBlindDispatchContext) string {
	if context == nil {
		return ""
	}
	return "relay-blind-request-v1"
}

// relayBlindSettlementMetadata is the SPEC-001-R005 member for a relay-blind
// dispatch that has an R-14 route snapshot; nil on every other frame.
func relayBlindSettlementMetadata(context *RelayBlindDispatchContext) *RelayBlindSettlementMetadata {
	if context == nil {
		return nil
	}
	return context.Settlement
}

func relayBlindPrivacyClass(context *RelayBlindDispatchContext) string {
	if context == nil {
		return ""
	}
	return context.PrivacyClass
}

func (ps *providerSession) openInferenceChunk(providerID, assignedID string, active *relayActive, aad tier2.AEADFrameAAD, envelope tier2.AEADEnvelope) (InferenceResponseChunk, error) {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if ps.tier2 == nil {
		return InferenceResponseChunk{}, errors.New("encrypted chunk for provider without tier2 session")
	}
	seq := aad.Seq
	if seq == ^uint64(0) {
		return InferenceResponseChunk{}, errors.New("tier2 p2c frame counter exhausted")
	}
	expectedAAD := tier2.AEADFrameAAD{
		Type:       "inference_response_chunk",
		Direction:  "p2c",
		RequestID:  active.requestID,
		Stream:     active.stream,
		ProviderID: providerID,
		AssignedID: assignedID,
		Seq:        seq,
	}
	if ps.tier2P2CSequenceOutsideWindow(seq) {
		return InferenceResponseChunk{}, errors.New("tier2 p2c frame sequence outside receive window")
	}
	if ps.tier2P2CSequenceSeen(seq) {
		return InferenceResponseChunk{}, errors.New("tier2 p2c frame replayed")
	}
	plaintext, err := tier2.OpenPillarBFrame(ps.tier2.P2CKey, ps.tier2.P2CNonceBase, ps.tier2.KeyID, seq, expectedAAD, envelope)
	if err != nil {
		return InferenceResponseChunk{}, err
	}
	responseChunkPlaintextEnvelope := ps.tier2.ResponseChunkPlaintextEnvelope
	ps.markTier2P2CSequenceSeen(seq)
	chunk, err := decodeEncryptedInferenceChunkPlaintext(active.requestID, seq, responseChunkPlaintextEnvelope, plaintext)
	if err != nil {
		return InferenceResponseChunk{}, err
	}
	return InferenceResponseChunk{
		Type:      "inference_response_chunk",
		RequestID: active.requestID,
		Seq:       chunk.Seq,
		Data:      chunk.Data,
	}, nil
}

func decodeEncryptedInferenceChunkPlaintext(requestID string, legacySeq uint64, responseChunkPlaintextEnvelope bool, plaintext []byte) (InferenceResponseChunk, error) {
	if !responseChunkPlaintextEnvelope {
		return legacyEncryptedInferenceChunk(requestID, legacySeq, plaintext)
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(plaintext, &fields); err != nil {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext envelope must be valid JSON")
	}
	var plaintextType string
	rawType, ok := fields["type"]
	if !ok {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext type is required")
	}
	if err := json.Unmarshal(rawType, &plaintextType); err != nil {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext type must be a string")
	}
	if plaintextType != "inference_response_chunk_plaintext" {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext type mismatch")
	}
	var envelope encryptedInferenceChunkPlaintextDecode
	if err := json.Unmarshal(plaintext, &envelope); err != nil {
		return InferenceResponseChunk{}, err
	}
	if envelope.Seq == nil {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext seq is required")
	}
	if *envelope.Seq < 0 {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext seq must be >= 0")
	}
	if envelope.Data == nil {
		return InferenceResponseChunk{}, errors.New("encrypted chunk plaintext data is required")
	}
	return InferenceResponseChunk{
		Type:      "inference_response_chunk",
		RequestID: requestID,
		Seq:       *envelope.Seq,
		Data:      *envelope.Data,
	}, nil
}

func legacyEncryptedInferenceChunk(requestID string, legacySeq uint64, plaintext []byte) (InferenceResponseChunk, error) {
	if legacySeq > uint64(^uint(0)>>1) {
		return InferenceResponseChunk{}, errors.New("legacy encrypted chunk seq overflows int")
	}
	return InferenceResponseChunk{
		Type:      "inference_response_chunk",
		RequestID: requestID,
		Seq:       int(legacySeq),
		Data:      string(plaintext),
	}, nil
}

func (ps *providerSession) openInferenceEnd(providerID, assignedID string, active *relayActive, aad tier2.AEADFrameAAD, envelope tier2.AEADEnvelope) (InferenceResponseEnd, error) {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if ps.tier2 == nil {
		return InferenceResponseEnd{}, errors.New("encrypted end for provider without tier2 session")
	}
	seq := aad.Seq
	if seq == ^uint64(0) {
		return InferenceResponseEnd{}, errors.New("tier2 p2c frame counter exhausted")
	}
	expectedAAD := tier2.AEADFrameAAD{
		Type:       "inference_response_end",
		Direction:  "p2c",
		RequestID:  active.requestID,
		Stream:     active.stream,
		ProviderID: providerID,
		AssignedID: assignedID,
		Seq:        seq,
	}
	if ps.tier2P2CSequenceOutsideWindow(seq) {
		return InferenceResponseEnd{}, errors.New("tier2 p2c frame sequence outside receive window")
	}
	if ps.tier2P2CSequenceSeen(seq) {
		return InferenceResponseEnd{}, errors.New("tier2 p2c frame replayed")
	}
	plaintext, err := tier2.OpenPillarBFrame(ps.tier2.P2CKey, ps.tier2.P2CNonceBase, ps.tier2.KeyID, seq, expectedAAD, envelope)
	if err != nil {
		return InferenceResponseEnd{}, err
	}
	ps.markTier2P2CSequenceSeen(seq)
	var end InferenceResponseEnd
	if err := json.Unmarshal(plaintext, &end); err != nil {
		return InferenceResponseEnd{}, err
	}
	return end, nil
}

func (ps *providerSession) openInferenceValidation(providerID, assignedID string, active *relayActive, aad tier2.AEADFrameAAD, envelope tier2.AEADEnvelope) (InferenceResponseValidation, error) {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if ps.tier2 == nil {
		return InferenceResponseValidation{}, errors.New("encrypted validation for provider without tier2 session")
	}
	seq := aad.Seq
	expectedAAD := tier2.AEADFrameAAD{Type: "inference_response_validation", Direction: "p2c", RequestID: active.requestID, Stream: active.stream, ProviderID: providerID, AssignedID: assignedID, Seq: seq}
	if seq == ^uint64(0) || ps.tier2P2CSequenceOutsideWindow(seq) || ps.tier2P2CSequenceSeen(seq) {
		return InferenceResponseValidation{}, errors.New("tier2 validation frame sequence invalid")
	}
	plaintext, err := tier2.OpenPillarBFrame(ps.tier2.P2CKey, ps.tier2.P2CNonceBase, ps.tier2.KeyID, seq, expectedAAD, envelope)
	if err != nil {
		return InferenceResponseValidation{}, err
	}
	ps.markTier2P2CSequenceSeen(seq)
	var validation InferenceResponseValidation
	if err := json.Unmarshal(plaintext, &validation); err != nil {
		return InferenceResponseValidation{}, err
	}
	return validation, nil
}

func relayBlindValidationMatches(expected *RelayBlindDispatchContext, validation RelayBlindValidation, state string) bool {
	return expected != nil && validation.State == state && validation.InputTokens >= 0 && validation.InputTokens <= expected.InputTokenUpperBound &&
		validation.ExecutionAuthDigest == expected.ExecutionAuthDigest && validation.EnvelopeDigest == expected.EnvelopeDigest &&
		validation.KID == expected.KID && validation.ProviderBindingDigest == expected.ProviderBindingDigest &&
		validation.BuyerBindingDigest == expected.BuyerBindingDigest && validation.AssignedSession == expected.AssignedSession &&
		validation.RequestID == expected.RequestID && validation.InputTokenUpperBound == expected.InputTokenUpperBound &&
		validation.MaxOutputTokens == expected.MaxOutputTokens
}

// consumeInactiveEncryptedFrame authenticates an encrypted p2c frame for a
// request that is no longer active: retired (stream from the retired entry) or
// unknown (stream from the frame's own AAD). P2C sequence numbers are one
// counter per key epoch shared by every request on the session, so an
// authentic frame consumes its slot like any other; dropping it unconsumed
// would leave a permanent hole that closes the session once the receive window
// fills. A frame from a key epoch the session no longer holds returns
// errTier2InactiveFrameStaleKey and touches no sequence state. Any other error
// is an AEAD failure on the current epoch.
func (ps *providerSession) consumeInactiveEncryptedFrame(providerID, assignedID string, stream bool, expectedType, expectedRequestID string, aad tier2.AEADFrameAAD, envelope tier2.AEADEnvelope) ([]byte, error) {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if ps.tier2 == nil || envelope.Enc.KID != ps.tier2.KeyID {
		return nil, errTier2InactiveFrameStaleKey
	}
	seq := aad.Seq
	if seq == ^uint64(0) {
		return nil, errors.New("tier2 p2c frame counter exhausted")
	}
	if aad.Type != expectedType {
		return nil, errors.New("tier2 retired frame type mismatch")
	}
	if aad.Direction != "p2c" {
		return nil, errors.New("tier2 retired frame direction mismatch")
	}
	if aad.RequestID != expectedRequestID {
		return nil, errors.New("tier2 retired frame request_id mismatch")
	}
	if aad.Stream != stream {
		return nil, errors.New("tier2 retired frame stream mismatch")
	}
	expectedAAD := tier2.AEADFrameAAD{
		Type:       expectedType,
		Direction:  "p2c",
		RequestID:  expectedRequestID,
		Stream:     stream,
		ProviderID: providerID,
		AssignedID: assignedID,
		Seq:        seq,
	}
	if ps.tier2P2CSequenceOutsideWindow(seq) {
		return nil, errors.New("tier2 p2c frame sequence outside receive window")
	}
	if ps.tier2P2CSequenceSeen(seq) {
		return nil, errors.New("tier2 p2c frame replayed")
	}
	plaintext, err := tier2.OpenPillarBFrame(ps.tier2.P2CKey, ps.tier2.P2CNonceBase, ps.tier2.KeyID, seq, expectedAAD, envelope)
	if err != nil {
		return nil, err
	}
	ps.markTier2P2CSequenceSeen(seq)
	return plaintext, nil
}

func (ps *providerSession) tier2P2CSequenceOutsideWindow(seq uint64) bool {
	if ps.tier2 == nil || seq <= ps.tier2.P2CCounter {
		return false
	}
	return seq-ps.tier2.P2CCounter > tier2MaxOutOfOrderP2CFrames
}

func (ps *providerSession) tier2P2CSequenceSeen(seq uint64) bool {
	if ps.tier2 == nil {
		return false
	}
	if seq < ps.tier2.P2CCounter {
		return true
	}
	if ps.tier2.P2CSeen == nil {
		return false
	}
	_, ok := ps.tier2.P2CSeen[seq]
	return ok
}

func (ps *providerSession) markTier2P2CSequenceSeen(seq uint64) {
	if ps.tier2 == nil {
		return
	}
	if seq == ps.tier2.P2CCounter {
		ps.tier2.P2CCounter++
		for {
			if ps.tier2.P2CSeen == nil {
				return
			}
			if _, ok := ps.tier2.P2CSeen[ps.tier2.P2CCounter]; !ok {
				return
			}
			delete(ps.tier2.P2CSeen, ps.tier2.P2CCounter)
			ps.tier2.P2CCounter++
		}
	}
	if seq < ps.tier2.P2CCounter {
		return
	}
	if ps.tier2.P2CSeen == nil {
		ps.tier2.P2CSeen = make(map[uint64]struct{})
	}
	ps.tier2.P2CSeen[seq] = struct{}{}
}

// markTier2RequestDispatched counts a dispatch against the current Tier-2
// epoch and returns that epoch, so a refusal can undo exactly this count.
func (ps *providerSession) markTier2RequestDispatched() *pool.Tier2Session {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if ps.tier2 != nil {
		ps.tier2.RequestsDispatched++
	}
	return ps.tier2
}

// unmarkTier2RequestDispatched undoes markTier2RequestDispatched on the epoch it
// counted against, for a request refused before anything was sealed or
// written (SPEC-001-R012), so refused requests never advance any epoch's
// request-count rekey trigger.
func (ps *providerSession) unmarkTier2RequestDispatched(epoch *pool.Tier2Session) {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if epoch != nil && epoch.RequestsDispatched > 0 {
		epoch.RequestsDispatched--
	}
}

func (ps *providerSession) tier2RekeyReason(now time.Time, cfg config.Tier2Config) (string, bool) {
	ps.tier2Mu.Lock()
	defer ps.tier2Mu.Unlock()
	if ps.tier2 == nil {
		return "", false
	}
	if cfg.EncryptedLegRekeyAfterRequests > 0 && ps.tier2.RequestsDispatched >= uint64(cfg.EncryptedLegRekeyAfterRequests) {
		return "request_threshold", true
	}
	if cfg.EncryptedLegRekeyAfterSeconds > 0 && !ps.tier2.StartedAt.IsZero() {
		deadline := ps.tier2.StartedAt.Add(time.Duration(cfg.EncryptedLegRekeyAfterSeconds) * time.Second)
		if !now.Before(deadline) {
			return "age_threshold", true
		}
	}
	return "", false
}

func (s *Server) closeProviderForTier2RekeyIfDrained(session *providerSession, providerID, assignedID, requestID string) {
	s.beginTier2RekeyIfDue(session, providerID, assignedID, requestID)
}

func (s *Server) newTier2RekeyExchange(session *providerSession, assignedID, requestID, reason string) *tier2RekeyExchange {
	rekeyID := uuid.NewString()
	exchange := &tier2RekeyExchange{
		id:        rekeyID,
		reason:    reason,
		requestID: requestID,
		phase:     "draining",
		done:      make(chan struct{}),
	}
	session.tier2Mu.Lock()
	current := session.tier2
	if current == nil {
		session.tier2Mu.Unlock()
		exchange.setupErr = ErrRelayClosed
		exchange.failureReason = "session_missing"
		return exchange
	}
	exchange.oldKID = current.KeyID
	if !current.InBandAEADRekeyV1 {
		session.tier2Mu.Unlock()
		exchange.setupErr = ErrRelayClosed
		exchange.failureReason = "unsupported"
		return exchange
	}
	selectedAEAD := current.AEADSuite
	responseChunkPlaintextEnvelope := current.ResponseChunkPlaintextEnvelope
	session.tier2Mu.Unlock()

	coordinatorPrivate, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		exchange.setupErr = err
		exchange.failureReason = "key_generation_failed"
		return exchange
	}
	request := AEADRekeyRequest{
		Type:                           "aead_rekey_request",
		Version:                        1,
		RekeyID:                        rekeyID,
		AssignedID:                     assignedID,
		Reason:                         reason,
		OldKID:                         exchange.oldKID,
		CoordinatorECDHPublicKey:       base64.RawURLEncoding.EncodeToString(coordinatorPrivate.PublicKey().Bytes()),
		SelectedAEAD:                   selectedAEAD,
		ResponseChunkPlaintextEnvelope: responseChunkPlaintextEnvelope,
	}
	exchange.coordinatorPrivate = coordinatorPrivate
	exchange.request = request
	return exchange
}

func (s *Server) beginTier2RekeyIfDue(session *providerSession, providerID, assignedID, requestID string) *tier2RekeyExchange {
	session.rekeyMu.Lock()
	if session.rekey != nil {
		exchange := session.rekey
		session.rekeyMu.Unlock()
		return exchange
	}
	reason, due := session.tier2RekeyReason(s.now(), s.tier2Config())
	if !due {
		session.rekeyMu.Unlock()
		return nil
	}
	exchange := s.newTier2RekeyExchange(session, assignedID, requestID, reason)
	session.rekey = exchange
	session.rekeyMu.Unlock()
	tier2.LogAEADRekey(s.log, providerID, assignedID, requestID, exchange.oldKID, reason)
	go s.runTier2Rekey(session, providerID, assignedID, exchange)
	return exchange
}

func (s *Server) runTier2Rekey(session *providerSession, providerID, assignedID string, exchange *tier2RekeyExchange) {
	barrierPoll := time.NewTicker(25 * time.Millisecond)
	defer barrierPoll.Stop()
	// Cancel terminals owed under the current key hold the rekey for at most
	// cancelTerminalRekeyHold in total once nothing else holds it, however
	// many buyer cancels keep arriving, so they cannot starve the rekey.
	var cancelHoldUntil time.Time
	for {
		if !session.hasActive() && !s.losslessnessProviderHasPending(providerID, assignedID) {
			if !session.hasPendingCancelTerminal() {
				break
			}
			if cancelHoldUntil.IsZero() {
				cancelHoldUntil = time.Now().Add(cancelTerminalRekeyHold)
			} else if !time.Now().Before(cancelHoldUntil) {
				break
			}
		}
		select {
		case <-session.activeChanged:
		case <-barrierPoll.C:
		case <-session.closedCh:
			s.failTier2Rekey(session, providerID, assignedID, exchange, "session_closed", ErrRelayClosed)
			return
		}
	}
	if exchange.setupErr != nil {
		s.failTier2Rekey(session, providerID, assignedID, exchange, exchange.failureReason, exchange.setupErr)
		return
	}

	session.rekeyMu.Lock()
	if session.rekey != exchange {
		session.rekeyMu.Unlock()
		return
	}
	exchange.request.ExpiresAt = s.now().Add(s.cfg.ProviderWSHandshakeTimeout()).UTC().Format(time.RFC3339Nano)
	exchange.phase = "requested"
	payload, err := json.Marshal(exchange.request)
	if err == nil {
		err = session.send(payload)
	}
	session.rekeyMu.Unlock()
	if err != nil {
		s.failTier2Rekey(session, providerID, assignedID, exchange, "request_send_failed", err)
		return
	}

	timer := time.NewTimer(s.cfg.ProviderWSHandshakeTimeout())
	defer timer.Stop()
	select {
	case <-exchange.done:
		return
	case <-session.closedCh:
		s.failTier2Rekey(session, providerID, assignedID, exchange, "session_closed", ErrRelayClosed)
	case <-timer.C:
		s.failTier2Rekey(session, providerID, assignedID, exchange, "timeout", ErrRelayTimeout)
	}
}

func (s *Server) failTier2Rekey(session *providerSession, providerID, assignedID string, exchange *tier2RekeyExchange, reason string, err error) bool {
	session.rekeyMu.Lock()
	if session.rekey != exchange {
		session.rekeyMu.Unlock()
		return false
	}
	s.pool.MarkState(providerID, assignedID, pool.StateUnavailable)
	s.sessions.Delete(sessionKey(providerID, assignedID))
	_ = session.conn.Close()
	exchange.err = err
	session.rekey = nil
	tier2.LogAEADRekeyFailed(s.log, providerID, assignedID, exchange.requestID, exchange.id, exchange.oldKID, reason)
	close(exchange.done)
	session.rekeyMu.Unlock()
	session.close()
	return true
}

func (s *Server) handleAEADRekeyResponse(providerID, assignedID string, payload []byte) {
	var response AEADRekeyResponse
	if err := json.Unmarshal(payload, &response); err != nil {
		s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("invalid aead_rekey_response")
		return
	}
	session, ok := s.storedSessionFor(providerID, assignedID)
	if !ok {
		return
	}

	session.rekeyMu.Lock()
	exchange := session.rekey
	if exchange == nil || exchange.phase != "requested" {
		session.rekeyMu.Unlock()
		s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("stale aead_rekey_response ignored")
		return
	}
	invalid := response.Type != "aead_rekey_response" || response.Version != 1 ||
		response.RekeyID != exchange.id || response.AssignedID != assignedID ||
		response.OldKID != exchange.oldKID || response.NewKID == "" || response.NewKID == exchange.oldKID
	expiresAt := mustParseRekeyExpiry(exchange.request.ExpiresAt)
	if invalid || expiresAt.IsZero() || !s.now().Before(expiresAt) {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "invalid_response_binding", ErrRelayAEADFailed)
		return
	}
	providerPublic, _, err := tier2.ParseX25519PublicKey(response.ProviderECDHPublicKey)
	if err != nil {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "invalid_provider_public_key", ErrRelayAEADFailed)
		return
	}
	keys, err := tier2.DerivePillarBKeys(exchange.coordinatorPrivate, providerPublic, providerID, assignedID, exchange.request.SelectedAEAD)
	if err != nil || keys.KeyID != response.NewKID {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "key_confirmation_mismatch", ErrRelayAEADFailed)
		return
	}
	proof := AEADRekeyProof{
		Type:                     "aead_rekey_proof",
		Version:                  1,
		RekeyID:                  exchange.id,
		ProviderID:               providerID,
		AssignedID:               assignedID,
		OldKID:                   exchange.oldKID,
		NewKID:                   keys.KeyID,
		ProviderECDHPublicKey:    response.ProviderECDHPublicKey,
		CoordinatorECDHPublicKey: exchange.request.CoordinatorECDHPublicKey,
		SelectedAEAD:             exchange.request.SelectedAEAD,
		ExpiresAt:                exchange.request.ExpiresAt,
	}
	proofBytes, err := json.Marshal(proof)
	if err != nil {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "proof_encode_failed", ErrRelayAEADFailed)
		return
	}
	commitAAD := tier2.AEADFrameAAD{
		Type:       "aead_rekey_commit",
		Direction:  "c2p",
		RequestID:  exchange.id,
		ProviderID: providerID,
		AssignedID: assignedID,
		Seq:        0,
	}
	commitEnvelope, err := tier2.SealPillarBFrame(keys.C2PKey, keys.C2PNonceBase, keys.KeyID, 0, commitAAD, proofBytes)
	if err != nil {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "commit_seal_failed", ErrRelayAEADFailed)
		return
	}
	next := &pool.Tier2Session{
		AEADSuite:                      keys.AEADSuite,
		ResponseChunkPlaintextEnvelope: exchange.request.ResponseChunkPlaintextEnvelope,
		InBandAEADRekeyV1:              true,
		C2PKey:                         keys.C2PKey,
		P2CKey:                         keys.P2CKey,
		C2PNonceBase:                   keys.C2PNonceBase,
		P2CNonceBase:                   keys.P2CNonceBase,
		C2PCounter:                     1,
		KeyID:                          keys.KeyID,
	}
	exchange.next = next
	exchange.proof = proofBytes
	exchange.phase = "commit_sent"
	commit := AEADRekeyConfirmation{
		Type:       "aead_rekey_commit",
		Version:    1,
		RekeyID:    exchange.id,
		AssignedID: assignedID,
		OldKID:     exchange.oldKID,
		NewKID:     keys.KeyID,
		Encrypted:  true,
		Enc:        commitEnvelope.Enc,
	}
	commitPayload, err := json.Marshal(commit)
	if err == nil {
		err = session.send(commitPayload)
	}
	session.rekeyMu.Unlock()
	if err != nil {
		s.failTier2Rekey(session, providerID, assignedID, exchange, "commit_send_failed", ErrRelayClosed)
	}
}

func (s *Server) handleAEADRekeyCommitted(providerID, assignedID string, payload []byte) {
	var committed AEADRekeyConfirmation
	if err := json.Unmarshal(payload, &committed); err != nil {
		s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("invalid aead_rekey_committed")
		return
	}
	session, ok := s.storedSessionFor(providerID, assignedID)
	if !ok {
		return
	}
	session.rekeyMu.Lock()
	exchange := session.rekey
	if exchange == nil || exchange.phase != "commit_sent" {
		session.rekeyMu.Unlock()
		s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Msg("stale aead_rekey_committed ignored")
		return
	}
	expiresAt := mustParseRekeyExpiry(exchange.request.ExpiresAt)
	if expiresAt.IsZero() || !s.now().Before(expiresAt) {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "commit_expired", ErrRelayAEADFailed)
		return
	}
	invalid := committed.Type != "aead_rekey_committed" || committed.Version != 1 || !committed.Encrypted ||
		committed.RekeyID != exchange.id || committed.AssignedID != assignedID ||
		committed.OldKID != exchange.oldKID || exchange.next == nil || committed.NewKID != exchange.next.KeyID
	if invalid {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "invalid_commit_binding", ErrRelayAEADFailed)
		return
	}
	committedAAD := tier2.AEADFrameAAD{
		Type:       "aead_rekey_committed",
		Direction:  "p2c",
		RequestID:  exchange.id,
		ProviderID: providerID,
		AssignedID: assignedID,
		Seq:        0,
	}
	plaintext, err := tier2.OpenPillarBFrame(exchange.next.P2CKey, exchange.next.P2CNonceBase, exchange.next.KeyID, 0, committedAAD, tier2.AEADEnvelope{Encrypted: true, Enc: committed.Enc})
	if err != nil || !bytes.Equal(plaintext, exchange.proof) {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "commit_proof_mismatch", ErrRelayAEADFailed)
		return
	}
	exchange.next.P2CCounter = 1
	session.tier2Mu.Lock()
	currentMatches := session.tier2 != nil && session.tier2.KeyID == exchange.oldKID
	session.tier2Mu.Unlock()
	exchange.next.StartedAt = s.now()
	if !currentMatches || !s.pool.ReplaceTier2Session(providerID, assignedID, exchange.oldKID, exchange.next) {
		session.rekeyMu.Unlock()
		s.failTier2Rekey(session, providerID, assignedID, exchange, "stale_session", ErrRelayClosed)
		return
	}
	session.tier2Mu.Lock()
	session.tier2 = exchange.next
	session.tier2Mu.Unlock()
	exchange.err = nil
	session.rekey = nil
	tier2.LogAEADRekeyCommitted(s.log, providerID, assignedID, exchange.requestID, exchange.id, exchange.oldKID, exchange.next.KeyID, exchange.reason)
	close(exchange.done)
	session.rekeyMu.Unlock()
}

func mustParseRekeyExpiry(raw string) time.Time {
	parsed, err := time.Parse(time.RFC3339Nano, raw)
	if err != nil {
		return time.Time{}
	}
	return parsed
}

func rekeyWaitError(ctx context.Context, exchange *tier2RekeyExchange) error {
	select {
	case <-exchange.done:
		return exchange.err
	case <-ctx.Done():
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return ErrRelayTimeout
		}
		return ErrRelayClosed
	}
}

func tier2RekeyWaiterLimit(maxConcurrency int) int {
	limit := maxConcurrency * 2
	if limit < 8 {
		return 8
	}
	if limit > 64 {
		return 64
	}
	return limit
}

// waitForTier2Rekey registers a bounded per-provider waiter while rekeyMu is
// held, then releases the gate for the duration of the context-aware wait.
func waitForTier2Rekey(ctx context.Context, session *providerSession, exchange *tier2RekeyExchange, maxConcurrency int) error {
	if session.rekeyWaiters >= tier2RekeyWaiterLimit(maxConcurrency) {
		session.rekeyMu.Unlock()
		return ErrRelayBackpressure
	}
	session.rekeyWaiters++
	session.rekeyMu.Unlock()
	err := rekeyWaitError(ctx, exchange)
	session.rekeyMu.Lock()
	session.rekeyWaiters--
	session.rekeyMu.Unlock()
	return err
}

func (s *Server) addTier2Active(ctx context.Context, session *providerSession, provider pool.Provider, requestID string, stream bool) (*relayActive, error) {
	for {
		session.rekeyMu.Lock()
		if exchange := session.rekey; exchange != nil {
			if err := waitForTier2Rekey(ctx, session, exchange, provider.MaxConcurrency); err != nil {
				return nil, err
			}
			continue
		}
		if reason, due := session.tier2RekeyReason(s.now(), s.tier2Config()); due {
			exchange := s.newTier2RekeyExchange(session, provider.AssignedID, requestID, reason)
			session.rekey = exchange
			tier2.LogAEADRekey(s.log, provider.ProviderID, provider.AssignedID, requestID, exchange.oldKID, reason)
			go s.runTier2Rekey(session, provider.ProviderID, provider.AssignedID, exchange)
			if err := waitForTier2Rekey(ctx, session, exchange, provider.MaxConcurrency); err != nil {
				return nil, err
			}
			continue
		}
		active, err := session.addActive(requestID, provider.MaxConcurrency, stream)
		if err == nil {
			active.tier2Epoch = session.markTier2RequestDispatched()
		}
		session.rekeyMu.Unlock()
		return active, err
	}
}

// consumeInactiveEncryptedFrame handles an encrypted p2c frame whose request_id
// is not active: a late frame for a retired request, or one the coordinator
// never issued or has already forgotten. SPEC-002 FR-P18.1 rule 1: it is
// discarded and never closes the WebSocket. It is still authenticated so its
// sequence slot is consumed; only a frame that claims the current key epoch and
// fails authentication is an AEAD failure (SPEC-008 §6.7.1). A late retired
// terminal still reaches a buyer-cancel waiter.
func (s *Server) consumeInactiveEncryptedFrame(session *providerSession, providerID, assignedID, frameType, requestID string, aad tier2.AEADFrameAAD, envelope tier2.AEADEnvelope) {
	retired, wasRetired := session.recentlyRetired(requestID)
	stream := aad.Stream
	reason := "unknown_request"
	if wasRetired {
		stream = retired.stream
		reason = "retired_request"
	}
	plaintext, err := session.consumeInactiveEncryptedFrame(providerID, assignedID, stream, frameType, requestID, aad, envelope)
	if errors.Is(err, errTier2InactiveFrameStaleKey) {
		s.logInactiveFrameDropped(session, providerID, assignedID, frameType, requestID, "stale_key_epoch", true)
		return
	}
	if err != nil {
		s.closeProviderForTier2AEADFailure(session, providerID, assignedID, inactiveFrameLogID(requestID), err.Error())
		return
	}
	if wasRetired && frameType == "inference_response_end" {
		var late InferenceResponseEnd
		if json.Unmarshal(plaintext, &late) == nil {
			late.RequestID = requestID
			if session.deliverCancelTerminal(late, func(e InferenceResponseEnd) InferenceResponseEnd {
				return s.applyShardGroupAttestation(providerID, assignedID, e)
			}) {
				return
			}
		}
	}
	s.logInactiveFrameDropped(session, providerID, assignedID, frameType, requestID, reason, true)
}

// inactiveFrameReason classifies a plaintext frame for a request that is not
// active, for the relay_inactive_frame_dropped log.
func (s *Server) inactiveFrameReason(session *providerSession, requestID string) string {
	if _, ok := session.recentlyRetired(requestID); ok {
		return "retired_request"
	}
	return "unknown_request"
}

// closeOrDropUndecodableFrame handles an encrypted frame whose AAD does not
// decode. Under the current key epoch that is an AEAD failure; under a key
// epoch the session no longer holds it is a stale frame that cannot touch the
// current sequence window, so it is dropped (SPEC-002-R010) unless its
// cleartext request_id names a request the coordinator is serving.
func (s *Server) closeOrDropUndecodableFrame(session *providerSession, providerID, assignedID, frameType, envelopeRequestID, kid, reason string) {
	_, active := session.activeFor(envelopeRequestID)
	if !active && session.tier2KeyEpochIsStale(kid) {
		s.logInactiveFrameDropped(session, providerID, assignedID, frameType, envelopeRequestID, "stale_key_epoch", true)
		return
	}
	s.closeProviderForTier2AEADFailure(session, providerID, assignedID, inactiveFrameLogID(envelopeRequestID), reason)
}

// inactiveFrameLogID is the request_id as logged for a frame the coordinator
// is not serving. The coordinator never issues an ID with control characters
// or longer than this, so such an ID is replaced rather than logged.
func inactiveFrameLogID(requestID string) string {
	const maxLoggedRequestIDBytes = 128
	if containsControlChar(requestID) || len(requestID) > maxLoggedRequestIDBytes {
		return "invalid"
	}
	return requestID
}

// logInactiveFrameDropped counts every inactive-frame drop and logs at most one
// per session per inactiveFrameLogInterval, carrying the drops it suppressed,
// so a provider flooding stale frames cannot amplify coordinator logging.
func (s *Server) logInactiveFrameDropped(session *providerSession, providerID, assignedID, frameType, requestID, reason string, encrypted bool) {
	relayInactiveFrameDroppedTotal.Add(1)
	suppressed, ok := session.allowInactiveFrameLog(time.Now())
	if !ok {
		return
	}
	requestID = inactiveFrameLogID(requestID)
	msg := "unknown " + frameType + " request_id dropped"
	if reason == "retired_request" {
		msg = "late " + frameType + " for retired request dropped"
		if encrypted {
			msg = "late encrypted " + frameType + " for retired request dropped"
		}
	}
	s.log.Warn().
		Str("event", "relay_inactive_frame_dropped").
		Str("provider_id", providerID).
		Str("assigned_id", assignedID).
		Str("request_id", requestID).
		Str("frame_type", frameType).
		Str("reason", reason).
		Bool("encrypted", encrypted).
		Uint64("suppressed_since_last", suppressed).
		Msg(msg)
}

const inactiveFrameLogInterval = time.Second

func (ps *providerSession) allowInactiveFrameLog(now time.Time) (uint64, bool) {
	ps.inactiveLogMu.Lock()
	defer ps.inactiveLogMu.Unlock()
	if !ps.inactiveLogAt.IsZero() && now.Sub(ps.inactiveLogAt) < inactiveFrameLogInterval {
		ps.inactiveLogSuppressed++
		return 0, false
	}
	suppressed := ps.inactiveLogSuppressed
	ps.inactiveLogAt, ps.inactiveLogSuppressed = now, 0
	return suppressed, true
}

const warmModelsRejectedLogInterval = time.Minute

func (ps *providerSession) allowWarmModelsRejectedLog(now time.Time) (uint64, bool) {
	ps.inactiveLogMu.Lock()
	defer ps.inactiveLogMu.Unlock()
	if !ps.warmModelsLogAt.IsZero() && now.Sub(ps.warmModelsLogAt) < warmModelsRejectedLogInterval {
		ps.warmModelsLogSuppressed++
		return 0, false
	}
	suppressed := ps.warmModelsLogSuppressed
	ps.warmModelsLogAt, ps.warmModelsLogSuppressed = now, 0
	return suppressed, true
}

func (s *Server) closeProviderForTier2AEADFailure(session *providerSession, providerID, assignedID, requestID, reason string) {
	tier2.LogAEADDecryptFailed(s.log, providerID, assignedID, requestID, reason)
	s.closeProviderForTier2SessionFailure(session, providerID, assignedID, requestID, "aead_decrypt_failed", ErrRelayAEADFailed)
}

// closeProviderForUnsentC2PFrame ends a session whose sealed C2P frame was
// not queued. Sealing spent a C2P sequence number the provider will never
// see, so every later frame would fail to open; ending the session now is
// the same handling dispatchInference applies (c2p_frame_not_sent).
func (s *Server) closeProviderForUnsentC2PFrame(session *providerSession, provider pool.Provider, requestID string, err error) {
	if errors.Is(err, ErrRelayClosed) {
		s.handleProviderWriteFailure(session, err)
		return
	}
	s.closeProviderForTier2SessionFailure(session, provider.ProviderID, provider.AssignedID, requestID, "c2p_frame_not_sent", ErrRelayClosed)
}

func (s *Server) closeProviderForTier2SessionFailure(session *providerSession, providerID, assignedID, requestID, reason string, relayErr error) {
	tier2.LogEncryptedLegSessionClosed(s.log, providerID, assignedID, requestID, reason)
	session.failActiveOrAll(requestID, relayErr)
	s.pool.MarkState(providerID, assignedID, pool.StateUnavailable)
	s.sessions.Delete(sessionKey(providerID, assignedID))
	_ = session.conn.Close()
	session.close()
}

func (s *Server) DispatchInference(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool) (*RelayStream, error) {
	return s.dispatchInference(ctx, provider, requestID, body, stream, nil, nil)
}

func (s *Server) DispatchInferenceWithSettlement(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool, settlement *SettlementReceiptMetadata) (*RelayStream, error) {
	return s.dispatchInference(ctx, provider, requestID, body, stream, settlement, nil)
}

func (s *Server) DispatchRelayBlindInference(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool, relayContext RelayBlindDispatchContext) (*RelayStream, error) {
	if requestID == "" || relayContext.RequestID != requestID || relayContext.AssignedSession != provider.AssignedID {
		return nil, ErrRelayBlindEvidence
	}
	return s.dispatchInference(ctx, provider, requestID, body, stream, nil, &relayContext)
}

func (s *Server) dispatchInference(ctx context.Context, provider pool.Provider, requestID string, body []byte, stream bool, settlementMetadata *SettlementReceiptMetadata, relayContext *RelayBlindDispatchContext) (*RelayStream, error) {
	// Settlement receipts bind request_id to the durable route snapshot.
	// Preserve that canonical ID on the wire; adding the legacy relay prefix
	// would make the outer request and signed settlement metadata disagree,
	// causing current providers to reject the request before inference.
	if settlementMetadata != nil {
		if requestID == "" || settlementMetadata.RequestID != requestID {
			return nil, ErrRelaySettlementIDMismatch
		}
	} else if relayContext == nil && !strings.HasPrefix(requestID, "req-") {
		requestID = "req-" + requestID
	}
	session, ok := s.sessionFor(provider.ProviderID, provider.AssignedID)
	if !ok {
		return nil, ErrRelayClosed
	}
	if provider.EncryptedLeg {
		session.useTier2Session(provider.Tier2Session)
	}
	var active *relayActive
	var err error
	if provider.EncryptedLeg {
		active, err = s.addTier2Active(ctx, session, provider, requestID, stream)
	} else {
		active, err = session.addActive(requestID, provider.MaxConcurrency, stream)
	}
	if err != nil {
		return nil, err
	}
	active.relayBlind = relayContext
	// The boundary exists, with its tracking expectation, before the
	// context watcher below can fire.
	active.deliveredOutput = newDeliveredOutputBoundary(ctx)
	s.extendProviderReadDeadlineForActive(provider)
	var maxOutputTokens *int
	if limit, ok := MaxOutputTokensFromContext(ctx); ok {
		// Older provider CLIs do not accept a ceiling of 0 or 1. The provider
		// takes the lower of this and the body's own max_tokens.
		limit = max(limit, minWireMaxOutputTokens)
		maxOutputTokens = &limit
	}
	// Probe before sealing, then seal and queue in one tier2Mu section, so a
	// slow probe cannot let a later-sealed frame reach the provider first
	// (#2245). Nothing is sealed yet if the probe fails.
	if err := session.probeWriter(providerDispatchWriteProbeTimeout); err != nil {
		session.removeActive(requestID)
		session.unmarkTier2RequestDispatched(active.tier2Epoch)
		if errors.Is(err, ErrRelayClosed) {
			s.handleProviderWriteFailure(session, err)
		}
		return nil, err
	}
	var sendErr error
	_, err = session.sealInferenceRequestFrame(provider, requestID, body, stream, settlementMetadata, ConversationKeyFromContext(ctx), ConversationCacheOnlyFromContext(ctx), FleetCacheFromContext(ctx), maxOutputTokens, relayContext, func(frame []byte) {
		sendErr = session.send(frame)
	})
	if err != nil {
		if errors.Is(err, errTier2C2PCounterExhausted) {
			s.closeProviderForTier2SessionFailure(session, provider.ProviderID, provider.AssignedID, requestID, "counter_exhausted", ErrRelayAEADFailed)
			return nil, ErrRelayAEADFailed
		}
		session.removeActive(requestID)
		if errors.Is(err, ErrProviderFrameTooLarge) {
			session.unmarkTier2RequestDispatched(active.tier2Epoch)
		}
		return nil, err
	}
	if err := sendErr; err != nil {
		session.removeActive(requestID)
		if errors.Is(err, ErrRelayClosed) {
			s.handleProviderWriteFailure(session, err)
			return nil, err
		}
		if active.tier2Epoch != nil {
			// The frame was sealed, spending a C2P sequence number the
			// provider will never see; later frames could not open. End the
			// session instead of leaving it out of step.
			s.closeProviderForTier2SessionFailure(session, provider.ProviderID, provider.AssignedID, requestID, "c2p_frame_not_sent", ErrRelayClosed)
			return nil, ErrRelayClosed
		}
		return nil, err
	}
	cancel := func(reason string) {
		if reason == "" {
			reason = "buyer_disconnected"
		}
		if session.cancelActive(requestID, reason, nil) {
			s.closeProviderForTier2RekeyIfDrained(session, provider.ProviderID, provider.AssignedID, requestID)
		}
	}
	go func() {
		<-ctx.Done()
		switch {
		case errors.Is(ctx.Err(), context.DeadlineExceeded):
			if session.cancelActive(requestID, "timeout", ErrRelayTimeout) {
				s.closeProviderForTier2RekeyIfDrained(session, provider.ProviderID, provider.AssignedID, requestID)
			}
		default:
			if session.cancelActive(requestID, "buyer_disconnected", ErrRelayClosed) {
				s.closeProviderForTier2RekeyIfDrained(session, provider.ProviderID, provider.AssignedID, requestID)
			}
		}
	}()
	chunks, done := active.delivered(ctx)
	return &RelayStream{
		RequestID:        requestID,
		Chunks:           chunks,
		Done:             done,
		Errors:           active.errs,
		Validations:      active.validations,
		Progress:         active.progress,
		CancelTerminal:   active.cancelTerminal,
		noCancelTerminal: active.noCancelTerminal,
		cancel:           cancel,
		deliveredOutput:  active.deliveredOutput,
	}, nil
}

// handleInferenceProgress consumes a SPEC-001-R015 inference_response_progress
// frame. It carries only a request ID, so it is accepted in plaintext on every
// session (Tier-2 included) and never closes one. It counts only for a
// streaming request active on the sending session; anything else is dropped
// without logging, since a late progress frame is expected after a terminal.
func (s *Server) handleInferenceProgress(providerID, assignedID string, payload []byte) {
	var frame struct {
		RequestID string `json:"request_id"`
	}
	if err := json.Unmarshal(payload, &frame); err != nil || frame.RequestID == "" || containsControlChar(frame.RequestID) {
		return
	}
	session, ok := s.sessionFor(providerID, assignedID)
	if !ok {
		return
	}
	active, ok := session.activeFor(frame.RequestID)
	if !ok || !active.stream || active.progress == nil {
		return
	}
	select {
	case active.progress <- struct{}{}:
	default:
	}
}

func (s *Server) handleInferenceChunk(providerID, assignedID string, payload []byte) {
	var envelope encryptedInferenceResponseChunk
	if err := json.Unmarshal(payload, &envelope); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("invalid inference_response_chunk")
		return
	}
	// SPEC-002 v1.5.1 R-2 / issue #197 R6 code: reject control-character
	// payloads in envelope.RequestID and decoded AAD request_id BEFORE any
	// log statement or tier2 log helper call. Otherwise a malicious
	// provider can route through the encrypted-frame failure paths
	// (closeProviderForTier2AEADFailure, LogAEADDecryptFailed,
	// LogEncryptedLegSessionClosed) and reach structured logs with raw
	// C1/CSI before the post-parse containsControlChar check fires.
	// An encrypted frame is routed by its AAD request_id and must still be
	// authenticated to consume its sequence slot (SPEC-002-R010); its cleartext
	// envelope.request_id is only logged through inactiveFrameLogID.
	session, ok := s.sessionFor(providerID, assignedID)
	if !ok {
		s.log.Warn().Str("provider_id", providerID).Str("request_id", inactiveFrameLogID(envelope.RequestID)).Msg("chunk from unknown provider session")
		return
	}
	if !envelope.Encrypted && containsControlChar(envelope.RequestID) {
		s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_chunk", envelope.RequestID, "unknown_request", false)
		return
	}
	var chunk InferenceResponseChunk
	if envelope.Encrypted {
		aad, _, err := tier2.DecodeAEADAAD(envelope.Enc.AAD)
		if err != nil {
			s.closeOrDropUndecodableFrame(session, providerID, assignedID, "inference_response_chunk", envelope.RequestID, envelope.Enc.KID, err.Error())
			return
		}
		requestID := aad.RequestID
		if requestID == "" {
			requestID = envelope.RequestID
		}
		active, ok := session.activeFor(requestID)
		if !ok {
			s.consumeInactiveEncryptedFrame(session, providerID, assignedID, "inference_response_chunk", requestID, aad, tier2.AEADEnvelope{Encrypted: true, Enc: envelope.Enc})
			return
		}
		chunk, err = session.openInferenceChunk(providerID, assignedID, active, aad, tier2.AEADEnvelope{Encrypted: true, Enc: envelope.Enc})
		if err != nil {
			s.closeProviderForTier2AEADFailure(session, providerID, assignedID, requestID, err.Error())
			return
		}
	} else if session.hasTier2Session() {
		requestID := envelope.RequestID
		if _, exists := session.activeFor(requestID); !exists {
			s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_chunk", requestID, s.inactiveFrameReason(session, requestID), false)
			return
		}
		tier2.LogAEADDecryptFailed(s.log, providerID, assignedID, requestID, "tier2 encrypted response chunk required")
		tier2.LogEncryptedLegSessionClosed(s.log, providerID, assignedID, requestID, "unencrypted_tier2_frame")
		session.failActiveOrAll(envelope.RequestID, ErrRelayAEADFailed)
		s.pool.MarkState(providerID, assignedID, pool.StateUnavailable)
		s.sessions.Delete(sessionKey(providerID, assignedID))
		_ = session.conn.Close()
		session.close()
		return
	} else if err := json.Unmarshal(payload, &chunk); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("invalid inference_response_chunk")
		return
	}
	if containsControlChar(chunk.RequestID) {
		s.log.Warn().Str("provider_id", providerID).Msg("invalid inference_response_chunk request_id (control chars)")
		return
	}
	active, ok := session.activeFor(chunk.RequestID)
	if !ok {
		s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_chunk", chunk.RequestID, s.inactiveFrameReason(session, chunk.RequestID), false)
		return
	}
	if s.relayChunkWouldExceed(active, len([]byte(chunk.Data))) {
		relayBufferExceededTotal.Add(1)
		s.log.Warn().Str("provider_id", providerID).Str("assigned_id", assignedID).Str("request_id", chunk.RequestID).Msg("relay buffer cap exceeded")
		if session.cancelActive(chunk.RequestID, "relay_buffer_exceeded", ErrRelayBufferExceeded) {
			s.closeProviderForTier2RekeyIfDrained(session, providerID, assignedID, chunk.RequestID)
		}
		return
	}
	select {
	case active.chunks <- chunk:
	default:
		if active, found := session.removeActive(chunk.RequestID); found {
			select {
			case active.errs <- errors.New("buyer relay chunk buffer full"):
			default:
			}
			close(active.chunks)
			s.closeProviderForTier2RekeyIfDrained(session, providerID, assignedID, chunk.RequestID)
		}
	}
}

func (s *Server) relayChunkWouldExceed(active *relayActive, n int) bool {
	return !active.reserveBufferedBytes(s.cfg.RelayMaxRequestBufferBytes(), n)
}

func (s *Server) handleInferenceValidation(providerID, assignedID string, payload []byte) {
	session, ok := s.sessionFor(providerID, assignedID)
	if !ok {
		return
	}
	var envelope encryptedInferenceResponseEnd
	if err := json.Unmarshal(payload, &envelope); err != nil {
		return
	}
	if !envelope.Encrypted && containsControlChar(envelope.RequestID) {
		s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_validation", envelope.RequestID, "unknown_request", false)
		return
	}
	requestID := envelope.RequestID
	var frame InferenceResponseValidation
	if envelope.Encrypted {
		aad, _, err := tier2.DecodeAEADAAD(envelope.Enc.AAD)
		if err != nil {
			s.closeOrDropUndecodableFrame(session, providerID, assignedID, "inference_response_validation", requestID, envelope.Enc.KID, "invalid relay-blind validation AAD")
			return
		}
		requestID = aad.RequestID
		active, exists := session.activeFor(requestID)
		if !exists {
			s.consumeInactiveEncryptedFrame(session, providerID, assignedID, "inference_response_validation", requestID, aad, tier2.AEADEnvelope{Encrypted: true, Enc: envelope.Enc})
			return
		}
		if aad.Type != "inference_response_validation" || aad.Direction != "p2c" {
			s.closeProviderForTier2AEADFailure(session, providerID, assignedID, requestID, "invalid relay-blind validation AAD")
			return
		}
		frame, err = session.openInferenceValidation(providerID, assignedID, active, aad, tier2.AEADEnvelope{Encrypted: true, Enc: envelope.Enc})
		if err != nil {
			s.closeProviderForTier2AEADFailure(session, providerID, assignedID, requestID, err.Error())
			return
		}
		frame.RequestID = requestID
	} else {
		if session.hasTier2Session() {
			if _, exists := session.activeFor(requestID); !exists {
				s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_validation", requestID, s.inactiveFrameReason(session, requestID), false)
				return
			}
			s.closeProviderForTier2AEADFailure(session, providerID, assignedID, requestID, "tier2 encrypted validation required")
			return
		}
		if json.Unmarshal(payload, &frame) != nil {
			return
		}
		requestID = frame.RequestID
	}
	active, ok := session.activeFor(requestID)
	if !ok {
		s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_validation", requestID, s.inactiveFrameReason(session, requestID), false)
		return
	}
	validEvidence := frame.Type == "inference_response_validation" && frame.RequestID == requestID
	if validEvidence {
		validation := frame.RelayBlindValidation
		privacyDispatch := active.relayBlind != nil && active.relayBlind.PrivacyClass == relayblind.PrivacyClassV1
		validEvidence = (relayBlindValidationMatches(active.relayBlind, validation, "validated") && validation.ErrorCode == "") ||
			(relayBlindValidationMatches(active.relayBlind, validation, "rejected") && validation.InputTokens == 0 && relayBlindRejectionCode(validation.ErrorCode, privacyDispatch))
	}
	if !validEvidence {
		if active, found := session.removeActive(requestID); found {
			active.errs <- ErrRelayBlindEvidence
			close(active.chunks)
		}
		return
	}
	active.bufferMu.Lock()
	duplicate := active.validationSeen
	active.validationSeen = true
	active.validationState = frame.RelayBlindValidation.State
	active.validationErrorCode = frame.RelayBlindValidation.ErrorCode
	active.bufferMu.Unlock()
	if duplicate {
		if active, found := session.removeActive(requestID); found {
			active.errs <- ErrRelayBlindEvidence
			close(active.chunks)
		}
		return
	}
	active.validations <- frame.RelayBlindValidation
}

func (s *Server) handleInferenceEnd(providerID, assignedID string, payload []byte) {
	session, ok := s.sessionFor(providerID, assignedID)
	if !ok {
		s.log.Warn().Str("provider_id", providerID).Msg("end from unknown provider session")
		return
	}
	var envelope encryptedInferenceResponseEnd
	var end InferenceResponseEnd
	if err := json.Unmarshal(payload, &envelope); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("invalid inference_response_end")
		return
	}
	// SPEC-002 v1.5.1 R-2 / issue #197 R6 code: reject control-character
	// envelope.RequestID before any tier2 log helper or structured log.
	if !envelope.Encrypted && containsControlChar(envelope.RequestID) {
		s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_end", envelope.RequestID, "unknown_request", false)
		return
	}
	if envelope.Encrypted {
		aad, _, err := tier2.DecodeAEADAAD(envelope.Enc.AAD)
		if err != nil {
			s.closeOrDropUndecodableFrame(session, providerID, assignedID, "inference_response_end", envelope.RequestID, envelope.Enc.KID, err.Error())
			return
		}
		requestID := aad.RequestID
		if requestID == "" {
			requestID = envelope.RequestID
		}
		active, ok := session.activeFor(requestID)
		if !ok {
			s.consumeInactiveEncryptedFrame(session, providerID, assignedID, "inference_response_end", requestID, aad, tier2.AEADEnvelope{Encrypted: true, Enc: envelope.Enc})
			return
		}
		opened, err := session.openInferenceEnd(providerID, assignedID, active, aad, tier2.AEADEnvelope{Encrypted: true, Enc: envelope.Enc})
		if err != nil {
			s.closeProviderForTier2AEADFailure(session, providerID, assignedID, requestID, err.Error())
			return
		}
		if opened.RequestID != "" && opened.RequestID != requestID {
			relayEndFrameAADMismatchTotal.Add(1)
			s.log.Warn().
				Str("provider_id", providerID).
				Str("assigned_id", assignedID).
				Str("aad_request_id", requestID).
				Str("plaintext_request_id", opened.RequestID).
				Msg("encrypted inference_response_end request_id mismatch; routing by AAD")
		}
		opened.RequestID = requestID
		end = opened
	} else if session.hasTier2Session() {
		requestID := envelope.RequestID
		if _, exists := session.activeFor(requestID); !exists {
			s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_end", requestID, s.inactiveFrameReason(session, requestID), false)
			return
		}
		s.closeProviderForTier2AEADFailure(session, providerID, assignedID, requestID, "tier2 encrypted response end required")
		return
	} else if err := json.Unmarshal(payload, &end); err != nil {
		s.log.Warn().Err(err).Str("provider_id", providerID).Msg("invalid inference_response_end")
		return
	}
	if containsControlChar(end.RequestID) {
		s.log.Warn().Str("provider_id", providerID).Msg("invalid inference_response_end request_id (control chars)")
		return
	}
	if pending, exists := session.activeFor(end.RequestID); exists && pending.relayBlind != nil {
		pending.bufferMu.Lock()
		validationState, validationErrorCode := pending.validationState, pending.validationErrorCode
		pending.bufferMu.Unlock()
		expectedState := "terminal"
		if validationState == "rejected" {
			expectedState = "rejected"
		}
		if end.RelayBlindValidation == nil || !relayBlindValidationMatches(pending.relayBlind, *end.RelayBlindValidation, expectedState) || end.RelayBlindValidation.ErrorCode != validationErrorCode {
			if active, found := session.removeActive(end.RequestID); found {
				active.errs <- ErrRelayBlindEvidence
				close(active.chunks)
			}
			return
		}
	}
	active, ok := session.removeActive(end.RequestID)
	if !ok {
		if session.deliverCancelTerminal(end, func(e InferenceResponseEnd) InferenceResponseEnd {
			return s.applyShardGroupAttestation(providerID, assignedID, e)
		}) {
			return
		}
		s.logInactiveFrameDropped(session, providerID, assignedID, "inference_response_end", end.RequestID, s.inactiveFrameReason(session, end.RequestID), false)
		return
	}
	end = relayBlindTerminalReceipts(active.relayBlind, end)
	end = s.applyShardGroupAttestation(providerID, assignedID, end)
	active.done <- end
	close(active.chunks)
	s.closeProviderForTier2RekeyIfDrained(session, providerID, assignedID, end.RequestID)
}

// relayBlindTerminalReceipts applies SPEC-001-R005 to a terminal frame. A
// relay-blind terminal never carries a v0.4 receipt, so the receipt member is
// dropped; the relay-blind settlement receipt counts only on a relay-blind
// dispatch that carried relay_blind_settlement metadata.
func relayBlindTerminalReceipts(context *RelayBlindDispatchContext, end InferenceResponseEnd) InferenceResponseEnd {
	if context != nil {
		end.Receipt = ""
	}
	if context == nil || context.Settlement == nil {
		end.RelayBlindSettlementReceipt = ""
	}
	return end
}

func relayBlindRejectionCode(code string, privacy bool) bool {
	switch code {
	case "relay_blind_ciphertext_invalid", "relay_blind_decrypt_failed", "unsupported_sampling_penalty":
		return true
	case "privacy_class_posture_stale", "privacy_class_downgrade_rejected":
		return privacy
	default:
		return false
	}
}

func (s *Server) handleNAK(providerID, assignedID string, payload []byte) {
	nak, field, err := ParseNak(payload)
	if err != nil {
		s.log.Warn().Err(err).Str("field", field).Str("provider_id", providerID).Msg("invalid nak")
		return
	}
	if nak.InReplyTo == nativeMTPCanaryRequestType {
		s.handleNativeMTPCanaryNAK(providerID, assignedID, nak.Error.Code)
	}
	if nak.Error.Code != "unknown_message_type" && nak.Error.Code != "duplicate_request_id" && nak.Error.Code != "tier2_aead_decrypt_failed" && nak.Error.Code != "tier2_encrypted_frame_required" {
		s.log.Warn().Str("provider_id", providerID).Str("code", nak.Error.Code).Str("in_reply_to", nak.InReplyTo).Msg("provider nak")
		return
	}
	session, ok := s.sessionFor(providerID, assignedID)
	// compatibility_policy_v1 is an advisory reload frame. The CLI that
	// predates it NAKs the type and stays up. That NAK is not a refusal of
	// WebSocket inference: marking the session HTTP-only would drop buyer
	// routing for every connected provider on the next SIGHUP.
	if ok && nak.Error.Code == "unknown_message_type" && nak.InReplyTo != "compatibility_policy_v1" {
		session.activeMu.Lock()
		session.httpOnly = true
		session.activeMu.Unlock()
		s.pool.MarkHTTPForwardingOnly(providerID, assignedID)
	}
	if ok && (nak.Error.Code == "tier2_aead_decrypt_failed" || nak.Error.Code == "tier2_encrypted_frame_required") {
		session.failActiveOrAll(nak.InReplyTo, ErrRelayAEADFailed)
		tier2.LogEncryptedLegSessionClosed(s.log, providerID, assignedID, nak.InReplyTo, nak.Error.Code)
		s.pool.MarkState(providerID, assignedID, pool.StateUnavailable)
		s.sessions.Delete(sessionKey(providerID, assignedID))
		_ = session.conn.Close()
		session.close()
	} else if ok && nak.InReplyTo != "" {
		if active, found := session.removeActive(nak.InReplyTo); found {
			active.errs <- ErrRelayNAKFallback
			close(active.chunks)
			s.closeProviderForTier2RekeyIfDrained(session, providerID, assignedID, nak.InReplyTo)
		}
	}
	s.log.Warn().Str("provider_id", providerID).Str("in_reply_to", nak.InReplyTo).Str("code", nak.Error.Code).Msg("provider nak processed")
}
