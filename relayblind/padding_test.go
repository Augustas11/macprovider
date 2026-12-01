package relayblind

import (
	"bytes"
	"sync"
	"testing"
	"time"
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

func TestResponseTickCoalescerFlushesWithinTTFTCap(t *testing.T) {
	var mu sync.Mutex
	var frames [][]byte
	var finals []bool
	var firstFlushAt time.Time

	start := time.Now()
	c := NewResponseTickCoalescer(25*time.Millisecond, func(padded []byte, final bool) error {
		mu.Lock()
		defer mu.Unlock()
		if firstFlushAt.IsZero() {
			firstFlushAt = time.Now()
		}
		frames = append(frames, padded)
		finals = append(finals, final)
		return nil
	})
	if err := c.Push([]byte("tok1 ")); err != nil {
		t.Fatal(err)
	}
	if err := c.Push([]byte("tok2")); err != nil {
		t.Fatal(err)
	}
	time.Sleep(50 * time.Millisecond)
	if err := c.Close([]byte(`{"status":"complete"}`)); err != nil {
		t.Fatal(err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(frames) != 2 {
		t.Fatalf("got %d frames, want 2 (1 coalesced tick + 1 final)", len(frames))
	}
	if firstFlushAt.Sub(start) > 100*time.Millisecond {
		t.Fatalf("TTFT delay %v exceeded 100ms cap", firstFlushAt.Sub(start))
	}
	for i, f := range frames {
		if len(f)%ResponsePaddingBucketBytes != 0 {
			t.Fatalf("frame %d len=%d not a 256-byte bucket", i, len(f))
		}
	}
	got0, err := UnpadResponsePayload(frames[0])
	if err != nil || string(got0) != "tok1 tok2" {
		t.Fatalf("coalesced frame = %q err=%v", string(got0), err)
	}
	if finals[0] || !finals[1] {
		t.Fatalf("finals = %v, want [false true]", finals)
	}
}
