package bridge

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// answers is how a test plays the app's part of the conversation.
type answers struct {
	rejectHostKey bool
	keys          []SSHKey
	passwords     []string // one per attempt; when they run out, the attempt is cancelled
	interactive   []string
	// before runs ahead of each answer.
	before func(SSHEvent)
}

// converse answers questions until the conversation reaches connected or
// failed, and returns every event it saw.
func converse(t *testing.T, conn *SSHConn, a answers) []SSHEvent {
	t.Helper()
	var events []SSHEvent
	for {
		event := conn.NextEvent()
		events = append(events, event)
		var reply SSHReply
		switch event.Type {
		case SSHEventHostKey:
			reply.Accept = !a.rejectHostKey
		case SSHEventPublicKeys:
			reply.Keys = a.keys
		case SSHEventPassword:
			if event.Attempt > len(a.passwords) {
				reply.Cancel = true
			} else {
				reply.Password = a.passwords[event.Attempt-1]
			}
		case SSHEventInteractive:
			reply.Answers = a.interactive
		case SSHEventBanner:
			continue
		case SSHEventConnected, SSHEventFailed, SSHEventClosed:
			return events
		default:
			t.Fatalf("unexpected event %+v", event)
		}
		if a.before != nil {
			a.before(event)
		}
		if err := conn.Reply(reply); err != nil {
			t.Fatalf("reply to %s: %v", event.Type, err)
		}
	}
}

func last(events []SSHEvent) SSHEvent { return events[len(events)-1] }

func types(events []SSHEvent) string {
	names := make([]string, len(events))
	for i, event := range events {
		names[i] = event.Type
	}
	return strings.Join(names, " ")
}

func passwordServer(t *testing.T, password string) (string, ssh.PublicKey) {
	return startSSHServer(t, &ssh.ServerConfig{
		PasswordCallback: func(_ ssh.ConnMetadata, given []byte) (*ssh.Permissions, error) {
			if string(given) == password {
				return nil, nil
			}
			return nil, errors.New("wrong password")
		},
	})
}

// connect opens a connection to a server that takes the password "secret".
func connect(t *testing.T) *SSHConn {
	t.Helper()
	address, _ := passwordServer(t, "secret")
	conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester"})
	t.Cleanup(conn.Close)
	if event := last(converse(t, conn, answers{passwords: []string{"secret"}})); event.Type != SSHEventConnected {
		t.Fatalf("did not connect: %+v", event)
	}
	return conn
}

func within(t *testing.T, d time.Duration) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), d)
	t.Cleanup(cancel)
	return ctx
}

func TestSSHPasswordLogin(t *testing.T) {
	address, hostKey := passwordServer(t, "secret")
	conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester"})
	defer conn.Close()
	events := converse(t, conn, answers{passwords: []string{"wrong", "secret"}})
	if got, want := types(events), "hostKey password password connected"; got != want {
		t.Fatalf("events: %s, want %s", got, want)
	}
	key := events[0]
	if key.Address != address || key.KeyType != "ssh-ed25519" ||
		!bytes.Equal(key.Key, hostKey.Marshal()) || key.Fingerprint != ssh.FingerprintSHA256(hostKey) {
		t.Errorf("host key event does not describe the server's key: %+v", key)
	}
	if events[1].Attempt != 1 || events[2].Attempt != 2 {
		t.Errorf("password attempts numbered %d and %d", events[1].Attempt, events[2].Attempt)
	}
	if version := last(events).ServerVersion; !strings.HasPrefix(version, "SSH-2.0-") {
		t.Errorf("server version %q", version)
	}
}

func TestSSHHostKeyAlgorithms(t *testing.T) {
	algorithms := defaultHostKeyAlgorithms()
	if len(algorithms) < 6 || !strings.Contains(algorithms[0], "ed25519") {
		t.Errorf("default host key algorithms: %v", algorithms)
	}
	for _, algorithm := range algorithms {
		if algorithm == ssh.KeyAlgoRSA || algorithm == ssh.InsecureKeyAlgoDSA {
			t.Errorf("%s is offered by default", algorithm)
		}
	}
	// The test server has an Ed25519 and an ECDSA key. Asked for ECDSA
	// only, it presents that one.
	address, _ := passwordServer(t, "secret")
	conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester", HostKeyAlgorithms: []string{ssh.KeyAlgoECDSA256}})
	defer conn.Close()
	events := converse(t, conn, answers{passwords: []string{"secret"}})
	if events[0].KeyType != ssh.KeyAlgoECDSA256 || last(events).Type != SSHEventConnected {
		t.Errorf("events %+v", events)
	}
}

