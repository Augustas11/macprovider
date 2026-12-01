package relayblind

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/bits"
)

// SPEC-049-R028 v0.9.0 transparency-logged online identity directory.
// Every signed directory version is appended to a persistent hash-chained and
// RFC 6962 Merkle-rooted transparency log (`privacy_directory_log`).
const (
	DirectoryLogResponseVersion = "privacy-directory-log-v1"
	DirectoryLogEntryDomain     = "macprovider/spec049/directory-log-entry/v1"
	DirectorySTHDomain          = "macprovider/spec049/directory-sth/v1"
	GenesisPrevEntryHash        = "0000000000000000000000000000000000000000000000000000000000000000"

	DirectoryLogIndexHeader     = "X-MacProvider-Privacy-Directory-Log-Index"
	DirectoryLogRootHashHeader  = "X-MacProvider-Privacy-Directory-Root-Hash"
	DirectoryLogEntryHashHeader = "X-MacProvider-Privacy-Directory-Entry-Hash"

	MaxDirectoryLogResponseBytes = 2 << 20
	MaxDirectoryLogPageEntries   = 256
	MaxDirectoryLogProofHashes   = 64
)

var ErrInvalidDirectoryLog = errors.New("relayblind: invalid directory transparency log")

// DirectoryLogEntry is one append-only row in privacy_directory_log.
type DirectoryLogEntry struct {
	LogIndex        uint64 `json:"log_index"`
	PrevEntryHash   string `json:"prev_entry_hash"`
	DirectorySHA256 string `json:"directory_sha256"`
	IssuedAtUnix    int64  `json:"issued_at_unix"`
	EntryHash       string `json:"entry_hash"`
	RootHash        string `json:"root_hash"`
}

// DirectoryLogHead is the buyer's compact checkpoint for monotonic consistency.
type DirectoryLogHead struct {
	TreeSize        uint64 `json:"tree_size"`
	LogIndex        uint64 `json:"log_index"`
	EntryHash       string `json:"entry_hash"`
	RootHash        string `json:"root_hash"`
	DirectorySHA256 string `json:"directory_sha256"`
}

// DirectoryLogResponse is returned by GET /v1/privacy-class/directory/log.
type DirectoryLogResponse struct {
	Version          string              `json:"version"`
	TreeSize         uint64              `json:"tree_size"`
	RootHash         string              `json:"root_hash"`
	KeyID            string              `json:"key_id"`
	STHSignature     string              `json:"sth_signature"`
	Entries          []DirectoryLogEntry `json:"entries"`
	InclusionProof   []string            `json:"inclusion_proof"`
	ConsistencyProof []string            `json:"consistency_proof,omitempty"`
}

