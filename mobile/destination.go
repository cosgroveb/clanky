package mobile

import (
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
)

var (
	errInvalidDestination = errors.New("enter an HTTP or HTTPS API base URL with a host and an unambiguous path")
	errUnsafeRedirect     = errors.New("the model endpoint returned an unsafe redirect")
)

type redirectDestinationError struct{ target string }

func (*redirectDestinationError) Error() string {
	return "the redirect needs approval for a different model destination"
}

// CanonicalDestination returns the scheme, host, effective port and API base path.
// HTTP approval is checked separately when creating a session.
func CanonicalDestination(baseURL string) (string, error) {
	destination, err := parseDestination(baseURL)
	if err != nil {
		return "", err
	}
	return destination.String(), nil
}

func parseDestination(raw string) (url.URL, error) {
	parsed, err := url.Parse(raw)
	if err != nil || strings.ContainsAny(raw, "?#") {
		return url.URL{}, errInvalidDestination
	}
	return canonicalDestination(parsed)
}

func canonicalDestination(u *url.URL) (url.URL, error) {
	if (u.Scheme != "https" && u.Scheme != "http") || u.Opaque != "" ||
		u.User != nil || u.ForceQuery || u.RawQuery != "" || u.Fragment != "" ||
		!safeModelPath(u.EscapedPath()) || (u.Path != "" && !strings.HasPrefix(u.Path, "/")) {
		return url.URL{}, errInvalidDestination
	}

	host := strings.ToLower(u.Hostname())
	if ip, err := netip.ParseAddr(host); err == nil && ip.Zone() == "" {
		host = ip.String()
	} else if strings.HasPrefix(u.Host, "[") || !validDNSName(host) {
		return url.URL{}, errInvalidDestination
	}

	port := u.Port()
	if port == "" {
		if strings.HasSuffix(u.Host, ":") {
			return url.URL{}, errInvalidDestination
		}
		port = "443"
		if u.Scheme == "http" {
			port = "80"
		}
	}
	number, err := strconv.ParseUint(port, 10, 16)
	if err != nil || number == 0 {
		return url.URL{}, errInvalidDestination
	}
	return url.URL{
		Scheme: u.Scheme,
		Host:   net.JoinHostPort(host, strconv.FormatUint(number, 10)),
		Path:   strings.TrimSuffix(u.Path, "/"),
	}, nil
}

func validDNSName(host string) bool {
	for _, label := range strings.Split(strings.TrimSuffix(host, "."), ".") {
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, char := range label {
			if !(char >= 'a' && char <= 'z' || char >= '0' && char <= '9' || char == '-') {
				return false
			}
		}
	}
	return true
}

// Limit paths to unreserved segments to avoid server-specific decoding and routing.
func safeModelPath(path string) bool {
	if strings.Contains(path, "//") {
		return false
	}
	for _, segment := range strings.Split(path, "/") {
		if segment == "." || segment == ".." {
			return false
		}
		for _, char := range segment {
			if !(char >= 'a' && char <= 'z' || char >= 'A' && char <= 'Z' ||
				char >= '0' && char <= '9' || strings.ContainsRune("-._~", char)) {
				return false
			}
		}
	}
	return true
}

var modelTransport = &http.Transport{
	DialContext:           (&net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
	ForceAttemptHTTP2:     true,
	IdleConnTimeout:       90 * time.Second,
	TLSHandshakeTimeout:   10 * time.Second,
	ExpectContinueTimeout: time.Second,
}

func scopedModelClient(base url.URL, key string) *http.Client {
	transport := modelTransport.Clone()
	transport.Proxy = nil
	return &http.Client{
		Transport: transport,
		Timeout:   240 * time.Second,
		CheckRedirect: func(request *http.Request, via []*http.Request) error {
			location := request.Response.Header.Get("Location")
			reference, err := url.Parse(location)
			if err != nil || !safeModelPath(reference.EscapedPath()) {
				return errUnsafeRedirect
			}

			target := *request.URL
			target.User = nil
			target.RawQuery, target.Fragment, target.RawFragment = "", "", ""
			target.ForceQuery = false
			destination, err := canonicalDestination(&target)
			if err != nil {
				return errUnsafeRedirect
			}
			if destination.Scheme != base.Scheme || destination.Host != base.Host ||
				(destination.Path != base.Path && !strings.HasPrefix(destination.Path, base.Path+"/")) {
				proposed := destination.String()
				if strings.Contains(proposed, key) {
					proposed = ""
				}
				return &redirectDestinationError{target: proposed}
			}

			status := request.Response.StatusCode
			if len(via) >= 10 || strings.ContainsAny(location, "?#") || reference.User != nil ||
				strings.Contains(destination.String(), key) ||
				(status != http.StatusTemporaryRedirect && status != http.StatusPermanentRedirect) ||
				request.Method != http.MethodPost || request.Body == nil || request.GetBody == nil ||
				request.ContentLength != via[0].ContentLength {
				return errUnsafeRedirect
			}
			request.URL.Scheme, request.URL.Host = base.Scheme, base.Host
			request.Header.Set("Authorization", via[0].Header.Get("Authorization"))
			request.Header.Del("Referer")
			return nil
		},
	}
}
