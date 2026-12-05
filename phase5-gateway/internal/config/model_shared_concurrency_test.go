package config

import (
	"strings"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestModelSharedConcurrencyValidation(t *testing.T) {
	const entry = "{max_in_flight: 2, exempt_account_ids: [acct_a]}"
	cases := []struct {
		name, yaml, wantErr string
	}{
		{name: "absent", yaml: "{}"},
		{name: "valid", yaml: "{model-a: " + entry + "}"},
		{name: "empty key", yaml: "{' ': " + entry + "}", wantErr: "non-empty model ids"},
		{name: "aliases collide", yaml: "{model-a: " + entry + ", model-a-4bit: " + entry + "}", wantErr: "name the same model"},
		{name: "no limit", yaml: "{model-a: {exempt_account_ids: [acct_a]}}", wantErr: "max_in_flight must be positive"},
		{name: "no accounts", yaml: "{model-a: {max_in_flight: 2}}", wantErr: "must not be empty"},
		{name: "padded account", yaml: "{model-a: {max_in_flight: 2, exempt_account_ids: [' acct_a']}}", wantErr: "without surrounding spaces"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := validTestConfig()
			if err := yaml.Unmarshal([]byte("limits: {model_shared_concurrency: "+tc.yaml+"}"), &cfg); err != nil {
				t.Fatal(err)
			}
			err := cfg.Validate()
			if tc.wantErr == "" && err != nil {
				t.Fatalf("Validate() err=%v want nil", err)
			}
			if tc.wantErr != "" && (err == nil || !strings.Contains(err.Error(), tc.wantErr)) {
				t.Fatalf("Validate() err=%v want substring %q", err, tc.wantErr)
			}
		})
	}
}
