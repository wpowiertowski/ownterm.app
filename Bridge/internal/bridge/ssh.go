package bridge

import (
	"context"
	"errors"
	"fmt"
	"net"
	"sort"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

// The SSH client of docs/ARCHITECTURE.md, section 4.2.
//
// A connection is a conversation. The app starts it with StartSSH and then
// reads events with NextEvent. Some events are questions: whether to trust a
// host key, which keys to offer, what the password is. The handshake waits
// until the app answers with Reply. The bridge decides nothing itself: it
// trusts no host key and holds no credential.

// SSHRequest says where to connect and as whom.
type SSHRequest struct {
	// Address is "host" or "host:port"; the port is 22 by default.
	Address string `json:"address"`
	User    string `json:"user"`
	// HandshakeTimeoutMillis bounds the dial, and each stretch of the
	// handshake in which the bridge waits for the server. Time spent waiting
	// for the app's answers does not count. 15 seconds by default.
	HandshakeTimeoutMillis int `json:"handshakeTimeoutMillis,omitempty"`
	// HostKeyAlgorithms, when set, are the host key algorithms to accept, in
	// order of preference. A client that already knows a host's key names
	// that key's algorithms here, so that the server presents the same key.
	// By default Ed25519 keys are preferred, then ECDSA, then RSA.
	HostKeyAlgorithms []string `json:"hostKeyAlgorithms,omitempty"`
}

// Event types. The first group are questions and need a Reply.
const (
	SSHEventHostKey     = "hostKey"     // Address, KeyType, Key, Fingerprint; answer: Accept
	SSHEventPublicKeys  = "publicKeys"  // answer: Keys, possibly none
	SSHEventPassword    = "password"    // Attempt, from 1; answer: Password
	SSHEventInteractive = "interactive" // Name, Instruction, Prompts; answer: Answers

	SSHEventBanner       = "banner"       // Message: text the server sent before authentication
	SSHEventConnected    = "connected"    // ServerVersion
	SSHEventFailed       = "failed"       // Reason, Error: the connection was never established
	SSHEventDisconnected = "disconnected" // Reason, Error: an established connection ended
	SSHEventClosed       = "closed"       // there are no more events
)

// Reasons given with a failed or disconnected event.
const (
	SSHReasonUnreachable     = "unreachable"     // the dial failed
	SSHReasonTimeout         = "timeout"         // the server did not answer in time
	SSHReasonHostKeyRejected = "hostKeyRejected" // the app answered a hostKey event with no
	SSHReasonAuthentication  = "authentication"  // the server accepted none of the credentials
	SSHReasonCancelled       = "cancelled"       // the app answered a question with Cancel
	SSHReasonClosed          = "closed"          // the app closed the connection
	SSHReasonProtocol        = "protocol"        // anything else that went wrong in the handshake
	SSHReasonConnectionLost  = "connectionLost"  // the connection ended without the app closing it
)

// SSHPrompt is one question of a keyboard-interactive challenge.
type SSHPrompt struct {
	Text string `json:"text"`
	// Echo is false when the answer must not be shown while typed.
	Echo bool `json:"echo"`
}

// SSHEvent is one step of the conversation. Which members are set depends on
// Type; see the event constants.
type SSHEvent struct {
	Type          string      `json:"type"`
	Address       string      `json:"address,omitempty"`
	KeyType       string      `json:"keyType,omitempty"`
	Key           []byte      `json:"key,omitempty"` // the public key in SSH wire format
	Fingerprint   string      `json:"fingerprint,omitempty"`
	Message       string      `json:"message,omitempty"`
	Attempt       int         `json:"attempt,omitempty"`
	Name          string      `json:"name,omitempty"`
	Instruction   string      `json:"instruction,omitempty"`
	Prompts       []SSHPrompt `json:"prompts,omitempty"`
	ServerVersion string      `json:"serverVersion,omitempty"`
	Reason        string      `json:"reason,omitempty"`
	Error         string      `json:"error,omitempty"`
}

// SSHKey is a private key in OpenSSH or PEM format, with its passphrase if it
// has one.
type SSHKey struct {
	PEM        string `json:"pem"`
	Passphrase string `json:"passphrase,omitempty"`
}

// SSHReply answers the question that is pending. Cancel abandons the
// connection attempt, whatever the question was.
type SSHReply struct {
	Cancel   bool     `json:"cancel,omitempty"`
	Accept   bool     `json:"accept,omitempty"`
	Keys     []SSHKey `json:"keys,omitempty"`
	Password string   `json:"password,omitempty"`
	Answers  []string `json:"answers,omitempty"`
}

const (
	defaultHandshakeTimeout = 15 * time.Second
	// How often the server may refuse a password before the attempt ends.
	passwordAttempts = 3
	clientVersion    = "SSH-2.0-OwnTerm_" + Version
)

// SSHConn is one SSH connection, from the dial to its end.
type SSHConn struct {
	events  chan SSHEvent
	replies chan SSHReply
	done    chan struct{} // closed by Close
	cancel  context.CancelFunc
	timeout time.Duration

	mu      sync.Mutex
	pending bool   // a question is waiting for Reply
	reason  string // why the handshake is being abandoned, when the bridge knows
	conn    net.Conn
	client  *ssh.Client
	closed  bool
}

// StartSSH begins connecting and returns at once. The conversation is read
// with NextEvent. Close must be called in the end, whatever happened.
func StartSSH(dial DialFunc, request SSHRequest) *SSHConn {
	ctx, cancel := context.WithCancel(context.Background())
	c := &SSHConn{
		events:  make(chan SSHEvent, 8),
		replies: make(chan SSHReply, 1),
		done:    make(chan struct{}),
		cancel:  cancel,
		timeout: time.Duration(request.HandshakeTimeoutMillis) * time.Millisecond,
	}
	if c.timeout <= 0 {
		c.timeout = defaultHandshakeTimeout
	}
	go c.run(ctx, dial, request)
	return c
}

// NextEvent blocks until the conversation's next event. After a failed or
// disconnected event, and after Close, it returns closed events.
func (c *SSHConn) NextEvent() SSHEvent {
	event, ok := <-c.events
	if !ok {
		return SSHEvent{Type: SSHEventClosed}
	}
	return event
}

// Reply answers the pending question.
func (c *SSHConn) Reply(reply SSHReply) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.pending {
		return errors.New("no question is waiting for an answer")
	}
	c.pending = false
	c.replies <- reply
	return nil
}

