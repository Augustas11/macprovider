package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/billing"
)

const ggufHashAlgorithm = "macprovider.gguf-file.v1"

// submitOffer sends the signed SPEC-047 model offer. The coordinator binds it
// to a pool whose signed manifest lists this GGUF hash.
func submitOffer(ctx context.Context, o options, rt *llamaServer) error {
	digest := func(s string) string {
		sum := sha256.Sum256([]byte(s))
		return hex.EncodeToString(sum[:])
	}
	candidate := sha256.Sum256([]byte(o.providerID + "|" + o.model + "|" + rt.hash))
	key := sha256.Sum256(o.identityKey.Public().(ed25519.PublicKey))
	limits := rt.capacity()
	evidence := fmt.Sprintf("%s|%s|%d|%d", o.model, rt.hash, limits.contextTokens, limits.slots)
	payload := map[string]any{
		"signature_domain":         "macprovider.model_admission.offer.v1",
		"provider_id":              o.providerID,
		"candidate_id":             "byom_" + strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(candidate[:])),
		"runtime_source":           runtimeSource,
		"served_model_ref":         o.model,
		"catalog_model_key":        "",
		"discovery_digest_sha256":  digest("discovery|" + evidence),
		"evaluation_digest_sha256": digest("evaluation|" + evidence),
		"artifact_hashes":          map[string]any{ggufHashAlgorithm: rt.hash},
		"advisory_capabilities": map[string]any{
			"chat_completions": true, "streaming": true, "tool_call_passthrough": nil,
			"structured_output_passthrough": nil, "json_mode": nil, "usage_reporting": true,
			"max_context_tokens": limits.contextTokens, "quantization": nil, "family": nil, "runtime_version": nil,
		},
		"fit_evidence_source":        "local_probe",
		"local_readiness":            "ready",
		"requested_disclosure_class": "non_earning_provider_asserted",
		"timestamp":                  time.Now().UTC().Format(time.RFC3339Nano),
		"nonce":                      "connector_nonce_" + rand.Text(),
		"idempotency_key":            "connector_offer_" + rand.Text(),
		"signing_key_digest":         hex.EncodeToString(key[:]),
		"cli_version":                o.version,
	}
	canonical, err := billing.CanonicalJSON(payload)
	if err != nil {
		return err
	}
	payload["schema"] = "model_admission_offer_submit.v1"
	payload["signature_algorithm"] = "ed25519"
	payload["provider_signature"] = base64.StdEncoding.EncodeToString(ed25519.Sign(o.identityKey, canonical))
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.coordinator+"/v1/provider/model-admission/offers", bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+o.token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("status %d: %s", resp.StatusCode, body)
	}
	var status struct {
		State   string `json:"admission_state"`
		Binding *struct {
			PoolModelID string `json:"pool_model_id"`
		} `json:"pool_binding"`
	}
	if err := json.Unmarshal(body, &status); err != nil {
		return err
	}
	if status.Binding == nil {
		log.Printf("model offered, state %s: no pool lists this GGUF yet. Restart after the pool manifest lists it.", status.State)
		return nil
	}
	log.Printf("model offered as %s, state %s", status.Binding.PoolModelID, status.State)
	return nil
}
