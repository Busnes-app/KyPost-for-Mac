// Package xwinginterop proves that ky-primitives, the X-Wing the rest of the suite uses, opens
// what the app's own XWingCrypto.swift seals. The other direction is KyPost Tests/SpecAPqcTests.
package xwinginterop

import (
	"encoding/hex"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/Busnes-app/ky-primitives/xwing"
)

func TestGoOpensWhatTheAppSeals(t *testing.T) {
	sealer := os.Getenv("XWING_SEALER")
	if sealer == "" {
		t.Fatal("XWING_SEALER is not set: run scripts/check-xwing-interop.sh")
	}
	key, err := xwing.Generate()
	if err != nil {
		t.Fatal(err)
	}
	const info = "kypost-test/1"
	for _, message := range []string{"", "sealed by CryptoKit", strings.Repeat("ring", 4096)} {
		out, err := exec.Command(sealer, hex.EncodeToString(key.Public().Bytes()), info, message).Output()
		if err != nil {
			t.Fatalf("seal: %v", err)
		}
		sealed, err := hex.DecodeString(strings.TrimSpace(string(out)))
		if err != nil {
			t.Fatal(err)
		}
		got, err := xwing.Open(key, []byte(info), nil, sealed)
		if err != nil || string(got) != message {
			t.Fatalf("%d-byte message: got %d bytes, %v", len(message), len(got), err)
		}
		if _, err := xwing.Open(key, []byte(info+"x"), nil, sealed); err == nil {
			t.Error("opened under another info")
		}
		sealed[len(sealed)-1] ^= 1
		if _, err := xwing.Open(key, []byte(info), nil, sealed); err == nil {
			t.Error("opened a changed message")
		}
	}
}
