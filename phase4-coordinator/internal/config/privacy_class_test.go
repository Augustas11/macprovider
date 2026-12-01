package config

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/base64"
	"path/filepath"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestPrivacyClassDefaultOnFailSoft(t *testing.T) {
	cfg := Default()
	if !cfg.PrivacyClass.Enabled || !cfg.RelayBlind.Enabled {
		t.Fatal("privacy class and relay-blind must default on (SPEC-049-R001 v0.9.0)")
	}
	if cfg.PrivacyClassRuntimeReady() {
		t.Fatal("default config without sqlite/directory/identities must report PrivacyClassRuntimeReady()=false (fail-soft)")
	}
	if cfg.PrivacyClass.PostureChallengeIntervalSeconds != 60 || cfg.PrivacyClass.PostureMaxAgeSeconds != 150 || cfg.PrivacyClass.PostureResponseTimeoutSeconds != 10 || cfg.PrivacyClass.QuarantineSeconds != 86400 {
		t.Fatalf("defaults = %+v", cfg.PrivacyClass)
	}
	if len(cfg.PrivacyClass.AllowedSEKeyBackends) != 2 || cfg.PrivacyClass.AllowedSEKeyBackends[0] != "file" || cfg.PrivacyClass.AllowedSEKeyBackends[1] != "keychain" {
		t.Fatalf("backends = %#v", cfg.PrivacyClass.AllowedSEKeyBackends)
	}
	if len(cfg.PrivacyClass.ProviderSEPublicKeys) != 0 || len(cfg.PrivacyClass.ApprovedCodeIdentities) != 0 {
		t.Fatal("default pins or identities are not empty")
	}

	merged := Default()
	if err := yaml.Unmarshal([]byte("privacy_class:\n  enabled: false\n"), &merged); err != nil {
		t.Fatal(err)
	}
	if merged.PrivacyClass.Enabled || merged.PrivacyClass.PostureChallengeIntervalSeconds != 60 || merged.PrivacyClass.PostureMaxAgeSeconds != 150 || merged.PrivacyClass.PostureResponseTimeoutSeconds != 10 || merged.PrivacyClass.QuarantineSeconds != 86400 {
		t.Fatalf("partial yaml cleared defaults: %+v", merged.PrivacyClass)
	}

	pin := testPrivacySEPin(t)
	block := PrivacyClassConfig{
		Enabled:                         false,
		ProviderSEPublicKeys:            map[string]string{"provider-a": pin},
		ApprovedCodeIdentities:          []ApprovedCodeIdentity{testApprovedIdentity()},
		AllowedSEKeyBackends:            []string{"file", "keychain"},
		PostureChallengeIntervalSeconds: 60,
		PostureMaxAgeSeconds:            150,
		PostureResponseTimeoutSeconds:   10,
		QuarantineSeconds:               86400,
	}
	raw, err := yaml.Marshal(block)
	if err != nil {
		t.Fatal(err)
	}
	var decoded PrivacyClassConfig
	if err := yaml.Unmarshal(raw, &decoded); err != nil {
		t.Fatal(err)
	}
	if decoded.ProviderSEPublicKeys["provider-a"] != pin {
		t.Fatal("SE pin did not round-trip as standard base64")
	}
	if len(decoded.ApprovedCodeIdentities) != 1 || decoded.ApprovedCodeIdentities[0] != testApprovedIdentity() {
		t.Fatalf("approved identity = %+v", decoded.ApprovedCodeIdentities)
	}
}