// Close ends the connection and the conversation. It may be called at any
// time, from any goroutine, and more than once.
func (c *SSHConn) Close() {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	c.pending = false
	if c.reason == "" {
		c.reason = SSHReasonClosed
	}
	conn, client := c.conn, c.client
	c.mu.Unlock()

	close(c.done)
	c.cancel()
	if client != nil {
		client.Close()
	}
	if conn != nil {
		conn.Close()
	}
}

// Ping asks the server for a reply and reports whether one came before the
// context ended. It is the liveness probe of the connection state machine.
func (c *SSHConn) Ping(ctx context.Context) error {
	client, err := c.established()
	if err != nil {
		return err
	}
	result := make(chan error, 1)
	go func() {
		// Servers answer a request they do not know with a failure, which is
		// still an answer: only an error means the connection is gone.
		_, _, err := client.SendRequest("keepalive@openssh.com", true, nil)
		result <- err
	}()
	select {
	case err := <-result:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (c *SSHConn) established() (*ssh.Client, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.client == nil || c.closed {
		return nil, errors.New("the SSH connection is not established")
	}
	return c.client, nil
}

// run is the only goroutine that sends events, and it closes the channel.
func (c *SSHConn) run(ctx context.Context, dial DialFunc, request SSHRequest) {
	defer close(c.events)
	defer c.cancel()

	address := WithDefaultSSHPort(request.Address)
	dialCtx, stop := context.WithTimeout(ctx, c.timeout)
	conn, err := dial(dialCtx, "tcp", address)
	stop()
	if err != nil {
		reason := SSHReasonUnreachable
		if errors.Is(err, context.DeadlineExceeded) {
			reason = SSHReasonTimeout
		}
		c.emit(SSHEvent{Type: SSHEventFailed, Reason: c.reasonOr(reason), Error: err.Error()})
		return
	}
	if !c.adopt(conn) {
		conn.Close()
		c.emit(SSHEvent{Type: SSHEventFailed, Reason: SSHReasonClosed, Error: "closed before the handshake"})
		return
	}

	hostKeyAlgorithms := request.HostKeyAlgorithms
	if len(hostKeyAlgorithms) == 0 {
		hostKeyAlgorithms = defaultHostKeyAlgorithms()
	}
	config := &ssh.ClientConfig{
		User:              request.User,
		ClientVersion:     clientVersion,
		HostKeyAlgorithms: hostKeyAlgorithms,
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			reply, err := c.ask(SSHEvent{
				Type:        SSHEventHostKey,
				Address:     address,
				KeyType:     key.Type(),
				Key:         key.Marshal(),
				Fingerprint: ssh.FingerprintSHA256(key),
			})
			if err != nil {
				return err
			}
			if !reply.Accept {
				return c.abandon(SSHReasonHostKeyRejected, "the host key was not accepted")
			}
			return nil
		},
		BannerCallback: func(message string) error {
			c.emit(SSHEvent{Type: SSHEventBanner, Message: message})
			return nil
		},
		Auth: c.authMethods(),
	}

	conn.SetDeadline(time.Now().Add(c.timeout))
	clientConn, channels, requests, err := ssh.NewClientConn(conn, address, config)
	if err != nil {
		conn.Close()
		c.emit(SSHEvent{Type: SSHEventFailed, Reason: c.reasonOr(handshakeFailure(err)), Error: err.Error()})
		return
	}
	conn.SetDeadline(time.Time{})
	client := ssh.NewClient(clientConn, channels, requests)
	if !c.establish(client) {
		client.Close()
		c.emit(SSHEvent{Type: SSHEventFailed, Reason: SSHReasonClosed, Error: "closed during the handshake"})
		return
	}
	c.emit(SSHEvent{Type: SSHEventConnected, ServerVersion: string(clientConn.ServerVersion())})

	err = client.Wait()
	event := SSHEvent{Type: SSHEventDisconnected, Reason: c.reasonOr(SSHReasonConnectionLost)}
	if err != nil {
		event.Error = err.Error()
	}
	c.emit(event)
}

// authMethods are tried in this order, each only if the server allows it. The
// library tries "none" first by itself, which is what Tailscale SSH accepts.
func (c *SSHConn) authMethods() []ssh.AuthMethod {
	passwordAttempt := 0
	return []ssh.AuthMethod{
		ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			reply, err := c.ask(SSHEvent{Type: SSHEventPublicKeys})
			if err != nil {
				return nil, err
			}
			signers := make([]ssh.Signer, 0, len(reply.Keys))
			for i, key := range reply.Keys {
				signer, err := ParseSSHPrivateKey(key)
				if err != nil {
					return nil, c.abandon(SSHReasonProtocol, fmt.Sprintf("private key %d of %d: %v", i+1, len(reply.Keys), err))
				}
				signers = append(signers, signer)
			}
			return signers, nil
		}),
		ssh.KeyboardInteractive(func(name, instruction string, questions []string, echos []bool) ([]string, error) {
			// Servers end a challenge with a request that asks nothing.
			if len(questions) == 0 {
				return nil, nil
			}
			prompts := make([]SSHPrompt, len(questions))
			for i, question := range questions {
				prompts[i] = SSHPrompt{Text: question, Echo: i < len(echos) && echos[i]}
			}
			reply, err := c.ask(SSHEvent{Type: SSHEventInteractive, Name: name, Instruction: instruction, Prompts: prompts})
			if err != nil {
				return nil, err
			}
			if len(reply.Answers) != len(questions) {
				return nil, c.abandon(SSHReasonProtocol, fmt.Sprintf("%d answers for %d prompts", len(reply.Answers), len(questions)))
			}
			return reply.Answers, nil
		}),
		ssh.RetryableAuthMethod(ssh.PasswordCallback(func() (string, error) {
			passwordAttempt++
			reply, err := c.ask(SSHEvent{Type: SSHEventPassword, Attempt: passwordAttempt})
			if err != nil {
				return "", err
			}
			return reply.Password, nil
		}), passwordAttempts),
	}
}

