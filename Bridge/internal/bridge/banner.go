package bridge

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

// DialFunc opens a connection. Both the device's own network and the tailnet
// node provide one.
type DialFunc func(ctx context.Context, network, address string) (net.Conn, error)

// BannerResult is what ReadSSHBanner learned, in the form the C API returns it.
type BannerResult struct {
	// Banner is the server's SSH identification line, without the line ending.
	Banner string `json:"banner,omitempty"`
	Error  string `json:"error,omitempty"`
	// DialMillis is how long the connection took to open; TotalMillis
	// includes reading the banner. Both are set on failure too.
	DialMillis  int64 `json:"dialMillis"`
	TotalMillis int64 `json:"totalMillis"`
}

// Lines a server may send before its identification line (RFC 4253, 4.2),
// and the longest line to accept. Both are far above what real servers send.
const (
	maxPreBannerLines = 64
	maxBannerLine     = 4096
)

// WithDefaultSSHPort returns address with port 22 added if it has no port.
// IPv6 literals without a port must be in brackets or bare, as in "fd7a::1".
func WithDefaultSSHPort(address string) string {
	if _, _, err := net.SplitHostPort(address); err == nil {
		return address
	}
	return net.JoinHostPort(strings.Trim(address, "[]"), "22")
}

// ReadSSHBanner connects to address and returns the server's SSH
// identification line, such as "SSH-2.0-OpenSSH_9.6p1". It proves that a
// host is reachable and speaks SSH without authenticating. The context's
// deadline covers the dial and the read.
func ReadSSHBanner(ctx context.Context, dial DialFunc, address string) BannerResult {
	start := time.Now()
	var res BannerResult
	fail := func(err error) BannerResult {
		res.Error = err.Error()
		res.TotalMillis = time.Since(start).Milliseconds()
		return res
	}

	conn, err := dial(ctx, "tcp", WithDefaultSSHPort(address))
	res.DialMillis = time.Since(start).Milliseconds()
	if err != nil {
		return fail(err)
	}
	defer conn.Close()
	if deadline, ok := ctx.Deadline(); ok {
		conn.SetReadDeadline(deadline)
	}
	// Closing the connection is what interrupts a blocked read on cancellation.
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()

	reader := bufio.NewReaderSize(conn, maxBannerLine)
	for range maxPreBannerLines {
		line, isPrefix, err := reader.ReadLine()
		if err != nil {
			// The read deadline and the context's deadline are the same instant, and
			// either timer can fire first. Report both as the context's error.
			if ctx.Err() != nil {
				err = ctx.Err()
			} else if errors.Is(err, os.ErrDeadlineExceeded) {
				err = context.DeadlineExceeded
			}
			return fail(fmt.Errorf("reading SSH banner: %w", err))
		}
		if isPrefix {
			return fail(errors.New("reading SSH banner: line too long"))
		}
		if text := string(line); strings.HasPrefix(text, "SSH-") {
			res.Banner = text
			res.TotalMillis = time.Since(start).Milliseconds()
			return res
		}
	}
	return fail(errors.New("reading SSH banner: no SSH identification line"))
}

// DirectDial dials over the device's own network.
func DirectDial(ctx context.Context, network, address string) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, network, address)
}
