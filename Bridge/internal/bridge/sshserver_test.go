package bridge

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"
)

// An SSH server inside the test process, so that the conversation can be
// tested where no container runs. Its programs are just enough to exercise a
// channel: see runProgram.

func newSigner(t *testing.T) ssh.Signer {
	t.Helper()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	return signer
}

// startSSHServer serves connections with config and returns its address and
// host key.
func startSSHServer(t *testing.T, config *ssh.ServerConfig) (string, ssh.PublicKey) {
	t.Helper()
	hostKey := newSigner(t)
	config.AddHostKey(hostKey)
	// A second key of another kind, as most servers have. The client should
	// still be shown the Ed25519 key.
	ecdsaKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ecdsaSigner, err := ssh.NewSignerFromKey(ecdsaKey)
	if err != nil {
		t.Fatal(err)
	}
	config.AddHostKey(ecdsaSigner)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go serveSSH(conn, config)
		}
	}()
	return listener.Addr().String(), hostKey.PublicKey()
}

func serveSSH(conn net.Conn, config *ssh.ServerConfig) {
	defer conn.Close()
	server, channels, requests, err := ssh.NewServerConn(conn, config)
	if err != nil {
		return
	}
	defer server.Close()
	// Answers keepalive requests with a failure, as OpenSSH does.
	go ssh.DiscardRequests(requests)
	for offered := range channels {
		if offered.ChannelType() != "session" {
			offered.Reject(ssh.UnknownChannelType, "only sessions")
			continue
		}
		channel, requests, err := offered.Accept()
		if err != nil {
			return
		}
		go serveSession(server, channel, requests)
	}
}

func serveSession(server *ssh.ServerConn, channel ssh.Channel, requests <-chan *ssh.Request) {
	defer channel.Close()
	resized := make(chan string, 4)
	for request := range requests {
		switch request.Type {
		case "pty-req":
			request.Reply(true, nil)
		case "window-change":
			var size struct{ Columns, Rows, Width, Height uint32 }
			ssh.Unmarshal(request.Payload, &size)
			resized <- fmt.Sprintf("size %dx%d", size.Columns, size.Rows)
		case "shell", "exec":
			var command struct{ Command string }
			if request.Type == "exec" {
				ssh.Unmarshal(request.Payload, &command)
			}
			request.Reply(true, nil)
			go func() {
				status := runProgram(server, channel, command.Command, resized)
				if status >= 0 {
					channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{uint32(status)}))
				}
				channel.Close()
			}()
		default:
			request.Reply(false, nil)
		}
	}
}

// runProgram plays the program a channel asked for and returns its exit
// status, or -1 to close the channel without one.
//
//	(shell)     echoes each line; "exit N" ends it; prints "size CxR" when resized
//	echo TEXT   prints TEXT
//	fail        prints "bad" to the error stream, status 3
//	cat         copies its input to its output
//	flood N     prints N bytes
//	hang        runs until the connection closes
//	drop        closes the whole connection
func runProgram(server *ssh.ServerConn, channel ssh.Channel, command string, resized <-chan string) int {
	name, argument, _ := strings.Cut(command, " ")
	switch name {
	case "":
		lines := make(chan string)
		go func() {
			defer close(lines)
			buffer := make([]byte, 0, 256)
			one := make([]byte, 1)
			for {
				if _, err := channel.Read(one); err != nil {
					return
				}
				if one[0] != '\n' {
					buffer = append(buffer, one[0])
					continue
				}
				lines <- string(buffer)
				buffer = buffer[:0]
			}
		}()
		for {
			select {
			case size := <-resized:
				io.WriteString(channel, size+"\r\n")
			case line, ok := <-lines:
				if !ok {
					return -1
				}
				if code, found := strings.CutPrefix(line, "exit "); found {
					status, _ := strconv.Atoi(code)
					return status
				}
				io.WriteString(channel, "you said "+line+"\r\n")
			}
		}
	case "echo":
		io.WriteString(channel, argument+"\n")
		return 0
	case "fail":
		io.WriteString(channel.Stderr(), "bad\n")
		return 3
	case "cat":
		io.Copy(channel, channel)
		return 0
	case "flood":
		count, _ := strconv.Atoi(argument)
		channel.Write(make([]byte, count))
		return 0
	case "hang":
		server.Wait()
		return -1
	case "drop":
		server.Close()
		return -1
	default:
		io.WriteString(channel.Stderr(), "unknown program\n")
		return 127
	}
}
