package eip55

import (
	"encoding/hex"
	"errors"
	"fmt"
	"strings"

	"golang.org/x/crypto/sha3"
)

const (
	addressByteLen = 20
	addressHexLen  = 2 + 2*addressByteLen
)

var (
	ErrBadFormat        = errors.New("eip55: invalid address format")
	ErrChecksumMismatch = errors.New("eip55: checksum mismatch")
)

// ParseAndCanonicalize implements EIP-55 parsing and canonicalization:
// pure-lowercase and pure-uppercase 40-hex addresses skip checksum validation;
// mixed-case addresses must match their Keccak-256 EIP-55 checksum exactly.
func ParseAndCanonicalize(input string) (string, error) {
	if len(input) != addressHexLen {
		return "", ErrBadFormat
	}
	if !strings.HasPrefix(input, "0x") && !strings.HasPrefix(input, "0X") {
		return "", ErrBadFormat
	}
	hexBody := input[2:]
	if !isHexAlphabet(hexBody) {
		return "", ErrBadFormat
	}
	lower := strings.ToLower(hexBody)
	canonical := "0x" + applyChecksum(lower)

	pureLower := hexBody == lower
	pureUpper := hexBody == strings.ToUpper(hexBody)
	if pureLower || pureUpper {
		return canonical, nil
	}
	if "0x"+hexBody != canonical {
		return "", ErrChecksumMismatch
	}
	return canonical, nil
}

// NormalizeAddress returns the 0x-prefixed lowercase form of a valid EIP-55 address.
func NormalizeAddress(input string) (string, error) {
	canonical, err := ParseAndCanonicalize(input)
	if err != nil {
		return "", err
	}
	return strings.ToLower(canonical), nil
}

// AddressBytes decodes a valid EIP-55 address into its 20-byte representation.
func AddressBytes(input string) ([20]byte, error) {
	canonical, err := ParseAndCanonicalize(input)
	if err != nil {
		return [20]byte{}, err
	}
	raw, err := hex.DecodeString(canonical[2:])
	if err != nil {
		return [20]byte{}, fmt.Errorf("hex decode after canonicalize: %w", err)
	}
	var out [20]byte
	copy(out[:], raw)
	return out, nil
}

func applyChecksum(lowerHex string) string {
	hash := sha3.NewLegacyKeccak256()
	_, _ = hash.Write([]byte(lowerHex))
	digest := hash.Sum(nil)

	out := []byte(lowerHex)
	for i := 0; i < len(out); i++ {
		hashNibble := digest[i/2]
		if i%2 == 0 {
			hashNibble >>= 4
		}
		hashNibble &= 0x0f
		if hashNibble >= 8 && out[i] >= 'a' && out[i] <= 'f' {
			out[i] = out[i] - 'a' + 'A'
		}
	}
	return string(out)
}

func isHexAlphabet(s string) bool {
	for _, r := range s {
		if (r >= '0' && r <= '9') || (r >= 'a' && r <= 'f') || (r >= 'A' && r <= 'F') {
			continue
		}
		return false
	}
	return true
}
