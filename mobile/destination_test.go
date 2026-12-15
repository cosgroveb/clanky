package mobile

import (
	"context"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
)

const fixtureKey = "fixture-key-only-for-wire-tests"

func TestCanonicalDestination(t *testing.T) {
	for input, want := range map[string]string{
		"https://EXAMPLE.test/v1":            "https://example.test:443/v1",
		"https://example.test:443/v1/":       "https://example.test:443/v1",
		"http://example.test/":               "http://example.test:80",
		"https://[2001:DB8::1]:08443/api/v1": "https://[2001:db8::1]:8443/api/v1",
	} {
		got, err := CanonicalDestination(input)
		if err != nil || got != want {
			t.Errorf("canonical destination for %q = %q, %v; want %q", input, got, err, want)
		}
	}
	for _, input := range []string{
		"//example.test", "ftp://example.test/v1", "https://user:password@example.test/v1",
		"https://example.test/v1?", "https://example.test/v1#", "https://example.test/v1?mode=a",
		"https://example.test/v1#settings", "https://example.test/v1//", "https://example.test/a/../v1",
		"https://example.test/v1%2Fother", "https://example.test/v1/%252e", "https://example.test/v1/%5C",
		"https://example.test:/v1", "https://example.test:0/v1", "https://[example.test]/v1",
	} {
		if got, err := CanonicalDestination(input); got != "" || !errors.Is(err, errInvalidDestination) {
			t.Errorf("invalid destination %q = %q, %v", input, got, err)
		}
	}
}

func TestResponsesDestinationPolicy(t *testing.T) {
	network := newFixtureNetwork(t)
	var otherDeliveries atomic.Int32
	recordOther := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		otherDeliveries.Add(1)
		body, _ := io.ReadAll(r.Body)
		t.Errorf("unapproved request %s %s, authorization present = %t, body size = %d",
			r.Method, r.URL.Path, r.Header.Get("Authorization") != "", len(body))
	})
	otherTLS := network.server(recordOther, true)
	defer otherTLS.Close()
	plain := network.server(recordOther, false)
	defer plain.Close()

	const payload = "synthetic POST body"
	for _, test := range []struct {
		name      string
		status    int
		location  string
		hops      int32
		different bool
	}{
		{"relative 307", 307, "next", 1, false},
		{"absolute path 308", 308, "/v1/next", 1, false},
		{"sibling", 307, "/v10/next", 0, true},
		{"changed port", 307, otherTLS.URL + "/v1/next", 0, true},
		{"downgrade", 308, plain.URL + "/v1/next", 0, true},
		{"301", 301, "/v1/next", 0, false},
		{"302", 302, "/v1/next", 0, false},
		{"303", 303, "/v1/next", 0, false},
		{"encoded separator", 307, "/v1/a%2fb/next", 0, false},
		{"encoded backslash", 307, "/v1/a%5cb/next", 0, false},
		{"encoded dot", 307, "/v1/%2e/next", 0, false},
		{"dot segment before normalization", 307, "/v1/../v1/next", 0, false},
		{"relative dot segment", 307, "./next", 0, false},
		{"query", 307, "/v1/next?private=token", 0, false},
		{"fragment", 307, "/v1/next#", 0, false},
		{"loop", 307, "/v1/responses", 9, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			var calls atomic.Int32
			server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				body, err := io.ReadAll(r.Body)
				if err != nil || r.Method != http.MethodPost || string(body) != payload ||
					r.Header.Get("Authorization") != "Bearer "+fixtureKey {
					t.Errorf("request %s %s did not preserve POST, credential, and body", r.Method, r.URL.Path)
				}
				switch r.URL.Path {
				case "/v1/responses":
					w.Header().Set("Location", test.location)
					w.WriteHeader(test.status)
				case "/v1/next":
					w.WriteHeader(http.StatusOK)
				default:
					recordOther(w, r)
				}
			}), true)
			defer server.Close()
			base, err := parseDestination(server.URL + "/v1/")
			if err != nil {
				t.Fatal(err)
			}
			client := scopedModelClient(base, fixtureKey)
			defer client.CloseIdleConnections()
			roots := x509.NewCertPool()
			roots.AddCert(server.Certificate())
			roots.AddCert(otherTLS.Certificate())
			transport := client.Transport.(*http.Transport)
			transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
			transport.TLSClientConfig.RootCAs = roots
			request, err := http.NewRequest(http.MethodPost, server.URL+"/v1/responses", strings.NewReader(payload))
			if err != nil {
				t.Fatal(err)
			}
			request.Header.Set("Authorization", "Bearer "+fixtureKey)
			response, err := client.Do(request)
			if response != nil {
				response.Body.Close()
			}
			switch {
			case test.hops == 1:
				if err != nil || response.StatusCode != http.StatusOK {
					t.Fatalf("same-destination redirect failed: %v", err)
				}
			case test.different:
				var target *redirectDestinationError
				if !errors.As(err, &target) || target.target == "" {
					t.Fatalf("expected an approval error with a destination, got %v", err)
				}
			default:
				if !errors.Is(err, errUnsafeRedirect) {
					t.Fatalf("expected redirect rejection, got %v", err)
				}
			}
			if got := calls.Load(); got != 1+test.hops {
				t.Errorf("initial and redirected requests = %d, want %d", got, 1+test.hops)
			}
		})
	}
	if otherDeliveries.Load() != 0 {
		t.Errorf("unapproved requests = %d", otherDeliveries.Load())
	}
}

func TestScopedModelClientDoesNotUseEnvironmentProxy(t *testing.T) {
	network := newFixtureNetwork(t)
	var proxyCalls, directCalls atomic.Int32
	proxy := network.server(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		proxyCalls.Add(1)
		w.WriteHeader(http.StatusBadGateway)
	}), false)
	defer proxy.Close()
	t.Setenv("HTTP_PROXY", proxy.URL)
	t.Setenv("http_proxy", proxy.URL)
	t.Setenv("NO_PROXY", "")
	t.Setenv("no_proxy", "")

	direct := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		directCalls.Add(1)
		if r.Host != "fixture.invalid:80" || r.Header.Get("Authorization") != "Bearer "+fixtureKey {
			t.Error("direct request did not use the configured host and credential")
		}
		w.WriteHeader(http.StatusOK)
	}), false)
	defer direct.Close()
	base, err := parseDestination("http://fixture.invalid/v1")
	if err != nil {
		t.Fatal(err)
	}
	client := scopedModelClient(base, fixtureKey)
	defer client.CloseIdleConnections()
	dial := client.Transport.(*http.Transport).DialContext
	client.Transport.(*http.Transport).DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address == "fixture.invalid:80" {
			address = direct.Listener.Addr().String()
		}
		return dial(ctx, network, address)
	}
	req, err := http.NewRequest(http.MethodPost, base.String()+"/responses", strings.NewReader("fixture"))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+fixtureKey)
	response, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	if proxyCalls.Load() != 0 || directCalls.Load() != 1 {
		t.Fatalf("proxy requests = %d, direct requests = %d", proxyCalls.Load(), directCalls.Load())
	}
}
