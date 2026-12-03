package relayblind

import (
	"encoding/hex"
	"math/bits"
)

// DirectoryLogNodeReader returns the RFC 6962 hash of the complete subtree over
// log entries [index<<level, (index+1)<<level). A log that stores these hashes
// computes its root and proofs from O(log n) reads instead of every entry. The
// results are identical to ComputeDirectoryLogRoot,
// ComputeDirectoryLogInclusionProof, and ComputeDirectoryLogConsistencyProof.
type DirectoryLogNodeReader func(level uint, index uint64) ([32]byte, error)

// DirectoryLogLeafNode is the level 0 node of one entry hash.
func DirectoryLogLeafNode(entryHash string) ([32]byte, error) {
	raw, err := decodeHexSHA256(entryHash)
	if err != nil {
		return [32]byte{}, err
	}
	return merkleLeafHash(raw), nil
}

// DirectoryLogParentNode combines two sibling nodes.
func DirectoryLogParentNode(left, right [32]byte) [32]byte {
	return merkleNodeHash(left, right)
}

// Root returns the hex Merkle root of the first size entries.
func (read DirectoryLogNodeReader) Root(size uint64) (string, error) {
	if size == 0 {
		return "", ErrInvalidDirectoryLog
	}
	root, err := read.subtree(0, size)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(root[:]), nil
}

// InclusionProof returns the audit path of logIndex in the first size entries.
func (read DirectoryLogNodeReader) InclusionProof(logIndex, size uint64) ([]string, error) {
	if logIndex >= size {
		return nil, ErrInvalidDirectoryLog
	}
	return read.inclusionPath(logIndex, 0, size)
}

// ConsistencyProof proves the first oldSize entries are a prefix of the first
// newSize entries.
func (read DirectoryLogNodeReader) ConsistencyProof(oldSize, newSize uint64) ([]string, error) {
	if oldSize == 0 || oldSize > newSize {
		return nil, ErrInvalidDirectoryLog
	}
	return read.subproof(oldSize, 0, newSize, true)
}

// subtree hashes entries [start, start+n). RFC 6962 splits keep start a
// multiple of the smallest power of two >= n, so a power-of-two range is
// always one stored node.
func (read DirectoryLogNodeReader) subtree(start, n uint64) ([32]byte, error) {
	if n&(n-1) == 0 {
		level := uint(bits.TrailingZeros64(n))
		return read(level, start>>level)
	}
	k := largestPowerOf2LessThan(n)
	left, err := read.subtree(start, k)
	if err != nil {
		return [32]byte{}, err
	}
	right, err := read.subtree(start+k, n-k)
	if err != nil {
		return [32]byte{}, err
	}
	return merkleNodeHash(left, right), nil
}

func (read DirectoryLogNodeReader) appendSubtree(path []string, start, n uint64) ([]string, error) {
	node, err := read.subtree(start, n)
	if err != nil {
		return nil, err
	}
	return append(path, hex.EncodeToString(node[:])), nil
}

func (read DirectoryLogNodeReader) inclusionPath(index, start, n uint64) ([]string, error) {
	if n == 1 {
		return []string{}, nil
	}
	k := largestPowerOf2LessThan(n)
	if index < k {
		path, err := read.inclusionPath(index, start, k)
		if err != nil {
			return nil, err
		}
		return read.appendSubtree(path, start+k, n-k)
	}
	path, err := read.inclusionPath(index-k, start+k, n-k)
	if err != nil {
		return nil, err
	}
	return read.appendSubtree(path, start, k)
}

// subproof is RFC 6962 §2.1.2 SUBPROOF(m, D[start:start+n], complete).
func (read DirectoryLogNodeReader) subproof(m, start, n uint64, complete bool) ([]string, error) {
	if m == n {
		if complete {
			return []string{}, nil
		}
		return read.appendSubtree(nil, start, n)
	}
	k := largestPowerOf2LessThan(n)
	if m <= k {
		proof, err := read.subproof(m, start, k, complete)
		if err != nil {
			return nil, err
		}
		return read.appendSubtree(proof, start+k, n-k)
	}
	proof, err := read.subproof(m-k, start+k, n-k, false)
	if err != nil {
		return nil, err
	}
	return read.appendSubtree(proof, start, k)
}
