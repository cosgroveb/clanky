package mobile

import (
	"errors"
	"testing"
)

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
