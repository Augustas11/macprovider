package router

import (
	"html"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

type disclosureItem struct {
	Key  string
	Text string
}

var tier1DisclosureText = []disclosureItem{
	{
		Key:  "plaintext_to_provider",
		Text: "In default mode, buyer prompts and provider responses are plaintext to the gateway and the serving Mac. Providers can technically observe prompts and outputs that route through their machine. This is acceptable for cooperative deployments where buyer and provider have an established trust relationship; it is NOT a private-inference guarantee.",
	},
	{
		Key:  "hardware_attestation",
		Text: "Default mode provides no hardware attestation or runtime integrity check on providers. The coordinator admits providers based on `provider_id` match (pinned tier) or rate-limited provisional admission. Once admitted, the provider runtime is trusted to faithfully serve requests; this API does NOT cryptographically verify this.",
	},
	{
		Key:  "model_identity",
		Text: "Model identity is provider-reported. `/v1/models` distinguishes provider-reported model IDs, catalog-known hash status, and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded paths are legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger. Mixed pools are not described as fully verified.",
	},
	{
		Key:  "model_verification_limit",
		Text: modelVerificationLimitDisclosure,
	},
	{
		Key:  "settlement_integrity",
		Text: settlementIntegrityReceiptBindingDisclosure + " " + settlementIntegrityComputeDisclosure + " " + settlementIntegrityClaimLimitDisclosure,
	},
	{
		Key:  "settlement_mode",
		Text: settlementObserveModeDisclosure + " " + settlementEnforceModeDisclosure,
	},
	{
		Key:  "settlement_outcomes",
		Text: settlementPendingReservationDisclosure + " " + settlementPendingOutcomeDisclosure + " " + settlementVerifiedOutcomeDisclosure + " " + settlementQuarantinedOutcomeDisclosure + " " + settlementZeroSettledOutcomeDisclosure + " " + settlementRelayBlindSettledOutcomeDisclosure,
	},
	{
		Key:  "streaming_partial_settlement",
		Text: settlementPartialChargeDisclosure + " " + settlementStreamingFailoverDisclosure,
	},
	{
		Key:  "buyer_receipt_status",
		Text: settlementBuyerReceiptStatusDisclosure,
	},
	{
		Key:  "tier2_milestone",
		Text: "Default mode makes NO private-inference, hardware-attestation, runtime-binary-attestation, provider-private-prompt, untrusted-provider, malicious-output-prevention, or provider-falsified-model-measurement detection claims. The opt-in privacy class has the separate, limited protections described on /privacy. Any buyer-facing language, including front-door copy, docs, error messages, API responses, marketing material, and this spec, MUST be consistent with these limitations.",
	},
	{
		Key:  "prefix_cache",
		Text: prefixCacheDisclosureText,
	},
}

func TestDocsRouteRendersMarkdown(t *testing.T) {
	h, _, _, _ := newTestHarness(t, fakeOAuth{})
	resp := assertStatus(t, h, http.MethodGet, "/docs", "", "", "", http.StatusOK)
	body := resp.Body.String()
	for _, want := range []string{
		`<h1 id="getting-started">Getting started</h1>`,
		`id="api-reference"`,
		`id="disclosures"`,
		`id="quotas-and-limits"`,
		`/v1/feedback`,
		`Chat completions`,
		`deployment-configured`,
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("docs body missing %q", want)
		}
	}
	if strings.Contains(body, "120s") {
		t.Fatalf("docs body hard-codes stale timeout: %s", body)
	}
}

func TestPrivacyRouteRendersHonestRetention(t *testing.T) {
	h, _, _, _ := newTestHarness(t, fakeOAuth{})
	resp := assertStatus(t, h, http.MethodGet, "/privacy", "", "", "", http.StatusOK)
	body := resp.Body.String()
	lower := strings.ToLower(body)
	for _, want := range []string{
		`<h1 id="privacy-and-retention">Privacy and retention</h1>`,
		"plaintext",
		"zero-data-retention",
		"compliance.zdr",
		"train foundation models",
		"us-east-1",
		"14 days",
		"storage.request_log_retention_days",
		"opaque HMAC conversation identifier",
	} {
		if !strings.Contains(body, want) && !strings.Contains(lower, strings.ToLower(want)) {
			t.Fatalf("privacy body missing %q: %s", want, body)
		}
	}
	if strings.Contains(lower, "private inference guaranteed") {
		t.Fatalf("privacy page must not claim private inference: %s", body)
	}
}