// DirectorySTHFraming builds the canonical Ed25519 signing payload for the
// Signed Tree Head (version, tree_size, root_hash).
func DirectorySTHFraming(version string, treeSize uint64, rootHash string) ([]byte, error) {
	if version != DirectoryLogResponseVersion || treeSize == 0 || !validHexSHA256(rootHash) {
		return nil, ErrInvalidDirectoryLog
	}
	var buf bytes.Buffer
	if err := writeFrame(&buf, []byte(DirectorySTHDomain)); err != nil {
		return nil, err
	}
	if err := writeFrame(&buf, []byte(version)); err != nil {
		return nil, err
	}
	writeU64(&buf, treeSize)
	if err := writeFrame(&buf, []byte(rootHash)); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// SignDirectoryLogResponse signs resp's tree head with the pinned directory Ed25519 key.
func SignDirectoryLogResponse(resp *DirectoryLogResponse, key ed25519.PrivateKey) error {
	if resp == nil || len(key) != ed25519.PrivateKeySize {
		return ErrInvalidDirectoryLog
	}
	framing, err := DirectorySTHFraming(resp.Version, resp.TreeSize, resp.RootHash)
	if err != nil {
		return err
	}
	pub := key.Public().(ed25519.PublicKey)
	resp.KeyID = PublicKeyFingerprint(pub)
	resp.STHSignature = base64.RawURLEncoding.EncodeToString(ed25519.Sign(key, framing))
	return nil
}

// VerifyDirectorySTH verifies resp's Signed Tree Head under the pinned directory public key.
func VerifyDirectorySTH(resp DirectoryLogResponse, directoryPublicKey ed25519.PublicKey) error {
	if len(directoryPublicKey) != ed25519.PublicKeySize {
		return fmt.Errorf("%w: directory public key", ErrInvalidDirectoryLog)
	}
	if resp.KeyID != PublicKeyFingerprint(directoryPublicKey) {
		return fmt.Errorf("%w: sth key_id mismatch", ErrInvalidDirectoryLog)
	}
	sig, err := base64.RawURLEncoding.Strict().DecodeString(resp.STHSignature)
	if err != nil || len(sig) != ed25519.SignatureSize || base64.RawURLEncoding.EncodeToString(sig) != resp.STHSignature {
		return fmt.Errorf("%w: sth signature encoding", ErrInvalidDirectoryLog)
	}
	framing, err := DirectorySTHFraming(resp.Version, resp.TreeSize, resp.RootHash)
	if err != nil {
		return err
	}
	if !ed25519.Verify(directoryPublicKey, framing, sig) {
		return fmt.Errorf("%w: sth signature invalid", ErrInvalidDirectoryLog)
	}
	return nil
}

func validHexSHA256(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}

func decodeHexSHA256(s string) ([32]byte, error) {
	var out [32]byte
	if !validHexSHA256(s) {
		return out, ErrInvalidDirectoryLog
	}
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 32 {
		return out, ErrInvalidDirectoryLog
	}
	copy(out[:], b)
	return out, nil
}

// ComputeDirectoryLogEntryHash computes the canonical hash-chained entry digest.
func ComputeDirectoryLogEntryHash(logIndex uint64, prevEntryHash, directorySHA256 string, issuedAtUnix int64) (string, error) {
	if !validHexSHA256(prevEntryHash) || !validHexSHA256(directorySHA256) || issuedAtUnix < 0 {
		return "", ErrInvalidDirectoryLog
	}
	var buf bytes.Buffer
	if err := writeFrame(&buf, []byte(DirectoryLogEntryDomain)); err != nil {
		return "", err
	}
	writeU64(&buf, logIndex)
	if err := writeFrame(&buf, []byte(prevEntryHash)); err != nil {
		return "", err
	}
	if err := writeFrame(&buf, []byte(directorySHA256)); err != nil {
		return "", err
	}
	writeI64(&buf, issuedAtUnix)
	sum := sha256.Sum256(buf.Bytes())
	return hex.EncodeToString(sum[:]), nil
}

func merkleLeafHash(entryHash [32]byte) [32]byte {
	var buf [33]byte
	buf[0] = 0x00
	copy(buf[1:], entryHash[:])
	return sha256.Sum256(buf[:])
}

func merkleNodeHash(left, right [32]byte) [32]byte {
	var buf [65]byte
	buf[0] = 0x01
	copy(buf[1:33], left[:])
	copy(buf[33:65], right[:])
	return sha256.Sum256(buf[:])
}

// largestPowerOf2LessThan returns the largest power of two strictly less than n (n >= 2).
func largestPowerOf2LessThan(n uint64) uint64 {
	return uint64(1) << (bits.Len64(n-1) - 1)
}

func merkleRoot(leaves [][32]byte) [32]byte {
	n := len(leaves)
	if n == 0 {
		return sha256.Sum256(nil)
	}
	if n == 1 {
		return leaves[0]
	}
	k := int(largestPowerOf2LessThan(uint64(n)))
	left := merkleRoot(leaves[:k])
	right := merkleRoot(leaves[k:])
	return merkleNodeHash(left, right)
}

func merkleInclusionPath(index uint64, leaves [][32]byte) [][32]byte {
	n := uint64(len(leaves))
	if n <= 1 {
		return nil
	}
	k := largestPowerOf2LessThan(n)
	if index < k {
		path := merkleInclusionPath(index, leaves[:k])
		return append(path, merkleRoot(leaves[k:]))
	}
	path := merkleInclusionPath(index-k, leaves[k:])
	return append(path, merkleRoot(leaves[:k]))
}

// RFC 6962 §2.1.2 SUBPROOF(m, D[n], b).
func merkleSubproof(m uint64, leaves [][32]byte, complete bool) [][32]byte {
	n := uint64(len(leaves))
	if m == n {
		if complete {
			return nil
		}
		return [][32]byte{merkleRoot(leaves)}
	}
	k := largestPowerOf2LessThan(n)
	if m <= k {
		proof := merkleSubproof(m, leaves[:k], complete)
		return append(proof, merkleRoot(leaves[k:]))
	}
	proof := merkleSubproof(m-k, leaves[k:], false)
	return append(proof, merkleRoot(leaves[:k]))
}

func entryHashesToLeaves(entryHashes []string) ([][32]byte, error) {
	leaves := make([][32]byte, len(entryHashes))
	for i, h := range entryHashes {
		raw, err := decodeHexSHA256(h)
		if err != nil {
			return nil, err
		}
		leaves[i] = merkleLeafHash(raw)
	}
	return leaves, nil
}

// ComputeDirectoryLogRoot returns the hex Merkle root over entryHashes.
func ComputeDirectoryLogRoot(entryHashes []string) (string, error) {
	if len(entryHashes) == 0 {
		return "", ErrInvalidDirectoryLog
	}
	leaves, err := entryHashesToLeaves(entryHashes)
	if err != nil {
		return "", err
	}
	root := merkleRoot(leaves)
	return hex.EncodeToString(root[:]), nil
}

// ComputeDirectoryLogInclusionProof computes the RFC 6962 Merkle audit path
// for logIndex within entryHashes.
func ComputeDirectoryLogInclusionProof(logIndex uint64, entryHashes []string) ([]string, error) {
	if logIndex >= uint64(len(entryHashes)) {
		return nil, ErrInvalidDirectoryLog
	}
	leaves, err := entryHashesToLeaves(entryHashes)
	if err != nil {
		return nil, err
	}
	path := merkleInclusionPath(logIndex, leaves)
	out := make([]string, len(path))
	for i, h := range path {
		out[i] = hex.EncodeToString(h[:])
	}
	return out, nil
}

// ComputeDirectoryLogConsistencyProof computes the RFC 6962 consistency proof
// showing that the first oldSize entries are an append-only prefix of entryHashes.
func ComputeDirectoryLogConsistencyProof(oldSize uint64, entryHashes []string) ([]string, error) {
	newSize := uint64(len(entryHashes))
	if oldSize == 0 || oldSize > newSize {
		return nil, ErrInvalidDirectoryLog
	}
	if oldSize == newSize {
		return []string{}, nil
	}
	leaves, err := entryHashesToLeaves(entryHashes)
	if err != nil {
		return nil, err
	}
	proof := merkleSubproof(oldSize, leaves, true)
	out := make([]string, len(proof))
	for i, h := range proof {
		out[i] = hex.EncodeToString(h[:])
	}
	return out, nil
}

// VerifyDirectoryLogInclusion verifies that entryHash at logIndex is included
// in the Merkle tree of treeSize with rootHash using auditPath.
func VerifyDirectoryLogInclusion(logIndex, treeSize uint64, entryHash, rootHash string, auditPath []string) error {
	if treeSize == 0 || logIndex >= treeSize || len(auditPath) > MaxDirectoryLogProofHashes {
		return ErrInvalidDirectoryLog
	}
	rawEntry, err := decodeHexSHA256(entryHash)
	if err != nil {
		return err
	}
	expectedRoot, err := decodeHexSHA256(rootHash)
	if err != nil {
		return err
	}
	fn := logIndex
	sn := treeSize - 1
	r := merkleLeafHash(rawEntry)
	for _, pHex := range auditPath {
		if sn == 0 {
			return ErrInvalidDirectoryLog
		}
		p, err := decodeHexSHA256(pHex)
		if err != nil {
			return err
		}
		if fn&1 == 1 || fn == sn {
			r = merkleNodeHash(p, r)
			for fn != 0 && fn&1 == 0 {
				fn >>= 1
				sn >>= 1
			}
		} else {
			r = merkleNodeHash(r, p)
		}
		fn >>= 1
		sn >>= 1
	}
	if sn != 0 || r != expectedRoot {
		return ErrInvalidDirectoryLog
	}
	return nil
}

// VerifyDirectoryLogConsistency verifies the RFC 6962 consistency proof
// between (oldSize, oldRoot) and (newSize, newRoot).
func VerifyDirectoryLogConsistency(oldSize uint64, oldRoot string, newSize uint64, newRoot string, proof []string) error {
	if oldSize == 0 || oldSize > newSize || len(proof) > MaxDirectoryLogProofHashes {
		return ErrInvalidDirectoryLog
	}
	first, err := decodeHexSHA256(oldRoot)
	if err != nil {
		return err
	}
	second, err := decodeHexSHA256(newRoot)
	if err != nil {
		return err
	}
	if oldSize == newSize {
		if len(proof) != 0 || first != second {
			return ErrInvalidDirectoryLog
		}
		return nil
	}
	if len(proof) == 0 {
		return ErrInvalidDirectoryLog
	}
	proofNodes := make([][32]byte, len(proof))
	for i, pHex := range proof {
		p, err := decodeHexSHA256(pHex)
		if err != nil {
			return err
		}
		proofNodes[i] = p
	}
	fn := oldSize - 1
	sn := newSize - 1
	// If oldSize is an exact power of 2, prepend oldRoot as the first proof node.
	var fr, sr [32]byte
	idx := 0
	if oldSize&(oldSize-1) == 0 {
		fr = first
		sr = first
	} else {
		fr = proofNodes[0]
		sr = proofNodes[0]
		idx = 1
	}
	for fn&1 == 1 {
		fn >>= 1
		sn >>= 1
	}
	for ; idx < len(proofNodes); idx++ {
		if sn == 0 {
			return ErrInvalidDirectoryLog
		}
		c := proofNodes[idx]
		if fn&1 == 1 || fn == sn {
			fr = merkleNodeHash(c, fr)
			sr = merkleNodeHash(c, sr)
			for fn != 0 && fn&1 == 0 {
				fn >>= 1
				sn >>= 1
			}
		} else {
			sr = merkleNodeHash(sr, c)
		}
		fn >>= 1
		sn >>= 1
	}
	if sn != 0 || fr != first || sr != second {
		return ErrInvalidDirectoryLog
	}
	return nil
}

// Validate checks one entry's self-consistency (hash recomputation).
func (e DirectoryLogEntry) Validate() error {
	if e.LogIndex == 0 && e.PrevEntryHash != GenesisPrevEntryHash {
		return fmt.Errorf("%w: genesis prev_entry_hash", ErrInvalidDirectoryLog)
	}
	if !validHexSHA256(e.PrevEntryHash) || !validHexSHA256(e.DirectorySHA256) || !validHexSHA256(e.EntryHash) || !validHexSHA256(e.RootHash) || e.IssuedAtUnix < 0 {
		return fmt.Errorf("%w: entry fields", ErrInvalidDirectoryLog)
	}
	computed, err := ComputeDirectoryLogEntryHash(e.LogIndex, e.PrevEntryHash, e.DirectorySHA256, e.IssuedAtUnix)
	if err != nil || computed != e.EntryHash {
		return fmt.Errorf("%w: entry hash mismatch", ErrInvalidDirectoryLog)
	}
	return nil
}

// ParseDirectoryLogResponse decodes the closed GET /v1/privacy-class/directory/log JSON.
func ParseDirectoryLogResponse(raw []byte) (DirectoryLogResponse, error) {
	if len(raw) == 0 || len(raw) > MaxDirectoryLogResponseBytes {
		return DirectoryLogResponse{}, fmt.Errorf("%w: size", ErrInvalidDirectoryLog)
	}
	var resp DirectoryLogResponse
	if err := decodeClosedOptional(raw, &resp, []string{"version", "tree_size", "root_hash", "key_id", "sth_signature", "entries", "inclusion_proof"}, "consistency_proof"); err != nil {
		return DirectoryLogResponse{}, fmt.Errorf("%w: %v", ErrInvalidDirectoryLog, err)
	}
	if resp.Version != DirectoryLogResponseVersion || resp.TreeSize == 0 || !validHexSHA256(resp.RootHash) || resp.KeyID == "" || resp.STHSignature == "" {
		return DirectoryLogResponse{}, fmt.Errorf("%w: header", ErrInvalidDirectoryLog)
	}
	if len(resp.Entries) == 0 || len(resp.Entries) > MaxDirectoryLogPageEntries {
		return DirectoryLogResponse{}, fmt.Errorf("%w: entries", ErrInvalidDirectoryLog)
	}
	for i, entry := range resp.Entries {
		if err := entry.Validate(); err != nil {
			return DirectoryLogResponse{}, err
		}
		if entry.LogIndex >= resp.TreeSize {
			return DirectoryLogResponse{}, fmt.Errorf("%w: log_index out of bounds", ErrInvalidDirectoryLog)
		}
		if i > 0 {
			prev := resp.Entries[i-1]
			if entry.LogIndex != prev.LogIndex+1 || entry.PrevEntryHash != prev.EntryHash {
				return DirectoryLogResponse{}, fmt.Errorf("%w: broken hash chain", ErrInvalidDirectoryLog)
			}
		}
	}
	return resp, nil
}

// VerifyDirectoryLogResponse verifies the Signed Tree Head under
// directoryPublicKey, verifies that expectedEnvelopeBytes is committed in the
// transparency log response with a valid Merkle inclusion proof (handling
// 15s cache rollovers between /directory and /directory/log), and (when
// prevHead is non-nil) verifies that the log grew monotonically without
// rollback or equivocation.
func VerifyDirectoryLogResponse(raw []byte, expectedEnvelopeBytes []byte, directoryPublicKey ed25519.PublicKey, prevHead *DirectoryLogHead) (DirectoryLogHead, error) {
	resp, err := ParseDirectoryLogResponse(raw)
	if err != nil {
		return DirectoryLogHead{}, err
	}
	if err := VerifyDirectorySTH(resp, directoryPublicKey); err != nil {
		return DirectoryLogHead{}, err
	}
	expectedSHA := DigestBytesHex(expectedEnvelopeBytes)
	latest := resp.Entries[len(resp.Entries)-1]
	if latest.LogIndex != resp.TreeSize-1 {
		return DirectoryLogHead{}, fmt.Errorf("%w: latest entry does not match tree_size", ErrInvalidDirectoryLog)
	}
	if latest.RootHash != resp.RootHash {
		return DirectoryLogHead{}, fmt.Errorf("%w: latest root_hash mismatch", ErrInvalidDirectoryLog)
	}
	matchedIdx := -1
	for i := len(resp.Entries) - 1; i >= 0; i-- {
		if resp.Entries[i].DirectorySHA256 == expectedSHA {
			matchedIdx = i
			break
		}
	}
	if matchedIdx < 0 {
		return DirectoryLogHead{}, fmt.Errorf("%w: directory_sha256 not committed in transparency log", ErrInvalidDirectoryLog)
	}
	matched := resp.Entries[matchedIdx]
	if err := VerifyDirectoryLogInclusion(matched.LogIndex, resp.TreeSize, matched.EntryHash, resp.RootHash, resp.InclusionProof); err != nil {
		// If the server returned an inclusion proof for the head entry while
		// expectedEnvelopeBytes is an earlier entry in the same contiguous
		// hash-chained page (e.g. a 15s cache rollover), the hash chain from
		// matched to latest plus latest's Merkle inclusion proof binds matched
		// into the signed root.
		if matched.LogIndex == latest.LogIndex || VerifyDirectoryLogInclusion(latest.LogIndex, resp.TreeSize, latest.EntryHash, resp.RootHash, resp.InclusionProof) != nil {
			return DirectoryLogHead{}, fmt.Errorf("%w: inclusion proof failed", ErrInvalidDirectoryLog)
		}
	}
	if prevHead != nil {
		if resp.TreeSize < prevHead.TreeSize {
			return DirectoryLogHead{}, fmt.Errorf("%w: log rolled back", ErrInvalidDirectoryLog)
		}
		if resp.TreeSize == prevHead.TreeSize {
			if resp.RootHash != prevHead.RootHash || latest.EntryHash != prevHead.EntryHash || latest.DirectorySHA256 != prevHead.DirectorySHA256 {
				return DirectoryLogHead{}, fmt.Errorf("%w: equivocation at tree_size %d", ErrInvalidDirectoryLog, resp.TreeSize)
			}
		} else {
			if err := VerifyDirectoryLogConsistency(prevHead.TreeSize, prevHead.RootHash, resp.TreeSize, resp.RootHash, resp.ConsistencyProof); err != nil {
				return DirectoryLogHead{}, fmt.Errorf("%w: consistency proof failed", ErrInvalidDirectoryLog)
			}
		}
	}
	return DirectoryLogHead{
		TreeSize:        resp.TreeSize,
		LogIndex:        latest.LogIndex,
		EntryHash:       latest.EntryHash,
		RootHash:        resp.RootHash,
		DirectorySHA256: latest.DirectorySHA256,
	}, nil
}

// MarshalDirectoryLogHead serializes a DirectoryLogHead for local buyer state.
func MarshalDirectoryLogHead(head DirectoryLogHead) ([]byte, error) {
	return json.Marshal(head)
}

// ParseDirectoryLogHead parses a previously persisted DirectoryLogHead.
func ParseDirectoryLogHead(raw []byte) (DirectoryLogHead, error) {
	var head DirectoryLogHead
	if err := decodeClosed(raw, &head, []string{"tree_size", "log_index", "entry_hash", "root_hash", "directory_sha256"}); err != nil {
		return DirectoryLogHead{}, fmt.Errorf("%w: head", ErrInvalidDirectoryLog)
	}
	if head.TreeSize == 0 || head.LogIndex != head.TreeSize-1 || !validHexSHA256(head.EntryHash) || !validHexSHA256(head.RootHash) || !validHexSHA256(head.DirectorySHA256) {
		return DirectoryLogHead{}, fmt.Errorf("%w: head fields", ErrInvalidDirectoryLog)
	}
	return head, nil
}
