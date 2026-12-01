package relayblind

import (
	"bytes"
	"encoding/binary"
	"errors"
	"time"
)

const (
	// SPEC-041-R003 v0.8.0 (H1): request payloads are padded to power-of-two
	// buckets (minimum 256 bytes, capped at MaxEncryptedRequestBytes) so
	// encrypted_request_bytes and ciphertext size never leak exact plaintext
	// length.
	RequestPaddingMinBucketBytes = 256

	// SPEC-049-R014 v0.9.0 (H1): response frames are padded to fixed 256-byte
	// buckets and flushed on a 100 ms time tick with TTFT delay capped at 100 ms.
	ResponsePaddingBucketBytes = 256
	ResponseFlushTick          = 100 * time.Millisecond
	ResponseMaxTTFTDelay       = 100 * time.Millisecond

	paddingHeaderBytes = 8
)

var (
	requestPaddingMagic  = [4]byte{'M', 'P', 'D', '1'}
	responsePaddingMagic = [4]byte{'M', 'P', 'R', '1'}
)

// PadRequestPayload wraps plaintext with the canonical 8-byte header
// ("MPD1" || u32be(len)) and zero-pads it to the next power-of-two bucket
// (minimum 256 bytes, capped at maxBytes when maxBytes > 0).
func PadRequestPayload(plaintext []byte, maxBytes int) ([]byte, error) {
	if maxBytes <= 0 {
		maxBytes = MaxEncryptedRequestBytes
	}
	needed := paddingHeaderBytes + len(plaintext)
	if needed > maxBytes {
		return nil, errors.New("request payload exceeds maximum padded size")
	}
	bucket := RequestPaddingMinBucketBytes
	for bucket < needed {
		next := bucket << 1
		if next <= 0 || next > maxBytes {
			bucket = maxBytes
			break
		}
		bucket = next
	}
	if bucket > maxBytes {
		bucket = maxBytes
	}
	out := make([]byte, bucket)
	copy(out[:4], requestPaddingMagic[:])
	binary.BigEndian.PutUint32(out[4:8], uint32(len(plaintext)))
	copy(out[8:], plaintext)
	return out, nil
}

// UnpadRequestPayload strips canonical power-of-two request padding. If the
// payload does not carry the "MPD1" magic header, it is returned unchanged so
// pre-v0.8.0 vectors remain readable.
func UnpadRequestPayload(padded []byte) ([]byte, error) {
	if len(padded) < 4 || !bytes.Equal(padded[:4], requestPaddingMagic[:]) {
		return padded, nil
	}
	return unpadCanonical(padded, requestPaddingMagic)
}

// PadResponsePayload wraps a response frame plaintext with the canonical 8-byte
// header ("MPR1" || u32be(len)) and zero-pads it to a multiple of 256 bytes
// (minimum 256 bytes, capped at maxBytes when maxBytes > 0).
func PadResponsePayload(plaintext []byte, maxBytes int) ([]byte, error) {
	if maxBytes <= 0 {
		maxBytes = MaxEncryptedRequestBytes
	}
	needed := paddingHeaderBytes + len(plaintext)
	if needed > maxBytes {
		return nil, errors.New("response payload exceeds maximum padded size")
	}
	bucket := ((needed + ResponsePaddingBucketBytes - 1) / ResponsePaddingBucketBytes) * ResponsePaddingBucketBytes
	if bucket < ResponsePaddingBucketBytes {
		bucket = ResponsePaddingBucketBytes
	}
	if bucket > maxBytes {
		bucket = maxBytes
	}
	out := make([]byte, bucket)
	copy(out[:4], responsePaddingMagic[:])
	binary.BigEndian.PutUint32(out[4:8], uint32(len(plaintext)))
	copy(out[8:], plaintext)
	return out, nil
}

// UnpadResponsePayload strips canonical 256-byte bucket response padding. If
// the payload does not carry the "MPR1" magic header, it is returned unchanged
// so pre-v0.9.0 vectors remain readable.
func UnpadResponsePayload(padded []byte) ([]byte, error) {
	if len(padded) < 4 || !bytes.Equal(padded[:4], responsePaddingMagic[:]) {
		return padded, nil
	}
	return unpadCanonical(padded, responsePaddingMagic)
}

func unpadCanonical(padded []byte, magic [4]byte) ([]byte, error) {
	if len(padded) < paddingHeaderBytes || !bytes.Equal(padded[:4], magic[:]) {
		return nil, errors.New("invalid padded payload header")
	}
	n := int(binary.BigEndian.Uint32(padded[4:8]))
	if n < 0 || paddingHeaderBytes+n > len(padded) {
		return nil, errors.New("invalid padded payload length")
	}
	for _, b := range padded[paddingHeaderBytes+n:] {
		if b != 0 {
			return nil, errors.New("non-zero padding byte")
		}
	}
	out := make([]byte, n)
	copy(out, padded[paddingHeaderBytes:paddingHeaderBytes+n])
	return out, nil
}
