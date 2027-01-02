package bridge

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"strings"

	"golang.org/x/crypto/ssh"
)

// SSHGeneratedKey is a new key pair.
type SSHGeneratedKey struct {
	// PEM is the private key in OpenSSH format, with no passphrase.
	PEM string `json:"pem,omitempty"`
	// AuthorizedKey is the line to add to a server's authorized_keys.
	AuthorizedKey string `json:"authorizedKey,omitempty"`
	Fingerprint   string `json:"fingerprint,omitempty"`
	Error         string `json:"error,omitempty"`
}

// GenerateSSHKey makes an Ed25519 key pair. It serves the M1 test screen:
// from milestone M4 the app generates and holds its keys in Swift.
func GenerateSSHKey(comment string) SSHGeneratedKey {
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return SSHGeneratedKey{Error: err.Error()}
	}
	block, err := ssh.MarshalPrivateKey(private, comment)
	if err != nil {
		return SSHGeneratedKey{Error: err.Error()}
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		return SSHGeneratedKey{Error: err.Error()}
	}
	line := strings.TrimSuffix(string(ssh.MarshalAuthorizedKey(signer.PublicKey())), "\n")
	if comment != "" {
		line += " " + comment
	}
	return SSHGeneratedKey{
		PEM:           string(pem.EncodeToMemory(block)),
		AuthorizedKey: line,
		Fingerprint:   ssh.FingerprintSHA256(signer.PublicKey()),
	}
}
