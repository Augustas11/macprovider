package relayblind

import (
	"errors"
	"reflect"
	"strconv"
	"testing"
)

// The stored-node computation must match the full-log reference for every tree
// size, inclusion index, and consistency pair.
func TestDirectoryLogNodeReaderMatchesReference(t *testing.T) {
	const maxSize = 70
	var hashes []string
	nodes := map[[2]uint64][32]byte{}
	read := DirectoryLogNodeReader(func(level uint, index uint64) ([32]byte, error) {
		node, ok := nodes[[2]uint64{uint64(level), index}]
		if !ok {
			return node, errors.New("node not stored: level " + strconv.Itoa(int(level)) + " index " + strconv.FormatUint(index, 10))
		}
		return node, nil
	})
	for size := uint64(1); size <= maxSize; size++ {
		entryHash := DigestBytesHex([]byte("entry-" + strconv.FormatUint(size, 10)))
		hashes = append(hashes, entryHash)
		node, err := DirectoryLogLeafNode(entryHash)
		if err != nil {
			t.Fatal(err)
		}
		index := size - 1
		nodes[[2]uint64{0, index}] = node
		for level := uint(0); (index>>level)&1 == 1; level++ {
			node = DirectoryLogParentNode(nodes[[2]uint64{uint64(level), (index >> level) - 1}], node)
			nodes[[2]uint64{uint64(level) + 1, index >> (level + 1)}] = node
		}

		wantRoot, err := ComputeDirectoryLogRoot(hashes)
		if err != nil {
			t.Fatal(err)
		}
		if got, err := read.Root(size); err != nil || got != wantRoot {
			t.Fatalf("Root(%d) = %s, %v; want %s", size, got, err, wantRoot)
		}
		for i := uint64(0); i < size; i++ {
			want, err := ComputeDirectoryLogInclusionProof(i, hashes)
			if err != nil {
				t.Fatal(err)
			}
			if got, err := read.InclusionProof(i, size); err != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("InclusionProof(%d, %d) = %v, %v; want %v", i, size, got, err, want)
			}
		}
		for old := uint64(1); old <= size; old++ {
			want, err := ComputeDirectoryLogConsistencyProof(old, hashes)
			if err != nil {
				t.Fatal(err)
			}
			if got, err := read.ConsistencyProof(old, size); err != nil || !reflect.DeepEqual(got, want) {
				t.Fatalf("ConsistencyProof(%d, %d) = %v, %v; want %v", old, size, got, err, want)
			}
		}
	}
	if _, err := read.Root(0); !errors.Is(err, ErrInvalidDirectoryLog) {
		t.Fatalf("Root(0) err = %v", err)
	}
	if _, err := read.InclusionProof(maxSize, maxSize); !errors.Is(err, ErrInvalidDirectoryLog) {
		t.Fatalf("InclusionProof past the end err = %v", err)
	}
	for _, old := range []uint64{0, maxSize + 1} {
		if _, err := read.ConsistencyProof(old, maxSize); !errors.Is(err, ErrInvalidDirectoryLog) {
			t.Fatalf("ConsistencyProof(%d) err = %v", old, err)
		}
	}
}
