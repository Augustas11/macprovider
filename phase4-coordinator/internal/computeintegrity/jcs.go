package computeintegrity

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"

	"github.com/augstar/macprovider-coordinator/internal/jcs"
)

// jcsCanonical delegates to the coordinator's single canonical RFC 8785/JCS
// implementation in internal/jcs (ADR-002). v is first marshaled and reparsed
// with UseNumber so structs, maps, and slices normalize identically.
func jcsCanonical(v any) ([]byte, error) {
	raw, err := json.Marshal(v)
	if err != nil {
		return nil, fmt.Errorf("compute-integrity jcs marshal: %w", err)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var parsed any
	if err := dec.Decode(&parsed); err != nil {
		return nil, fmt.Errorf("compute-integrity jcs reparse: %w", err)
	}
	return jcs.CanonicalJSON(parsed)
}

// jcsDigest returns the "sha256:<hex>" digest over the JCS canonical form of v.
func jcsDigest(v any) (string, error) {
	canonical, err := jcsCanonical(v)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(canonical)
	return "sha256:" + hex.EncodeToString(sum[:]), nil
}
