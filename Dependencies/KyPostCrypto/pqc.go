// Package pqc is the gomobile boundary for KyPost's packet-level checks
// absent from the upstream GopenPGP mobile API.
package pqc

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/ProtonMail/gopenpgp/v3/crypto"
)

// UserIDAddressesJSON verifies each identity's own self-certification. v6
// direct-key validity alone does not certify an appended User ID.
func UserIDAddressesJSON(armor string, unixTime int64) ([]byte, error) {
	key, err := crypto.NewKeyFromArmored(armor)
	if err != nil {
		return nil, err
	}
	entity := key.GetEntity()
	now := time.Unix(unixTime, 0)
	if _, err = entity.VerifyPrimaryKey(now, nil); err != nil {
		return []byte("[]"), nil
	}
	addresses := make([]string, 0, len(entity.Identities))
	for _, identity := range entity.Identities {
		if _, err = identity.Verify(now, nil); err == nil && identity.UserId != nil {
			addresses = append(addresses, identity.UserId.Email)
		}
	}
	sort.Strings(addresses)
	out, err := json.Marshal(addresses)
	return out, err
}

// InspectPrivateKeyJSON rejects protected, dummy and unbound subkeys before
// import. Swift additionally checks exact armor/packet framing and inventory.
func InspectPrivateKeyJSON(armor []byte) ([]byte, error) {
	armor = bytes.Clone(armor)
	defer clear(armor)
	key, err := crypto.NewKeyFromArmored(string(armor))
	if err != nil {
		return nil, err
	}
	defer key.ClearPrivateParams()
	entity := key.GetEntity()
	if entity.PrivateKey == nil || entity.PrivateKey.Encrypted || entity.PrivateKey.Dummy() {
		return nil, errors.New("unusable private key")
	}
	fp := func(raw []byte) string { return strings.ToUpper(hex.EncodeToString(raw)) }
	fingerprints := []string{fp(entity.PrimaryKey.Fingerprint)}
	for _, subkey := range entity.Subkeys {
		if subkey.PrivateKey == nil || subkey.PrivateKey.Encrypted || subkey.PrivateKey.Dummy() {
			return nil, errors.New("unusable private subkey")
		}
		if _, err = subkey.LatestValidBindingSignature(time.Time{}, nil); err != nil {
			return nil, err
		}
		fingerprints = append(fingerprints, fp(subkey.PublicKey.Fingerprint))
	}
	out, err := json.Marshal(struct {
		PrimaryFingerprint string   `json:"primaryFingerprint"`
		KeyFingerprints    []string `json:"keyFingerprints"`
	}{fingerprints[0], fingerprints})
	return out, err
}