func TestPublicPagesDistinguishPrivacyModes(t *testing.T) {
	h, _, _, _ := newTestHarness(t, fakeOAuth{})
	for _, path := range []string{"/privacy", "/docs"} {
		t.Run(path, func(t *testing.T) {
			resp := assertStatus(t, h, http.MethodGet, path, "", "", "", http.StatusOK)
			text := strings.ToLower(normalizeDisclosureText(pageVisibleText(resp.Body.String())))
			for _, want := range []string{"default mode", "plaintext to the gateway and the serving mac", "opt-in privacy class"} {
				if !strings.Contains(text, want) {
					t.Errorf("missing privacy-mode disclosure %q", want)
				}
			}
			for _, stale := range []string{"The product makes NO private-inference", "<li>private inference</li>"} {
				if strings.Contains(resp.Body.String(), stale) {
					t.Errorf("contains unqualified non-claim %q", stale)
				}
			}
		})
	}
	for _, path := range []string{"/privacy", "/docs"} {
		resp := assertStatus(t, h, http.MethodGet, path, "", "", "", http.StatusOK)
		text := strings.ToLower(normalizeDisclosureText(pageVisibleText(resp.Body.String())))
		for _, want := range []string{
			"chat completions only", "relay-blind-client",
			"gateway and coordinator cannot read request or response content",
			"provider runtime still reads plaintext to run inference",
			"enrolled providers", "signed, hardened runtime",
			"end-to-end encryption that excludes the provider",
		} {
			if !strings.Contains(text, want) {
				t.Errorf("%s missing privacy-class scope or limitation %q", path, want)
			}
		}
	}
}

func TestTier1DisclosureMatchesSpecSection16(t *testing.T) {
	specPath := filepath.Join("..", "..", "..", "specs", "SPEC-006-buyer-api.md")
	raw, err := os.ReadFile(specPath)
	if err != nil {
		t.Fatalf("read spec: %v", err)
	}
	section := specSection(string(raw), "### 1.6 ")
	if section == "" {
		t.Fatal("SPEC-006 section 1.6 missing")
	}
	normalizedSection := normalizeDisclosureText(section)
	for _, item := range tier1DisclosureText {
		if !strings.Contains(normalizedSection, normalizeDisclosureText(item.Text)) {
			t.Fatalf("%s disclosure drifted from SPEC-006 section 1.6", item.Key)
		}
	}

	docsRaw, err := pageFS.ReadFile("templates/docs.md")
	if err != nil {
		t.Fatalf("read docs markdown: %v", err)
	}
	docs := normalizeDisclosureText(string(docsRaw))
	for _, item := range tier1DisclosureText {
		if !strings.Contains(docs, normalizeDisclosureText(item.Text)) {
			t.Fatalf("%s disclosure missing from docs surface", item.Key)
		}
	}
	for _, want := range []string{
		"before response bytes are committed",
		"provider_disconnected",
		"new request",
		"separate billable request",
		"cross-request overlapping output is not deduplicated",
		"must not double-charge overlapping output",
	} {
		if !strings.Contains(docs, want) {
			t.Fatalf("docs surface missing streaming failover disclosure %q", want)
		}
	}
	if strings.Contains(docs, "Transparent streaming failover bills") {
		t.Fatal("docs surface contains stale transparent streaming failover claim")
	}
	assertBuyerDisclosureHasNoInternalIdentifiers(t, stripFencedCode(string(docsRaw)))
	var disclosureProse strings.Builder
	for _, item := range tier1DisclosureText {
		disclosureProse.WriteString(item.Text)
		disclosureProse.WriteByte('\n')
	}
	assertBuyerDisclosureHasNoInternalIdentifiers(t, disclosureProse.String())
}

var fencedCodePattern = regexp.MustCompile("(?s)```.*?```")

func stripFencedCode(text string) string {
	return fencedCodePattern.ReplaceAllString(text, "")
}

func TestProviderPartnerDocsIncludeLateReceiptDeadlineDisclosure(t *testing.T) {
	for _, path := range []string{
		filepath.Join("..", "..", "..", "phase3-binary", "README.md"),
		filepath.Join("..", "..", "..", "phase3-binary", "dist", "README-partner.md"),
		filepath.Join("..", "..", "..", "docs", "provider-economics.md"),
	} {
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("read provider docs %s: %v", path, err)
		}
		text := string(raw)
		for _, want := range []string{
			"pending_deadline_seconds",
			"non-settling",
			"non-recoverable",
			"future operator-review exception spec",
		} {
			if !strings.Contains(text, want) {
				t.Fatalf("provider docs %s missing %q", path, want)
			}
		}
	}
}

func pageVisibleText(raw string) string {
	re := regexp.MustCompile(`<[^>]+>`)
	return html.UnescapeString(re.ReplaceAllString(raw, ""))
}

func specSection(spec, heading string) string {
	start := strings.Index(spec, heading)
	if start < 0 {
		return ""
	}
	rest := spec[start+len(heading):]
	next := strings.Index(rest, "\n### ")
	if next < 0 {
		return spec[start:]
	}
	return spec[start : start+len(heading)+next]
}

func normalizeDisclosureText(text string) string {
	text = strings.ReplaceAll(text, "`", "")
	text = strings.ReplaceAll(text, "**", "")
	return strings.Join(strings.Fields(text), " ")
}
