package config

import "testing"

func TestValidatePrepaid(t *testing.T) {
	const payTo, facilitator = "0x00000000000000000000000000000000000000aa", "https://pay.example"
	for name, tc := range map[string]struct {
		c  PrepaidConfig
		ok bool
	}{
		"off":            {PrepaidConfig{}, true},
		"two endpoints":  {PrepaidConfig{payTo, facilitator, []string{"https://a.example", "https://b.example"}}, true},
		"one endpoint":   {PrepaidConfig{payTo, facilitator, []string{"https://a.example"}}, false},
		"same host":      {PrepaidConfig{payTo, facilitator, []string{"https://a.example/1", "https://A.example/2"}}, false},
		"plain http":     {PrepaidConfig{payTo, facilitator, []string{"https://a.example", "http://b.example"}}, false},
		"bad address":    {PrepaidConfig{"0x1", facilitator, []string{"https://a.example", "https://b.example"}}, false},
		"no facilitator": {PrepaidConfig{payTo, "", []string{"https://a.example", "https://b.example"}}, false},
	} {
		if err := (Config{Prepaid: tc.c}).validatePrepaid(); (err == nil) != tc.ok {
			t.Errorf("%s: %v", name, err)
		}
	}
}
