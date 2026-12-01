package relayblind

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestRequestPaddingPowerOfTwoBuckets(t *testing.T) {
	cases := []struct {
		plainLen   int
		wantBucket int
	}{
		{0, 256},
		{1, 256},
		{248, 256},
		{249, 512},
		{504, 512},
		{505, 1024},
		{4000, 4096},
	}
	for _, tc := range cases {
		plain := bytes.Repeat([]byte("a"), tc.plainLen)
		padded, err := PadRequestPayload(plain, MaxEncryptedRequestBytes)
		if err != nil {
			t.Fatalf("len=%d: PadRequestPayload: %v", tc.plainLen, err)
		}
		if len(padded) != tc.wantBucket {
			t.Fatalf("len=%d: padded len=%d want %d", tc.plainLen, len(padded), tc.wantBucket)
		}
		got, err := UnpadRequestPayload(padded)
		if err != nil {
			t.Fatalf("len=%d: UnpadRequestPayload: %v", tc.plainLen, err)
		}
		if !bytes.Equal(got, plain) {
			t.Fatalf("len=%d: roundtrip mismatch", tc.plainLen)
		}
	}
	// Non-zero pad byte must be rejected.
	padded, _ := PadRequestPayload([]byte("hi"), MaxEncryptedRequestBytes)
	padded[len(padded)-1] = 1
	if _, err := UnpadRequestPayload(padded); err == nil {
		t.Fatal("expected error for non-zero padding byte")
	}
}

func TestResponsePaddingFixed256Buckets(t *testing.T) {
	for _, n := range []int{0, 1, 10, 248, 249, 504, 505, 1024} {
		plain := bytes.Repeat([]byte("z"), n)
		padded, err := PadResponsePayload(plain, MaxEncryptedRequestBytes)
		if err != nil {
			t.Fatalf("n=%d: PadResponsePayload: %v", n, err)
		}
		if len(padded) < ResponsePaddingBucketBytes || len(padded)%ResponsePaddingBucketBytes != 0 {
			t.Fatalf("n=%d: padded len=%d not a 256-byte bucket", n, len(padded))
		}
		got, err := UnpadResponsePayload(padded)
		if err != nil || !bytes.Equal(got, plain) {
			t.Fatalf("n=%d: unpad err=%v", n, err)
		}
	}
}

func TestPaddingSharedFixtureVectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "test", "fixtures", "relay-blind", "privacy-padding-v1.json"))
	if err != nil {
		t.Fatalf("read shared padding fixture: %v", err)
	}
	var fixture struct {
		Version        string `json:"version"`
		RequestVectors []struct {
			Name          string `json:"name"`
			PlaintextUTF8 string `json:"plaintext_utf8"`
			PaddedHex     string `json:"padded_hex"`
			BucketBytes   int    `json:"bucket_bytes"`
		} `json:"request_vectors"`
		ResponseVectors []struct {
			Name          string `json:"name"`
			PlaintextUTF8 string `json:"plaintext_utf8"`
			PaddedHex     string `json:"padded_hex"`
			BucketBytes   int    `json:"bucket_bytes"`
		} `json:"response_vectors"`
		InvalidVectors []struct {
			Name      string `json:"name"`
			Kind      string `json:"kind"`
			PaddedHex string `json:"padded_hex"`
		} `json:"invalid_vectors"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatalf("unmarshal fixture: %v", err)
	}
	if fixture.Version != "privacy-padding-v1" {
		t.Fatalf("version = %q, want privacy-padding-v1", fixture.Version)
	}
	for _, tc := range fixture.RequestVectors {
		padded, err := PadRequestPayload([]byte(tc.PlaintextUTF8), MaxEncryptedRequestBytes)
		if err != nil {
			t.Fatalf("request %s: PadRequestPayload: %v", tc.Name, err)
		}
		if len(padded) != tc.BucketBytes {
			t.Fatalf("request %s: len=%d want %d", tc.Name, len(padded), tc.BucketBytes)
		}
		if gotHex := hex.EncodeToString(padded); gotHex != tc.PaddedHex {
			t.Fatalf("request %s: padded hex mismatch", tc.Name)
		}
		unpadded, err := UnpadRequestPayload(padded)
		if err != nil || string(unpadded) != tc.PlaintextUTF8 {
			t.Fatalf("request %s: unpad=%q err=%v", tc.Name, string(unpadded), err)
		}
	}
	for _, tc := range fixture.ResponseVectors {
		padded, err := PadResponsePayload([]byte(tc.PlaintextUTF8), MaxEncryptedRequestBytes)
		if err != nil {
			t.Fatalf("response %s: PadResponsePayload: %v", tc.Name, err)
		}
		if len(padded) != tc.BucketBytes {
			t.Fatalf("response %s: len=%d want %d", tc.Name, len(padded), tc.BucketBytes)
		}
		if gotHex := hex.EncodeToString(padded); gotHex != tc.PaddedHex {
			t.Fatalf("response %s: padded hex mismatch", tc.Name)
		}
		unpadded, err := UnpadResponsePayload(padded)
		if err != nil || string(unpadded) != tc.PlaintextUTF8 {
			t.Fatalf("response %s: unpad=%q err=%v", tc.Name, string(unpadded), err)
		}
	}
	for _, tc := range fixture.InvalidVectors {
		rawBytes, err := hex.DecodeString(tc.PaddedHex)
		if err != nil {
			t.Fatalf("invalid %s: decode hex: %v", tc.Name, err)
		}
		switch tc.Kind {
		case "request":
			if _, err := UnpadRequestPayload(rawBytes); err == nil {
				t.Fatalf("invalid %s: expected request unpad error", tc.Name)
			}
		case "response":
			if _, err := UnpadResponsePayload(rawBytes); err == nil {
				t.Fatalf("invalid %s: expected response unpad error", tc.Name)
			}
		default:
			t.Fatalf("invalid %s: unknown kind %q", tc.Name, tc.Kind)
		}
	}
}