func TestSSHFailures(t *testing.T) {
	address, _ := passwordServer(t, "secret")
	// A server is asked about keys only if it takes them.
	keysOnly, _ := startSSHServer(t, &ssh.ServerConfig{
		PublicKeyCallback: func(ssh.ConnMetadata, ssh.PublicKey) (*ssh.Permissions, error) {
			return nil, errors.New("no key is accepted")
		},
	})
	silent, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer silent.Close()
	closed, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	closed.Close()

	cases := []struct {
		name    string
		request SSHRequest
		answers answers
		reason  string
		events  string
	}{
		{"wrong password three times", SSHRequest{Address: address},
			answers{passwords: []string{"a", "b", "c"}}, SSHReasonAuthentication,
			"hostKey password password password failed"},
		{"host key rejected", SSHRequest{Address: address},
			answers{rejectHostKey: true}, SSHReasonHostKeyRejected, "hostKey failed"},
		{"cancelled at the password", SSHRequest{Address: address},
			answers{}, SSHReasonCancelled, "hostKey password failed"},
		{"unreadable private key", SSHRequest{Address: keysOnly},
			answers{keys: []SSHKey{{PEM: "not a key"}}}, SSHReasonProtocol, "hostKey publicKeys failed"},
		{"nothing listens", SSHRequest{Address: closed.Addr().String()},
			answers{}, SSHReasonUnreachable, "failed"},
		{"server says nothing", SSHRequest{Address: silent.Addr().String(), HandshakeTimeoutMillis: 200},
			answers{}, SSHReasonTimeout, "failed"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			c.request.User = "tester"
			conn := StartSSH(DirectDial, c.request)
			defer conn.Close()
			events := converse(t, conn, c.answers)
			if got := types(events); got != c.events {
				t.Errorf("events: %s, want %s", got, c.events)
			}
			if event := last(events); event.Reason != c.reason || event.Error == "" {
				t.Errorf("reason %q with error %q, want reason %q and an error", event.Reason, event.Error, c.reason)
			}
			if event := conn.NextEvent(); event.Type != SSHEventClosed {
				t.Errorf("after the failure: %+v, want closed", event)
			}
		})
	}
}

// A person reading a fingerprint must not run into the handshake timeout.
func TestSSHNoTimeoutWhileTheAppThinks(t *testing.T) {
	address, _ := passwordServer(t, "secret")
	conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester", HandshakeTimeoutMillis: 200})
	defer conn.Close()
	events := converse(t, conn, answers{
		passwords: []string{"secret"},
		before:    func(SSHEvent) { time.Sleep(300 * time.Millisecond) },
	})
	if event := last(events); event.Type != SSHEventConnected {
		t.Fatalf("did not connect: %+v", event)
	}
}

