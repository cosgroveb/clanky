package mobile

import (
	"errors"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
)

var errInvalidDestination = errors.New("enter an HTTP or HTTPS API base URL with a host and an unambiguous path")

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
