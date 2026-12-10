package supervisor

import (
	"strings"
	"testing"
)

func TestTailBufferKeepsOnlyTheLastBytes(t *testing.T) {
	b := &tailBuffer{limit: 8}
	for _, chunk := range []string{"abc", "defgh", "ijklmnop", "q"} {
		if n, err := b.Write([]byte(chunk)); err != nil || n != len(chunk) {
			t.Fatal(n, err)
		}
	}
	if got := b.String(); got != "jklmnopq" {
		t.Fatalf("tail = %q", got)
	}
	b.Write([]byte(strings.Repeat("x", 100)))
	if got := b.String(); got != strings.Repeat("x", 8) {
		t.Fatalf("oversized write tail = %q", got)
	}
}
