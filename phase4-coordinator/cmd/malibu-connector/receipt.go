package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"strings"

	"golang.org/x/text/unicode/norm"

	"github.com/augstar/macprovider-coordinator/internal/billing"
	"github.com/augstar/macprovider-coordinator/internal/ws"
)

const runtimeSource = "llamacpp_loopback"

// authorized is the SPEC-015 §N.12 decision (items 2 and 8): a loopback runtime
// signs only a request whose authorization names this exact attempt, provider
// and model.
func authorized(m *ws.SettlementReceiptMetadata, requestID string, o options, modelHash string) bool {
	if m == nil || m.PoolRuntimeAuthorization == nil {
		return false
	}
	model := m.ModelID
	if m.ExecutionModelID != "" {
		if !strings.HasPrefix(m.ModelID, "pool/") {
			return false
		}
		model = m.ExecutionModelID
	}
	keyID, err := billing.ReceiptKeyID(o.receiptKey.Public().(ed25519.PublicKey))
	if err != nil || m.ProviderReceiptKeyID != keyID {
		return false
	}
	a := m.PoolRuntimeAuthorization
	return m.RequestID == requestID && model == o.model && m.ProviderID == o.providerID && m.ExpectedCatalogModelHash == modelHash &&
		a.PoolID != "" && a.ManifestCoreDigest != "" && a.RuntimeSource == runtimeSource &&
		a.RequestID == m.RequestID && a.AttemptN == m.AttemptN && a.ProviderID == m.ProviderID &&
		a.RouteSnapshotDigest == m.RouteSnapshotDigest
}

// signReceipt builds the v0.4 receipt for one completed response.
func signReceipt(key ed25519.PrivateKey, m *ws.SettlementReceiptMetadata, modelHash string, c *completion, terminalMS int64) (string, error) {
	if c.promptTokens < 1 || c.completionTokens < 1 {
		return "", errors.New("llama-server reported no usage")
	}
	content := strings.ReplaceAll(strings.ReplaceAll(c.content, "\r\n", "\n"), "\r", "\n")
	content = norm.NFC.String(content)
	delivered := billing.SettlementDeliveredOutputBytes(content)
	output := billing.SettlementOutput{
		Content:               content,
		FinishReason:          &c.finishReason,
		OutputPrefixStartByte: m.OutputPrefixStartByte,
		OutputPrefixEndByte:   m.OutputPrefixStartByte + delivered,
		TerminalState:         billing.TerminalStateNormalDone,
		ToolCalls:             c.settlementToolCalls(),
	}
	outputHash, _, err := billing.CanonicalSHA256Hex(output.Value())
	if err != nil {
		return "", err
	}
	usage := billing.SettlementUsage{
		BillableInputTokens: c.promptTokens, BillableOutputTokens: c.completionTokens, DeliveredOutputBytes: delivered,
		ObservedInputTokens: c.promptTokens, ObservedOutputTokens: c.completionTokens,
	}
	tuple, err := billing.CanonicalJSON(map[string]any{
		"account_scope":                 m.AccountScope,
		"attempt_n":                     m.AttemptN,
		"catalog_body_digest":           m.CatalogBodyDigest,
		"catalog_id":                    m.CatalogID,
		"expected_catalog_model_hash":   m.ExpectedCatalogModelHash,
		"issued_at_unix_ms":             terminalMS,
		"model_hash":                    modelHash,
		"model_id":                      m.ModelID,
		"output_hash":                   outputHash,
		"output_prefix_end_byte":        output.OutputPrefixEndByte,
		"output_prefix_start_byte":      output.OutputPrefixStartByte,
		"prompt_hash":                   m.PromptHash,
		"provider_id":                   m.ProviderID,
		"provider_receipt_key_id":       m.ProviderReceiptKeyID,
		"receipt_version":               "4",
		"request_id":                    m.RequestID,
		"route_snapshot_digest":         m.RouteSnapshotDigest,
		"route_snapshot_mode":           m.RouteSnapshotMode,
		"route_snapshot_policy_version": m.RouteSnapshotPolicyVersion,
		"signature_key_alg":             "Ed25519",
		"terminal_state":                billing.TerminalStateNormalDone,
		"terminal_state_ts_unix_ms":     terminalMS,
		"usage":                         usage.Value(),
	})
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(tuple) + "." + base64.StdEncoding.EncodeToString(ed25519.Sign(key, tuple)), nil
}