func TestSSHPublicKeyLogin(t *testing.T) {
	key, public := newKey(t)
	other, _ := newKey(t)
	address, _ := startSSHServer(t, &ssh.ServerConfig{
		PublicKeyCallback: func(_ ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if bytes.Equal(key.Marshal(), public.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("unknown key")
		},
	})
	for name, passphrase := range map[string]string{"plain": "", "with passphrase": "open sesame"} {
		t.Run(name, func(t *testing.T) {
			conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester"})
			defer conn.Close()
			// The first key is refused, the second accepted.
			keys := []SSHKey{privateKey(t, other, ""), privateKey(t, key, passphrase)}
			events := converse(t, conn, answers{keys: keys})
			if got, want := types(events), "hostKey publicKeys connected"; got != want {
				t.Fatalf("events: %s, want %s (%+v)", got, want, last(events))
			}
		})
	}
	t.Run("passphrase missing", func(t *testing.T) {
		locked := privateKey(t, key, "open sesame")
		locked.Passphrase = ""
		if _, err := ParseSSHPrivateKey(locked); err == nil || !strings.Contains(err.Error(), "passphrase") {
			t.Errorf("error %v, want one that names the passphrase", err)
		}
	})
}

// newKey makes a key pair for a user.
func newKey(t *testing.T) (ed25519.PrivateKey, ssh.PublicKey) {
	t.Helper()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	return private, signer.PublicKey()
}

// privateKey writes a key in OpenSSH format, as the app hands keys over.
func privateKey(t *testing.T, key ed25519.PrivateKey, passphrase string) SSHKey {
	t.Helper()
	var block *pem.Block
	var err error
	if passphrase == "" {
		block, err = ssh.MarshalPrivateKey(key, "test")
	} else {
		block, err = ssh.MarshalPrivateKeyWithPassphrase(key, "test", []byte(passphrase))
	}
	if err != nil {
		t.Fatal(err)
	}
	return SSHKey{PEM: string(pem.EncodeToMemory(block)), Passphrase: passphrase}
}

func TestSSHKeyboardInteractive(t *testing.T) {
	address, _ := startSSHServer(t, &ssh.ServerConfig{
		BannerCallback: func(ssh.ConnMetadata) string { return "authorised use only\n" },
		KeyboardInteractiveCallback: func(_ ssh.ConnMetadata, challenge ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			got, err := challenge("Two steps", "Answer both", []string{"Password: ", "Code: "}, []bool{false, true})
			if err != nil {
				return nil, err
			}
			if len(got) != 2 || got[0] != "secret" || got[1] != "123456" {
				return nil, errors.New("wrong answers")
			}
			return nil, nil
		},
	})
	conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester"})
	defer conn.Close()
	events := converse(t, conn, answers{interactive: []string{"secret", "123456"}})
	if got, want := types(events), "hostKey banner interactive connected"; got != want {
		t.Fatalf("events: %s, want %s (%+v)", got, want, last(events))
	}
	if events[1].Message != "authorised use only\n" {
		t.Errorf("banner %q", events[1].Message)
	}
	challenge := events[2]
	want := []SSHPrompt{{Text: "Password: ", Echo: false}, {Text: "Code: ", Echo: true}}
	if challenge.Name != "Two steps" || challenge.Instruction != "Answer both" ||
		len(challenge.Prompts) != 2 || challenge.Prompts[0] != want[0] || challenge.Prompts[1] != want[1] {
		t.Errorf("challenge %+v", challenge)
	}
}

func TestSSHReplyAndClose(t *testing.T) {
	address, _ := passwordServer(t, "secret")
	if err := connect(t).Reply(SSHReply{Accept: true}); err == nil {
		t.Error("a reply was accepted with no question pending")
	}
	conn := StartSSH(DirectDial, SSHRequest{Address: address, User: "tester"})
	if event := conn.NextEvent(); event.Type != SSHEventHostKey {
		t.Fatalf("first event %+v", event)
	}
	// Closing with a question pending ends the conversation.
	conn.Close()
	conn.Close()
	deadline := time.After(5 * time.Second)
	done := make(chan struct{})
	go func() {
		for conn.NextEvent().Type != SSHEventClosed {
		}
		close(done)
	}()
	select {
	case <-done:
	case <-deadline:
		t.Fatal("no closed event after Close")
	}
	if err := conn.Reply(SSHReply{Accept: true}); err == nil {
		t.Error("a reply after the end was accepted")
	}
	if _, err := conn.Open(SSHChannelRequest{}); err == nil {
		t.Error("a channel opened on a closed connection")
	}
}

func TestSSHRun(t *testing.T) {
	conn := connect(t)
	status := func(code int) *int { return &code }
	cases := []struct {
		command     string
		limit       int
		output      string
		errorOutput string
		exit        *int
		truncated   bool
	}{
		{"echo hello", 1024, "hello\n", "", status(0), false},
		{"fail", 1024, "", "bad\n", status(3), false},
		{"flood 5000", 100, strings.Repeat("\x00", 100), "", status(0), true},
	}
	for _, c := range cases {
		t.Run(c.command, func(t *testing.T) {
			result := conn.Run(within(t, 5*time.Second), c.command, c.limit)
			if string(result.Output) != c.output || string(result.ErrorOutput) != c.errorOutput {
				t.Errorf("output %q, error output %q", result.Output, result.ErrorOutput)
			}
			if !result.Exited || result.ExitStatus == nil || *result.ExitStatus != *c.exit || result.Error != "" {
				t.Errorf("status %+v, want exit %d", result.SSHChannelStatus, *c.exit)
			}
			if result.Truncated != c.truncated {
				t.Errorf("truncated %v", result.Truncated)
			}
		})
	}
	t.Run("time limit", func(t *testing.T) {
		start := time.Now()
		result := conn.Run(within(t, 200*time.Millisecond), "hang", 1024)
		if result.Exited || result.Error != "" {
			t.Errorf("status %+v, want no exit and no error", result.SSHChannelStatus)
		}
		if time.Since(start) > 3*time.Second {
			t.Errorf("took %v", time.Since(start))
		}
	})
}

// readUntil reads the channel's output until it contains marker.
func readUntil(t *testing.T, channel *SSHChannel, marker string) string {
	t.Helper()
	var seen strings.Builder
	buffer := make([]byte, 4096)
	for !strings.Contains(seen.String(), marker) {
		n, err := channel.Read(SSHStreamOutput, buffer)
		seen.Write(buffer[:n])
		if err != nil {
			t.Fatalf("output ended before %q: %v; saw %q", marker, err, seen.String())
		}
	}
	return seen.String()
}

func TestSSHShellChannel(t *testing.T) {
	conn := connect(t)
	if _, err := conn.Open(SSHChannelRequest{PTY: &SSHPTY{Term: "xterm-256color"}}); err == nil {
		t.Error("a terminal of no size was accepted")
	}
	channel, err := conn.Open(SSHChannelRequest{PTY: &SSHPTY{Term: "xterm-256color", Columns: 80, Rows: 24}})
	if err != nil {
		t.Fatal(err)
	}
	defer channel.Close()

	if status := channel.Wait(within(t, 50*time.Millisecond)); status.Exited {
		t.Errorf("the shell has exited already: %+v", status)
	}
	if err := channel.Write([]byte("hello\n")); err != nil {
		t.Fatal(err)
	}
	readUntil(t, channel, "you said hello\r\n")
	if err := channel.Resize(100, 30); err != nil {
		t.Fatal(err)
	}
	readUntil(t, channel, "size 100x30\r\n")
	if err := channel.Resize(0, 30); err == nil {
		t.Error("a size of no columns was accepted")
	}
	if err := channel.Write([]byte("exit 7\n")); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadAll(readerOf(channel, SSHStreamOutput)); err != nil {
		t.Fatal(err)
	}
	status := channel.Wait(within(t, 5*time.Second))
	if !status.Exited || status.ExitStatus == nil || *status.ExitStatus != 7 {
		t.Errorf("status %+v, want exit 7", status)
	}
	if _, err := channel.Read(5, nil); err == nil {
		t.Error("a stream that does not exist was read")
	}
}

func readerOf(channel *SSHChannel, stream int) io.Reader { return streamReader{channel, stream} }

func TestSSHInputEnds(t *testing.T) {
	conn := connect(t)
	channel, err := conn.Open(SSHChannelRequest{Command: "cat"})
	if err != nil {
		t.Fatal(err)
	}
	defer channel.Close()
	go io.Copy(io.Discard, readerOf(channel, SSHStreamError))
	if err := channel.Write([]byte("through and back")); err != nil {
		t.Fatal(err)
	}
	if err := channel.CloseInput(); err != nil {
		t.Fatal(err)
	}
	output, err := io.ReadAll(readerOf(channel, SSHStreamOutput))
	if err != nil || string(output) != "through and back" {
		t.Errorf("output %q, error %v", output, err)
	}
	if status := channel.Wait(within(t, 5*time.Second)); status.ExitStatus == nil || *status.ExitStatus != 0 {
		t.Errorf("status %+v", status)
	}
}

func TestSSHPingAndDisconnect(t *testing.T) {
	conn := connect(t)
	if err := conn.Ping(within(t, 5*time.Second)); err != nil {
		t.Fatalf("ping: %v", err)
	}
	channel, err := conn.Open(SSHChannelRequest{Command: "drop"})
	if err != nil {
		t.Fatal(err)
	}
	if event := conn.NextEvent(); event.Type != SSHEventDisconnected || event.Reason != SSHReasonConnectionLost {
		t.Errorf("event %+v, want disconnected, connection lost", event)
	}
	if status := channel.Wait(within(t, 5*time.Second)); !status.Exited || status.ExitStatus != nil {
		t.Errorf("status of the dropped channel: %+v", status)
	}
	if err := conn.Ping(within(t, time.Second)); err == nil {
		t.Error("ping succeeded on a dropped connection")
	}

	conn = connect(t)
	conn.Close()
	if event := conn.NextEvent(); event.Type != SSHEventDisconnected || event.Reason != SSHReasonClosed {
		t.Errorf("event %+v, want disconnected, closed", event)
	}
	if err := conn.Ping(within(t, time.Second)); err == nil {
		t.Error("ping succeeded on a closed connection")
	}
}

// The containers of Tests/Servers: a real sshd, a real shell and real tmux.
func TestSSHAgainstTestServers(t *testing.T) {
	env := testServers(t)
	keyPEM, err := os.ReadFile(env["OWNTERM_TEST_SSH_KEY"])
	if err != nil {
		t.Fatal(err)
	}
	user, password := env["OWNTERM_TEST_SSH_USER"], env["OWNTERM_TEST_SSH_PASSWORD"]
	logins := map[string]answers{
		"password": {passwords: []string{password}},
		"key":      {keys: []SSHKey{{PEM: string(keyPEM)}}},
	}
	for _, server := range []string{"OWNTERM_TEST_SSH_TMUX", "OWNTERM_TEST_SSH_NO_TMUX"} {
		for name, login := range logins {
			t.Run(server+"/"+name, func(t *testing.T) {
				conn := StartSSH(DirectDial, SSHRequest{Address: env[server], User: user})
				defer conn.Close()
				if event := last(converse(t, conn, login)); event.Type != SSHEventConnected {
					t.Fatalf("did not connect: %+v", event)
				}
				// The probe of section 4.4.
				result := conn.Run(within(t, 10*time.Second), "command -v tmux >/dev/null && tmux -V", 4096)
				hasTmux := server == "OWNTERM_TEST_SSH_TMUX"
				if !result.Exited || result.ExitStatus == nil || (*result.ExitStatus == 0) != hasTmux {
					t.Errorf("probe: %+v, output %q", result.SSHChannelStatus, result.Output)
				}
				if hasTmux && !strings.HasPrefix(string(result.Output), "tmux ") {
					t.Errorf("probe output %q", result.Output)
				}
			})
		}
	}

	t.Run("wrong password", func(t *testing.T) {
		conn := StartSSH(DirectDial, SSHRequest{Address: env["OWNTERM_TEST_SSH_TMUX"], User: user})
		defer conn.Close()
		event := last(converse(t, conn, answers{passwords: []string{"no", "no", "no"}}))
		if event.Type != SSHEventFailed || event.Reason != SSHReasonAuthentication {
			t.Errorf("event %+v, want failed, authentication", event)
		}
	})

	conn := StartSSH(DirectDial, SSHRequest{Address: env["OWNTERM_TEST_SSH_TMUX"], User: user})
	defer conn.Close()
	if event := last(converse(t, conn, logins["key"])); event.Type != SSHEventConnected {
		t.Fatalf("did not connect: %+v", event)
	}

	t.Run("terminal", func(t *testing.T) {
		channel, err := conn.Open(SSHChannelRequest{PTY: &SSHPTY{Term: "xterm-256color", Columns: 80, Rows: 24}})
		if err != nil {
			t.Fatal(err)
		}
		defer channel.Close()
		// The markers are split in the command so that the echo of the typed
		// line does not contain them.
		channel.Write([]byte("echo be''gin $TERM $(stty size) e''nd\n"))
		readUntil(t, channel, "begin xterm-256color 24 80 end")
		if err := channel.Resize(132, 43); err != nil {
			t.Fatal(err)
		}
		channel.Write([]byte("echo be''gin $(stty size) e''nd\n"))
		readUntil(t, channel, "begin 43 132 end")
		channel.Write([]byte("exit 5\n"))
		io.Copy(io.Discard, readerOf(channel, SSHStreamOutput))
		if status := channel.Wait(within(t, 10*time.Second)); status.ExitStatus == nil || *status.ExitStatus != 5 {
			t.Errorf("status %+v, want exit 5", status)
		}
	})

	// A server closes a channel only when its program has ended. Closing on
	// this side must not wait for that.
	t.Run("close ends a read", func(t *testing.T) {
		start := time.Now()
		result := conn.Run(within(t, 300*time.Millisecond), "echo started; sleep 20", 1024)
		if result.Exited || string(result.Output) != "started\n" {
			t.Errorf("status %+v, output %q", result.SSHChannelStatus, result.Output)
		}
		channel, err := conn.Open(SSHChannelRequest{Command: "sleep 20"})
		if err != nil {
			t.Fatal(err)
		}
		time.AfterFunc(200*time.Millisecond, channel.Close)
		if n, err := channel.Read(SSHStreamOutput, make([]byte, 16)); n != 0 || err != io.EOF {
			t.Errorf("read returned %d, %v", n, err)
		}
		if took := time.Since(start); took > 5*time.Second {
			t.Errorf("took %v", took)
		}
	})

	t.Run("signal", func(t *testing.T) {
		result := conn.Run(within(t, 10*time.Second), "kill -TERM $$", 1024)
		if !result.Exited || result.Signal != "TERM" || result.ExitStatus != nil {
			t.Errorf("status %+v, want signal TERM", result.SSHChannelStatus)
		}
	})

	// The rate that milestone M1 asks for is measured on a device; this one
	// shows what the Go side alone does, and that 50 MB arrive intact.
	t.Run("throughput", func(t *testing.T) {
		const size = 50 << 20
		channel, err := conn.Open(SSHChannelRequest{Command: fmt.Sprintf("head -c %d /dev/zero", size)})
		if err != nil {
			t.Fatal(err)
		}
		defer channel.Close()
		go io.Copy(io.Discard, readerOf(channel, SSHStreamError))
		start := time.Now()
		received, err := io.CopyBuffer(io.Discard, readerOf(channel, SSHStreamOutput), make([]byte, 64<<10))
		if err != nil || received != size {
			t.Fatalf("received %d of %d bytes: %v", received, size, err)
		}
		seconds := time.Since(start).Seconds()
		t.Logf("%d MB in %.2f s: %.0f MB/s", size>>20, seconds, float64(size>>20)/seconds)
	})

	t.Run("forced disconnect", func(t *testing.T) {
		// Kills the server process that serves this connection.
		conn.Run(within(t, 10*time.Second), "kill -KILL $PPID", 1024)
		if event := conn.NextEvent(); event.Type != SSHEventDisconnected || event.Reason != SSHReasonConnectionLost {
			t.Errorf("event %+v, want disconnected, connection lost", event)
		}
	})
}

func TestGenerateSSHKey(t *testing.T) {
	key := GenerateSSHKey("ownterm-test")
	if key.Error != "" {
		t.Fatal(key.Error)
	}
	signer, err := ParseSSHPrivateKey(SSHKey{PEM: key.PEM})
	if err != nil {
		t.Fatalf("the generated key does not parse: %v", err)
	}
	public, comment, _, _, err := ssh.ParseAuthorizedKey([]byte(key.AuthorizedKey))
	if err != nil {
		t.Fatalf("the authorized_keys line does not parse: %v", err)
	}
	if !bytes.Equal(public.Marshal(), signer.PublicKey().Marshal()) || comment != "ownterm-test" {
		t.Errorf("line %q does not match the private key", key.AuthorizedKey)
	}
	if key.Fingerprint != ssh.FingerprintSHA256(public) || public.Type() != "ssh-ed25519" {
		t.Errorf("fingerprint %q, type %q", key.Fingerprint, public.Type())
	}
	if other := GenerateSSHKey(""); other.PEM == key.PEM || strings.Contains(other.AuthorizedKey, "ownterm") {
		t.Error("a second key equals the first, or carries its comment")
	}
}
