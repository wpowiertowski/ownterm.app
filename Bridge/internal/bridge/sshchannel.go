package bridge

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"sync"

	"golang.org/x/crypto/ssh"
)

// SSHPTY asks for a terminal on a channel.
type SSHPTY struct {
	// Term is the value of TERM, such as "xterm-256color".
	Term    string `json:"term"`
	Columns int    `json:"columns"`
	Rows    int    `json:"rows"`
}

// SSHChannelRequest says what to run on a new channel.
type SSHChannelRequest struct {
	// Command is run by the user's shell. Empty starts a login shell.
	Command string `json:"command,omitempty"`
	// PTY, when set, gives the program a terminal. Its error output then
	// arrives with its output.
	PTY *SSHPTY `json:"pty,omitempty"`
}

// The two streams a channel can be read from.
const (
	SSHStreamOutput = 0
	SSHStreamError  = 1
)

// SSHChannelStatus is how a channel's program ended.
type SSHChannelStatus struct {
	// Exited is false while the program runs, and when the wait timed out.
	Exited bool `json:"exited"`
	// ExitStatus is absent when the program was killed by a signal or the
	// server sent no status.
	ExitStatus *int   `json:"exitStatus,omitempty"`
	Signal     string `json:"signal,omitempty"`
	Error      string `json:"error,omitempty"`
}

// SSHChannel is a program running on the server: a shell or a command.
type SSHChannel struct {
	session *ssh.Session
	stdin   io.WriteCloser
	streams [2]*stream

	exited chan struct{} // closed when status is set
	status SSHChannelStatus

	closed    chan struct{} // closed by Close
	closeOnce sync.Once
}

// stream hands one of a channel's streams to its reader, a piece at a time.
//
// The library's own reader cannot be interrupted: after this side closes a
// channel, a read still waits until the server has closed it too, which a
// server does only once the program has ended. So a goroutine does the
// waiting, and Read can return the moment the channel is closed. The
// handover is unbuffered: nothing more is read from the server until the
// piece before has been taken, which keeps the server's flow control in
// charge of a fast program.
type stream struct {
	pieces chan []byte   // each is valid until the next receive or release
	taken  chan struct{} // the reader is done with the piece
	err    error         // why the stream ended; set before pieces is closed

	// Used by the reading side only.
	rest []byte
	held bool
}

const streamBuffer = 64 << 10

func (ch *SSHChannel) pump(source io.Reader) *stream {
	s := &stream{pieces: make(chan []byte), taken: make(chan struct{})}
	go func() {
		defer close(s.pieces)
		buffer := make([]byte, streamBuffer)
		for {
			n, err := source.Read(buffer)
			if n > 0 {
				select {
				case s.pieces <- buffer[:n]:
				case <-ch.closed:
					return
				}
				select {
				case <-s.taken:
				case <-ch.closed:
					return
				}
			}
			if err != nil {
				s.err = err
				return
			}
		}
	}()
	return s
}

// read copies the stream's next bytes into p. One goroutine at a time.
func (s *stream) read(p []byte, closed <-chan struct{}) (int, error) {
	if len(s.rest) == 0 {
		if s.held {
			s.held = false
			select {
			case s.taken <- struct{}{}:
			case <-closed:
				return 0, io.EOF
			}
		}
		select {
		case piece, ok := <-s.pieces:
			if !ok {
				if s.err != nil {
					return 0, s.err
				}
				return 0, io.EOF
			}
			s.rest, s.held = piece, true
		case <-closed:
			return 0, io.EOF
		}
	}
	n := copy(p, s.rest)
	s.rest = s.rest[n:]
	return n, nil
}

// Open starts a shell or a command on a new channel. Both of the channel's
// streams must be read, or the program stops when the server's window fills.
func (c *SSHConn) Open(request SSHChannelRequest) (*SSHChannel, error) {
	client, err := c.established()
	if err != nil {
		return nil, err
	}
	session, err := client.NewSession()
	if err != nil {
		return nil, fmt.Errorf("opening a channel: %w", err)
	}
	channel := &SSHChannel{session: session, exited: make(chan struct{}), closed: make(chan struct{})}
	fail := func(what string, err error) (*SSHChannel, error) {
		session.Close()
		return nil, fmt.Errorf("%s: %w", what, err)
	}

	if pty := request.PTY; pty != nil {
		if pty.Columns <= 0 || pty.Rows <= 0 {
			return fail("requesting a terminal", fmt.Errorf("size %dx%d is not positive", pty.Columns, pty.Rows))
		}
		modes := ssh.TerminalModes{ssh.ECHO: 1, ssh.IUTF8: 1, ssh.TTY_OP_ISPEED: 38400, ssh.TTY_OP_OSPEED: 38400}
		if err := session.RequestPty(pty.Term, pty.Rows, pty.Columns, modes); err != nil {
			return fail("requesting a terminal", err)
		}
	}
	if channel.stdin, err = session.StdinPipe(); err != nil {
		return fail("opening input", err)
	}
	output, err := session.StdoutPipe()
	if err != nil {
		return fail("opening output", err)
	}
	errorOutput, err := session.StderrPipe()
	if err != nil {
		return fail("opening error output", err)
	}
	if request.Command == "" {
		err = session.Shell()
	} else {
		err = session.Start(request.Command)
	}
	if err != nil {
		return fail("starting the program", err)
	}
	channel.streams[SSHStreamOutput] = channel.pump(output)
	channel.streams[SSHStreamError] = channel.pump(errorOutput)
	go channel.wait()
	return channel, nil
}

