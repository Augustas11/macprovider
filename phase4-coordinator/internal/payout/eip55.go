package payout

import (
	"errors"

	"github.com/augstar/macprovider-coordinator/internal/eip55"
)

// ParseAndCanonicalizeEIP55 implements SPEC-016 §3.2 step 2 by delegating to
// the single canonical leaf package internal/eip55 (ADR-002) and mapping
// sentinel errors to payout's ErrBadFormat / ErrChecksumMismatch.
func ParseAndCanonicalizeEIP55(input string) (canonical string, err error) {
	canonical, err = eip55.ParseAndCanonicalize(input)
	if err != nil {
		if errors.Is(err, eip55.ErrChecksumMismatch) {
			return "", ErrChecksumMismatch
		}
		return "", ErrBadFormat
	}
	return canonical, nil
}

// CanonicalizeEIP55 is a convenience wrapper returning the canonical form.
func CanonicalizeEIP55(input string) (string, error) {
	return ParseAndCanonicalizeEIP55(input)
}

// NormalizeAddress returns the 0x-prefixed lowercase form.
func NormalizeAddress(input string) (string, error) {
	out, err := eip55.NormalizeAddress(input)
	if err != nil {
		if errors.Is(err, eip55.ErrChecksumMismatch) {
			return "", ErrChecksumMismatch
		}
		return "", ErrBadFormat
	}
	return out, nil
}

// AddressBytes decodes a canonical or pure-case address into its 20-byte form.
func AddressBytes(input string) ([20]byte, error) {
	out, err := eip55.AddressBytes(input)
	if err != nil {
		if errors.Is(err, eip55.ErrChecksumMismatch) {
			return [20]byte{}, ErrChecksumMismatch
		}
		return [20]byte{}, ErrBadFormat
	}
	return out, nil
}