// ParseSSHPrivateKey reads a private key in OpenSSH or PEM format.
func ParseSSHPrivateKey(key SSHKey) (ssh.Signer, error) {
	if key.Passphrase != "" {
		return ssh.ParsePrivateKeyWithPassphrase([]byte(key.PEM), []byte(key.Passphrase))
	}
	signer, err := ssh.ParsePrivateKey([]byte(key.PEM))
	var missing *ssh.PassphraseMissingError
	if errors.As(err, &missing) {
		return nil, errors.New("the key is protected by a passphrase")
	}
	return signer, err
}

// emit sends an event unless the connection has been closed.
func (c *SSHConn) emit(event SSHEvent) {
	select {
	case c.events <- event:
	case <-c.done:
		// Nobody may be reading any more. A terminal event still fits if the
		// reader is only slow.
		select {
		case c.events <- event:
		default:
		}
	}
}

// ask sends a question and waits for the app's answer. The server is not
// held to the handshake timeout while the app thinks: a person may be
// reading a fingerprint or typing a password.
func (c *SSHConn) ask(question SSHEvent) (SSHReply, error) {
	c.mu.Lock()
	conn := c.conn
	c.pending = true
	c.mu.Unlock()

	conn.SetDeadline(time.Time{})
	c.emit(question)
	select {
	case reply := <-c.replies:
		conn.SetDeadline(time.Now().Add(c.timeout))
		if reply.Cancel {
			return reply, c.abandon(SSHReasonCancelled, "cancelled")
		}
		return reply, nil
	case <-c.done:
		return SSHReply{}, errors.New("closed")
	}
}