func (ch *SSHChannel) wait() {
	ch.status = exitStatus(ch.session.Wait())
	close(ch.exited)
}

// exitStatus turns the error of Session.Wait into a status.
func exitStatus(err error) SSHChannelStatus {
	status := SSHChannelStatus{Exited: true}
	var exit *ssh.ExitError
	var missing *ssh.ExitMissingError
	switch {
	case err == nil:
		zero := 0
		status.ExitStatus = &zero
	case errors.As(err, &exit):
		if signal := exit.Signal(); signal != "" {
			status.Signal = signal
		} else {
			code := exit.ExitStatus()
			status.ExitStatus = &code
		}
	case errors.As(err, &missing):
		// The channel closed with no status: the connection dropped, or the
		// server sent none.
	default:
		status.Error = err.Error()
	}
	return status
}

// Read reads from one of the channel's streams into p. It returns 0 and
// io.EOF when the stream has ended, and as soon as the channel is closed.
// Each stream is for one reader at a time.
func (ch *SSHChannel) Read(stream int, p []byte) (int, error) {
	if stream != SSHStreamOutput && stream != SSHStreamError {
		return 0, fmt.Errorf("no stream %d", stream)
	}
	return ch.streams[stream].read(p, ch.closed)
}

// Write sends p to the program's input.
func (ch *SSHChannel) Write(p []byte) error {
	_, err := ch.stdin.Write(p)
	return err
}

// CloseInput tells the program that its input has ended.
func (ch *SSHChannel) CloseInput() error { return ch.stdin.Close() }

// Resize tells the program's terminal its new size.
func (ch *SSHChannel) Resize(columns, rows int) error {
	if columns <= 0 || rows <= 0 {
		return fmt.Errorf("size %dx%d is not positive", columns, rows)
	}
	return ch.session.WindowChange(rows, columns)
}

// Wait blocks until the program has ended or the context ends, and reports
// how it ended. When the context ends first, Exited is false.
func (ch *SSHChannel) Wait(ctx context.Context) SSHChannelStatus {
	select {
	case <-ch.exited:
		return ch.status
	case <-ctx.Done():
		return SSHChannelStatus{}
	}
}

// Close ends the channel and every read of it. A program that is still
// running with a terminal gets a hangup from the server; one without a
// terminal may run on there. It may be called more than once.
func (ch *SSHChannel) Close() {
	ch.closeOnce.Do(func() {
		close(ch.closed)
		ch.session.Close()
	})
}

// SSHRunResult is the outcome of a command run to its end.
type SSHRunResult struct {
	Output      []byte `json:"output,omitempty"`
	ErrorOutput []byte `json:"errorOutput,omitempty"`
	// Truncated is true when either stream was longer than the limit.
	Truncated bool `json:"truncated,omitempty"`
	SSHChannelStatus
}

// Run runs a command with no terminal and collects its output, up to limit
// bytes per stream. It is for the short commands the app sends itself, such
// as the probe for tmux. When the context ends first, the command's channel
// is closed, Exited is false and the output read so far is returned.
func (c *SSHConn) Run(ctx context.Context, command string, limit int) SSHRunResult {
	channel, err := c.Open(SSHChannelRequest{Command: command})
	if err != nil {
		return SSHRunResult{SSHChannelStatus: SSHChannelStatus{Error: err.Error()}}
	}
	defer channel.Close()
	channel.CloseInput()

	var result SSHRunResult
	var buffers [2]bytes.Buffer
	var truncated [2]bool
	var readers sync.WaitGroup
	for stream := range buffers {
		readers.Add(1)
		go func() {
			defer readers.Done()
			truncated[stream] = collect(&buffers[stream], streamReader{channel, stream}, limit)
		}()
	}
	drained := make(chan struct{})
	go func() { readers.Wait(); close(drained) }()

	select {
	case <-drained:
		result.SSHChannelStatus = channel.Wait(ctx)
	case <-ctx.Done():
		// Closing the channel ends the readers.
		channel.Close()
		<-drained
	}
	result.Output = buffers[SSHStreamOutput].Bytes()
	result.ErrorOutput = buffers[SSHStreamError].Bytes()
	result.Truncated = truncated[0] || truncated[1]
	return result
}

type streamReader struct {
	channel *SSHChannel
	stream  int
}

func (r streamReader) Read(p []byte) (int, error) { return r.channel.Read(r.stream, p) }

// collect copies from r into buffer up to limit bytes and discards the rest,
// so that a program that writes more is not left blocked. It reports whether
// anything was discarded.
func collect(buffer *bytes.Buffer, r io.Reader, limit int) bool {
	if _, err := io.CopyN(buffer, r, int64(limit)); err != nil {
		return false
	}
	discarded, _ := io.Copy(io.Discard, r)
	return discarded > 0
}
