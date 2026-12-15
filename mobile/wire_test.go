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

type fixtureNetwork struct {
	t     *testing.T
	pipes sync.Map
}

func newFixtureNetwork(t *testing.T) *fixtureNetwork {
	t.Helper()
	original := modelTransport
	transport := original.Clone()
	transport.Proxy = http.ProxyFromEnvironment
	network := &fixtureNetwork{t: t}
	dial := transport.DialContext
	transport.DialContext = func(ctx context.Context, networkType, address string) (net.Conn, error) {
		if listener, ok := network.pipes.Load(address); ok {
			return listener.(*fixtureListener).connect(ctx)
		}
		return dial(ctx, networkType, address)
	}
	modelTransport = transport
	t.Cleanup(func() {
		modelTransport = original
		transport.CloseIdleConnections()
	})
	return network
}

func (n *fixtureNetwork) server(handler http.Handler, tls bool) *httptest.Server {
	n.t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
		n.t.Log("loopback bind denied; exercising the HTTP wire protocol with net.Pipe")
		port := int(fixturePort.Add(1)) + 30000
		pipe := &fixtureListener{
			address:     &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: port},
			connections: make(chan net.Conn),
			closed:      make(chan struct{}),
		}
		// Each test constructs fixtures before the client uses their addresses.
		n.pipes.Store(pipe.address.String(), pipe)
		listener = pipe
	} else if err != nil {
		n.t.Fatal(err)
	}
	server := &httptest.Server{Listener: listener, Config: &http.Server{Handler: handler}}
	if tls {
		server.StartTLS()
	} else {
		server.Start()
	}
	n.t.Cleanup(server.Close)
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