// abandon records why the handshake ends and returns the error that ends it.
func (c *SSHConn) abandon(reason, message string) error {
	c.mu.Lock()
	if c.reason == "" {
		c.reason = reason
	}
	c.mu.Unlock()
	return errors.New(message)
}

func (c *SSHConn) reasonOr(fallback string) string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.reason != "" {
		return c.reason
	}
	return fallback
}

func (c *SSHConn) adopt(conn net.Conn) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return false
	}
	c.conn = conn
	return true
}

func (c *SSHConn) establish(client *ssh.Client) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return false
	}
	c.client = client
	return true
}

// defaultHostKeyAlgorithms is the library's list of secure host key
// algorithms with Ed25519 first, then ECDSA, then RSA, which is the order
// OpenSSH prefers. The library's own order starts with RSA. A server with
// several keys then presents the one that the user will most likely be
// shown by `ssh` on another machine, and the one with the shortest blob.
func defaultHostKeyAlgorithms() []string {
	rank := func(algorithm string) int {
		switch {
		case strings.Contains(algorithm, "ed25519"):
			return 0
		case strings.Contains(algorithm, "ecdsa"):
			return 1
		default:
			return 2
		}
	}
	algorithms := ssh.SupportedAlgorithms().HostKeys
	sort.SliceStable(algorithms, func(i, j int) bool { return rank(algorithms[i]) < rank(algorithms[j]) })
	return algorithms
}

// handshakeFailure names the reason for a handshake error that the bridge did
// not cause itself.
func handshakeFailure(err error) string {
	var netErr net.Error
	switch {
	case errors.As(err, &netErr) && netErr.Timeout():
		return SSHReasonTimeout
	case strings.Contains(err.Error(), "unable to authenticate"):
		return SSHReasonAuthentication
	default:
		return SSHReasonProtocol
	}
}
