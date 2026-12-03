package relayblind

import (
	"crypto/ecdsa"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"

	"github.com/augstar/macprovider-coordinator/internal/config"
	rb "github.com/augstar/macprovider-relayblind"
)

// SPEC-049-R027 release-derived approval bounds.
const (
	maxReleaseIdentityFiles     = 256
	maxReleaseIdentityFileBytes = 1 << 20
)

var releaseIdentityFileName = regexp.MustCompile(`^v([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})\.json$`)

// LoadReleaseCodeIdentities reads every <name>.json with a sibling
// <name>.json.sig in dir, verifies the DER ECDSA-P256-SHA256 signature over
// the exact file bytes, and returns one approved identity per verified
// provider_code_identity. Rejected files are returned by name only.
func LoadReleaseCodeIdentities(dir string, key *ecdsa.PublicKey) ([]config.ApprovedCodeIdentity, []string, error) {
	if key == nil {
		return nil, nil, errors.New("relayblind: release signing key is required")
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, nil, fmt.Errorf("relayblind: release identity directory %q is unavailable", dir)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, nil, fmt.Errorf("relayblind: read release identity directory: %w", err)
	}
	// Only names with a sibling signature count toward the bound, so stray
	// unpaired files cannot crowd out signed releases.
	present := make(map[string]struct{}, len(entries))
	for _, entry := range entries {
		present[entry.Name()] = struct{}{}
	}
	var names []string
	var rejected []string
	for _, entry := range entries {
		name := entry.Name()
		if !strings.HasSuffix(name, ".json") || strings.HasPrefix(name, ".") {
			continue
		}
		if _, ok := present[name+".sig"]; !ok {
			rejected = append(rejected, name)
			continue
		}
		names = append(names, name)
	}
	// Newest release first, so a directory that outgrows the bound drops
	// only its oldest releases instead of every approval.
	sort.Slice(names, func(i, j int) bool { return releaseNameNewer(names[i], names[j]) })
	var identities []config.ApprovedCodeIdentity
	if len(names) > maxReleaseIdentityFiles {
		rejected = append(rejected, names[maxReleaseIdentityFiles:]...)
		names = names[:maxReleaseIdentityFiles]
	}
	seen := make(map[config.ApprovedCodeIdentity]struct{})
	for _, name := range names {
		identity, err := loadReleaseCodeIdentity(filepath.Join(dir, name), key)
		if err != nil {
			rejected = append(rejected, name)
			continue
		}
		if _, dup := seen[identity]; dup {
			continue
		}
		seen[identity] = struct{}{}
		identities = append(identities, identity)
	}
	return identities, rejected, nil
}

func readReleaseIdentityFile(path string) ([]byte, error) {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxReleaseIdentityFileBytes {
		return nil, errors.New("not a bounded regular file")
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	opened, err := file.Stat()
	if err != nil || !os.SameFile(info, opened) {
		return nil, errors.New("file changed")
	}
	raw, err := io.ReadAll(io.LimitReader(file, maxReleaseIdentityFileBytes+1))
	if err != nil || len(raw) > maxReleaseIdentityFileBytes {
		return nil, errors.New("file too large")
	}
	return raw, nil
}

func loadReleaseCodeIdentity(path string, key *ecdsa.PublicKey) (config.ApprovedCodeIdentity, error) {
	payload, err := readReleaseIdentityFile(path)
	if err != nil {
		return config.ApprovedCodeIdentity{}, err
	}
	signature, err := readReleaseIdentityFile(path + ".sig")
	if err != nil {
		return config.ApprovedCodeIdentity{}, err
	}
	identity, err := rb.VerifyReleaseCodeIdentity(payload, signature, key)
	if err != nil {
		return config.ApprovedCodeIdentity{}, err
	}
	return config.ApprovedCodeIdentity{
		TeamID:            identity.TeamID,
		SigningIdentifier: identity.SigningIdentifier,
		CDHash:            identity.CodeCDHash,
		BinaryVersion:     identity.BinaryVersion,
	}, nil
}

// releaseNameNewer orders `v<major>.<minor>.<patch>.json` names by version,
// newest first; other names sort after them by name.
func releaseNameNewer(a, b string) bool {
	va, okA := releaseNameVersion(a)
	vb, okB := releaseNameVersion(b)
	switch {
	case okA && okB:
		for i := range va {
			if va[i] != vb[i] {
				return va[i] > vb[i]
			}
		}
		return a < b
	case okA != okB:
		return okA
	default:
		return a < b
	}
}

func releaseNameVersion(name string) ([3]int, bool) {
	var version [3]int
	match := releaseIdentityFileName.FindStringSubmatch(name)
	if match == nil {
		return version, false
	}
	for i := 0; i < 3; i++ {
		value, err := strconv.Atoi(match[i+1])
		if err != nil {
			return version, false
		}
		version[i] = value
	}
	return version, true
}