func TestPrivacyClassValidation(t *testing.T) {
	disabled := validTestConfig()
	disabled.PrivacyClass.Enabled = false
	disabled.PrivacyClass.AllowedSEKeyBackends = nil
	if err := disabled.Validate(); err != nil {
		t.Fatal(err)
	}
	disabled.PrivacyClass.PostureChallengeIntervalSeconds = 0
	if err := disabled.Validate(); err == nil || !strings.Contains(err.Error(), "posture_challenge_interval_seconds") {
		t.Fatalf("interval 0 = %v", err)
	}
	disabled = validTestConfig()
	disabled.PrivacyClass.AllowedSEKeyBackends = []string{"software"}
	if err := disabled.Validate(); err == nil || !strings.Contains(err.Error(), "unknown backend") {
		t.Fatalf("software backend = %v", err)
	}
	badPin := testPrivacySEPin(t)
	disabled = validTestConfig()
	disabled.PrivacyClass.ProviderSEPublicKeys = map[string]string{"provider-a": badPin[:len(badPin)-2]}
	if err := disabled.Validate(); err == nil || strings.Contains(err.Error(), badPin) {
		t.Fatalf("malformed disabled pin = %v", err)
	}

	base := privacyReadyConfig(t)
	if err := base.Validate(); err != nil {
		t.Fatal(err)
	}
	enabled := base
	enabled.PrivacyClass.Enabled = true
	if err := enabled.Validate(); err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		name    string
		mutate  func(*Config)
		want    string
		secret  string
		enabled bool
	}{
		{name: "requires relay blind", want: "relay_blind.enabled", enabled: true, mutate: func(cfg *Config) { cfg.RelayBlind.Enabled = false }},
		{name: "interval low", want: "posture_challenge_interval_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.PostureChallengeIntervalSeconds = 14 }},
		{name: "interval high", want: "posture_challenge_interval_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.PostureChallengeIntervalSeconds = 301 }},
		{name: "max age below window", want: "posture_max_age_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.PostureMaxAgeSeconds = 69 }},
		{name: "max age above cap", want: "posture_max_age_seconds", mutate: func(cfg *Config) {
			cfg.PrivacyClass.PostureMaxAgeSeconds = 601
		}},
		{name: "timeout", want: "posture_response_timeout_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.PostureResponseTimeoutSeconds = 0 }},
		{name: "quarantine", want: "quarantine_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.QuarantineSeconds = 0 }},
		{name: "empty backends", want: "allowed_se_key_backends", enabled: true, mutate: func(cfg *Config) { cfg.PrivacyClass.AllowedSEKeyBackends = nil }},
		{name: "duplicate backends", want: "duplicate backend", mutate: func(cfg *Config) { cfg.PrivacyClass.AllowedSEKeyBackends = []string{"file", "file"} }},
		{name: "se pin removed", want: "provider_se_public_keys is removed", mutate: func(cfg *Config) {
			cfg.PrivacyClass.ProviderSEPublicKeys = map[string]string{"provider-b": testPrivacySEPin(t)}
		}},
		{name: "directory key relative", want: "directory.signing_key_path", mutate: func(cfg *Config) { cfg.PrivacyClass.Directory.SigningKeyPath = "relative.key" }},
		{name: "directory ttl low", want: "directory.ttl_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.Directory.TTLSeconds = 59 }},
		{name: "directory ttl high", want: "directory.ttl_seconds", mutate: func(cfg *Config) { cfg.PrivacyClass.Directory.TTLSeconds = 3601 }},
		{name: "denied cdhash format", want: "denied_code_cdhashes", mutate: func(cfg *Config) { cfg.PrivacyClass.DeniedCodeCDHashes = []string{"ABC"} }},
		{name: "denied cdhash duplicate", want: "duplicate", mutate: func(cfg *Config) {
			cfg.PrivacyClass.DeniedCodeCDHashes = []string{strings.Repeat("a", 40), strings.Repeat("a", 40)}
		}},
		{name: "release half configured", want: "release_code_identities", mutate: func(cfg *Config) {
			cfg.PrivacyClass.ReleaseCodeIdentities.MetadataDir = "/opt/macprovider/privacy-release-identities"
		}},
		{name: "team id", want: "team_id", mutate: func(cfg *Config) { cfg.PrivacyClass.ApprovedCodeIdentities[0].TeamID = "ab12cd34ef" }},
		{name: "cdhash", want: "code_cdhash", mutate: func(cfg *Config) {
			cfg.PrivacyClass.ApprovedCodeIdentities[0].CDHash = strings.ToUpper(cfg.PrivacyClass.ApprovedCodeIdentities[0].CDHash)
		}},
		{name: "signing identifier", want: "signing_identifier", mutate: func(cfg *Config) {
			cfg.PrivacyClass.ApprovedCodeIdentities[0].SigningIdentifier = "has space"
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := privacyReadyConfig(t)
			if tc.enabled {
				cfg.PrivacyClass.Enabled = true
			}
			tc.mutate(&cfg)
			err := cfg.Validate()
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("Validate = %v, want %q", err, tc.want)
			}
		})
	}

	t.Run("provider_se_public_keys rejected", func(t *testing.T) {
		cfg := privacyReadyConfig(t)
		cfg.PrivacyClass.ProviderSEPublicKeys = map[string]string{"provider-a": testPrivacySEPin(t)}
		err := cfg.Validate()
		if err == nil || !strings.Contains(err.Error(), "provider_se_public_keys is removed") {
			t.Fatalf("Validate = %v", err)
		}
	})
	t.Run("approved_cdhash_list validation", func(t *testing.T) {
		pub, _, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		cfg := privacyReadyConfig(t)
		cfg.PrivacyClass.Enabled = true
		cfg.PrivacyClass.ApprovedCodeIdentities = nil
		cfg.PrivacyClass.ApprovedCDHashList = PrivacyApprovedCDHashListConfig{
			ManifestPath: "/opt/macprovider/approved-cdhashes.json",
			PublicKey:    base64.RawURLEncoding.EncodeToString(pub),
		}
		if err := cfg.Validate(); err != nil {
			t.Fatalf("valid approved_cdhash_list rejected: %v", err)
		}
		cfg.PrivacyClass.ApprovedCDHashList.PublicKey = "not-a-key"
		if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "approved_cdhash_list.public_key") {
			t.Fatalf("bad public_key = %v", err)
		}
	})
}

func privacyReadyConfig(t *testing.T) Config {
	t.Helper()
	cfg := validTestConfig()
	cfg.RelayBlind.Enabled = true
	cfg.RelayBlind.SQLitePath = filepath.Join(t.TempDir(), "relay-blind.sqlite")
	public, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RelayBlind.IdentityPublicKeys = map[string]string{"provider-a": base64.RawURLEncoding.EncodeToString(public)}
	cfg.PrivacyClass.ApprovedCodeIdentities = []ApprovedCodeIdentity{testApprovedIdentity()}
	cfg.PrivacyClass.Directory.SigningKeyPath = "/etc/macprovider/privacy-directory.key"
	return cfg
}

// SPEC-049-R025/R027: automatic enrollment needs no operator pins, and
// signed release metadata alone can supply approved identities.
func TestPrivacyClassAutomaticEnrollmentConfig(t *testing.T) {
	cfg := privacyReadyConfig(t)
	cfg.PrivacyClass.Enabled = true
	cfg.PrivacyClass.ProviderSEPublicKeys = map[string]string{}
	cfg.RelayBlind.IdentityPublicKeys = map[string]string{}
	cfg.PrivacyClass.ApprovedCodeIdentities = nil
	cfg.PrivacyClass.ReleaseCodeIdentities = PrivacyReleaseCodeIdentitiesConfig{
		MetadataDir:   "/opt/macprovider/privacy-release-identities",
		PublicKeyPath: "/opt/macprovider/release-signing-public.pem",
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("pinless release-derived config rejected: %v", err)
	}
	cfg.PrivacyClass.ReleaseCodeIdentities = PrivacyReleaseCodeIdentitiesConfig{}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("fail-soft default-on without approval source must still validate: %v", err)
	}
	if cfg.PrivacyClassRuntimeReady() {
		t.Fatal("config without approval source must report PrivacyClassRuntimeReady()=false")
	}
	relayOnly := privacyReadyConfig(t)
	relayOnly.PrivacyClass.Enabled = false
	relayOnly.PrivacyClass.ProviderSEPublicKeys = map[string]string{}
	relayOnly.RelayBlind.IdentityPublicKeys = map[string]string{}
	if err := relayOnly.Validate(); err == nil || !strings.Contains(err.Error(), "identity_public_keys") {
		t.Fatalf("relay-blind without privacy class still requires pins: %v", err)
	}
	missingDirKey := privacyReadyConfig(t)
	missingDirKey.PrivacyClass.Directory.SigningKeyPath = ""
	if err := missingDirKey.Validate(); err != nil || missingDirKey.PrivacyClassRuntimeReady() {
		t.Fatalf("missing directory key should validate fail-soft with runtime ready false: err=%v ready=%v", err, missingDirKey.PrivacyClassRuntimeReady())
	}
	if Default().PrivacyClass.Directory.TTLSeconds != 300 {
		t.Fatal("directory ttl default is not 300")
	}
}

func testApprovedIdentity() ApprovedCodeIdentity {
	return ApprovedCodeIdentity{
		TeamID:            "AB12CD34EF",
		SigningIdentifier: "live.malibu.provider.cli",
		CDHash:            "0123456789abcdef0123456789abcdef01234567",
		BinaryVersion:     "0.0.0-fixture",
	}
}

func testPrivacySEPin(t *testing.T) string {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(privacySEPoint(priv))
}

func privacySEPoint(priv *ecdsa.PrivateKey) []byte {
	raw := make([]byte, 64)
	priv.X.FillBytes(raw[:32])
	priv.Y.FillBytes(raw[32:])
	return raw
}

// An approval without expires_at is valid and counts as live.
func TestPrivacyClassApprovalWithoutExpiry(t *testing.T) {
	cfg := privacyReadyConfig(t)
	cfg.PrivacyClass.Enabled = true
	cfg.PrivacyClass.ApprovedCodeIdentities = []ApprovedCodeIdentity{testApprovedIdentity()}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("approval without expiry rejected: %v", err)
	}
}
