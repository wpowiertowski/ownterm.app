package bridge

import (
	"bufio"
	"context"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// serve starts a listener that writes greeting to each connection and then
// waits for the client to close it.
func serve(t *testing.T, greeting string) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				conn.Write([]byte(greeting))
				conn.Read(make([]byte, 1))
			}()
		}
	}()
	return ln.Addr().String()
}

func banner(t *testing.T, address string, timeout time.Duration) BannerResult {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return ReadSSHBanner(ctx, DirectDial, address)
}

func TestReadSSHBanner(t *testing.T) {
	res := banner(t, serve(t, "SSH-2.0-TestServer_1.0 comment\r\n"), 5*time.Second)
	if res.Error != "" || res.Banner != "SSH-2.0-TestServer_1.0 comment" {
		t.Fatalf("got %+v", res)
	}
}

// RFC 4253, 4.2: a server may send other lines before its identification.
func TestReadSSHBannerSkipsEarlierLines(t *testing.T) {
	res := banner(t, serve(t, "Welcome\r\nAuthorised use only\nSSH-2.0-After\r\n"), 5*time.Second)
	if res.Error != "" || res.Banner != "SSH-2.0-After" {
		t.Fatalf("got %+v", res)
	}
}

func TestReadSSHBannerFailures(t *testing.T) {
	closed, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	refused := closed.Addr().String()
	closed.Close()

	cases := []struct {
		name, address, want string
		timeout             time.Duration
	}{
		{"not SSH", serve(t, strings.Repeat("HTTP/1.1 400 Bad Request\r\n", 100)), "no SSH identification line", 5 * time.Second},
		{"line too long", serve(t, strings.Repeat("x", 3*maxBannerLine)), "line too long", 5 * time.Second},
		{"silent server", serve(t, ""), "deadline exceeded", 300 * time.Millisecond},
		{"connection refused", refused, "refused", 5 * time.Second},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			res := banner(t, c.address, c.timeout)
			if res.Banner != "" || !strings.Contains(res.Error, c.want) {
				t.Fatalf("got %+v, want an error containing %q", res, c.want)
			}
		})
	}
}

func TestWithDefaultSSHPort(t *testing.T) {
	for address, want := range map[string]string{
		"example.com":      "example.com:22",
		"example.com:2222": "example.com:2222",
		"host":             "host:22",
		"192.0.2.1":        "192.0.2.1:22",
		"fd7a:115c::1":     "[fd7a:115c::1]:22",
		"[fd7a:115c::1]":   "[fd7a:115c::1]:22",
		"[fd7a::1]:2222":   "[fd7a::1]:2222",
	} {
		if got := WithDefaultSSHPort(address); got != want {
			t.Errorf("WithDefaultSSHPort(%q) = %q, want %q", address, got, want)
		}
	}
}

// testServers reads the addresses that Tests/Servers/up.sh wrote. The test is
// skipped when the servers are not running, unless OWNTERM_REQUIRE_TEST_SERVERS
// is set, as it is in CI, where a skip would hide a missing server.
func testServers(t *testing.T) map[string]string {
	t.Helper()
	path := filepath.Join("..", "..", "..", "Tests", "Servers", ".env.test")
	file, err := os.Open(path)
	if err != nil {
		if os.Getenv("OWNTERM_REQUIRE_TEST_SERVERS") != "" {
			t.Fatalf("test servers are required but %s is missing: run Tests/Servers/up.sh", path)
		}
		t.Skipf("test servers are not running (%s is missing): run Tests/Servers/up.sh", path)
	}
	defer file.Close()
	vars := map[string]string{}
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		if name, value, ok := strings.Cut(scanner.Text(), "="); ok {
			vars[name] = value
		}
	}
	return vars
}

func TestReadSSHBannerFromTestServers(t *testing.T) {
	vars := testServers(t)
	for _, name := range []string{"OWNTERM_TEST_SSH_TMUX", "OWNTERM_TEST_SSH_NO_TMUX"} {
		address := vars[name]
		if address == "" {
			t.Fatalf("%s is not in .env.test", name)
		}
		res := banner(t, address, 10*time.Second)
		if !strings.HasPrefix(res.Banner, "SSH-2.0-OpenSSH") {
			t.Errorf("%s (%s): got %+v", name, address, res)
		}
	}
}
