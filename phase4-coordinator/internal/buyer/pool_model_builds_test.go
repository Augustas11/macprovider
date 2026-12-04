package buyer

import (
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/pool"
)

// SPEC-042-R015: the conversation's build, then the most free slots, then a
// served build over an offline one.
func TestPickBuild(t *testing.T) {
	member := func(id string, free int) pool.Provider {
		return pool.Provider{ProviderID: id, State: pool.StateReady, SlotsFree: free}
	}
	for name, tc := range map[string]struct {
		members [][]pool.Provider
		sticky  string
		want    int
	}{
		"most free slots":        {members: [][]pool.Provider{{member("a", 1)}, {member("b", 1), member("c", 1)}}, want: 1},
		"conversation first":     {members: [][]pool.Provider{{member("a", 4)}, {member("b", 1)}}, sticky: "b", want: 1},
		"conversation when full": {members: [][]pool.Provider{{member("a", 4)}, {member("b", 0)}}, sticky: "b", want: 0},
		"busy over offline":      {members: [][]pool.Provider{nil, {member("b", 0)}}, want: 1},
		"all offline":            {members: [][]pool.Provider{nil, nil}, want: 0},
	} {
		if got := pickBuild(tc.members, tc.sticky); got != tc.want {
			t.Errorf("%s: build %d, want %d", name, got, tc.want)
		}
	}
}

func TestCanServeBuild(t *testing.T) {
	s, external := &Server{}, pool.Provider{RuntimeSource: "llamacpp_loopback", MaxContextTokens: 8192}
	if !s.canServeBuild(external, chatRequest{}, 8192, nil) {
		t.Fatal("a fitting request was refused")
	}
	if s.canServeBuild(external, chatRequest{}, 8193, nil) {
		t.Fatal("a prompt past the context was accepted")
	}
	if s.canServeBuild(external, chatRequest{toolSelection: &toolSelectionPolicy{mode: "required"}}, 1, nil) {
		t.Fatal("a guaranteed tool choice was sent to an external engine")
	}
	external.ProbedCapabilitiesReported = true
	if s.canServeBuild(external, chatRequest{}, 1, []string{pool.ProbedParamLogprobs}) {
		t.Fatal("an unprobed parameter was accepted")
	}
}
