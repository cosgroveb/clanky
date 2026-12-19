package mobile

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
)

const fixtureKey = "fixture-key-only-for-wire-tests"

func newFixtureServer(t *testing.T, handler http.HandlerFunc) *httptest.Server {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
		t.Log("loopback bind denied; exercising the HTTP wire protocol with net.Pipe")
		port := int(fixturePort.Add(1)) + 30000
		pipe := &fixtureListener{
			address:     &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port},
			connections: make(chan net.Conn),
			closed:      make(chan struct{}),
		}
		// Only the serial, sandboxed tests need a dialer for the in-memory listener.
		original := http.DefaultTransport
		transport := original.(*http.Transport).Clone()
		transport.DialContext = func(ctx context.Context, _, address string) (net.Conn, error) {
			if address != pipe.Addr().String() {
				return nil, fmt.Errorf("unexpected fixture address %s", address)
			}
			return pipe.connect(ctx)
		}
		http.DefaultTransport = transport
		t.Cleanup(func() {
			http.DefaultTransport = original
			transport.CloseIdleConnections()
		})
		listener = pipe
	} else if err != nil {
		t.Fatal(err)
	}
	server := &httptest.Server{Listener: listener, Config: &http.Server{Handler: handler}}
	server.Start()
	t.Cleanup(server.Close)
	return server
}

var fixturePort atomic.Uint32

type fixtureListener struct {
	address     *net.TCPAddr
	connections chan net.Conn
	closed      chan struct{}
	once        sync.Once
}

func (l *fixtureListener) Addr() net.Addr { return l.address }

func (l *fixtureListener) Close() error {
	l.once.Do(func() { close(l.closed) })
	return nil
}

func (l *fixtureListener) Accept() (net.Conn, error) {
	select {
	case connection := <-l.connections:
		return connection, nil
	case <-l.closed:
		return nil, net.ErrClosed
	}
}

func (l *fixtureListener) connect(ctx context.Context) (net.Conn, error) {
	client, server := net.Pipe()
	select {
	case l.connections <- server:
		return client, nil
	case <-l.closed:
		client.Close()
		server.Close()
		return nil, fmt.Errorf("fixture connection: %w", net.ErrClosed)
	case <-ctx.Done():
		client.Close()
		server.Close()
		return nil, ctx.Err()
	}
}
