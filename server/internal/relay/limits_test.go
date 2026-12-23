package relay

import (
	"fmt"
	"net/http/httptest"
	"testing"

	"github.com/JesusPaz/afk/server/internal/store"
)

// exhaust spends one full request budget and reports whether other can still get in.
func exhaust(s *Server, header string, from func(i int) (remote, value string), otherRemote, otherValue string) bool {
	ask := func(remote, value string) bool {
		r := httptest.NewRequest("GET", "/v2/connect", nil)
		r.RemoteAddr = remote
		if value != "" {
			r.Header.Set(header, value)
		}
		return s.allowed(r)
	}
	for i := range 30 {
		ask(from(i))
	}
	return ask(otherRemote, otherValue)
}

func TestLimiterCannotBeBypassedByRotatingIPv6(t *testing.T) {
	rotate := func(i int) (string, string) { return fmt.Sprintf("[2001:db8:0:1::%x]:1", i+1), "" }
	if exhaust(New(nil), "", rotate, "[2001:db8:0:1:ffff::1]:1", "") {
		t.Fatal("one IPv6 /64 gets a fresh budget per address")
	}
	if !exhaust(New(nil), "", rotate, "[2001:db8:0:2::1]:1", "") {
		t.Fatal("another IPv6 network was locked out")
	}
}

func TestLimiterIgnoresForwardedHeadersUnlessConfigured(t *testing.T) {
	for _, header := range []string{"X-Forwarded-For", "X-Real-IP", "CF-Connecting-IP"} {
		spoof := func(i int) (string, string) { return "192.0.2.1:1", fmt.Sprintf("198.51.100.%d", i) }
		if exhaust(New(nil), header, spoof, "192.0.2.1:1", "203.0.113.9") {
			t.Errorf("%s bypasses the request budget", header)
		}
	}
}

func TestLimiterSeparatesCallersBehindTrustedProxy(t *testing.T) {
	const header, proxy = "CF-Connecting-IP", "10.0.0.1:1"
	trusted := func() *Server { s := New(nil); s.ClientIPHeader = header; return s }
	attacker := func(int) (string, string) { return proxy, "198.51.100.7" }
	if !exhaust(trusted(), header, attacker, proxy, "203.0.113.9") {
		t.Fatal("one caller locked out everyone behind the proxy")
	}
	if exhaust(trusted(), header, attacker, proxy, "198.51.100.7") {
		t.Fatal("caller exceeded its budget")
	}
	// Anything but one address shares the proxy's bucket instead of minting new ones.
	garbage := func(i int) (string, string) { return proxy, fmt.Sprintf("198.51.100.%d, 198.51.100.7", i) }
	if exhaust(trusted(), header, garbage, proxy, "") {
		t.Fatal("malformed header bypasses the request budget")
	}
}

func TestClosedRegistrationStopsStrangersTakingHostSlots(t *testing.T) {
	l := newAttackLab(t)
	mac := l.host()
	register := func(id, token string) int {
		return l.status("POST", "/v2/hosts", "", `{"id":"`+id+`","token":"`+token+`","name":"Mac"}`)
	}
	stranger := attacker{id: store.RandomToken(27), token: store.RandomToken(32)}
	l.app.RegistrationClosed = true
	if got := register(stranger.id, stranger.token); got != 401 {
		t.Fatalf("stranger registered: %d", got)
	}
	if got := l.status("GET", "/v2/control", stranger.token, ""); got != 401 {
		t.Fatalf("stranger holds a host slot: %d", got)
	}
	if got := register(mac.id, stranger.token); got != 401 {
		t.Fatalf("known ID with another token: %d", got)
	}
	if got := register(stranger.id, mac.token); got != 401 {
		t.Fatalf("known token with another ID: %d", got)
	}
	if got := register(mac.id, mac.token); got != 200 {
		t.Fatalf("registered Mac cannot reconnect: %d", got)
	}
	phone := `{"id":"` + store.RandomToken(27) + `","token":"` + store.RandomToken(32) + `","code":"` + mac.code + `","name":"phone"}`
	if got := l.status("POST", "/v2/clients", "", phone); got != 200 {
		t.Fatalf("phone pairing must keep working: %d", got)
	}
}
