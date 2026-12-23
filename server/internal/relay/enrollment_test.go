package relay

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/JesusPaz/afk/server/internal/store"
)

func (l *attackLab) register(code string) (attacker, int) {
	a := attacker{id: store.RandomToken(27), token: store.RandomToken(32), code: code}
	return a, l.status("POST", "/v2/clients", "", `{"id":"`+a.id+`","token":"`+a.token+`","code":"`+code+`","name":"x"}`)
}

func (l *attackLab) enroll(host attacker, open bool, clients ...string) string {
	l.t.Helper()
	body, _ := json.Marshal(map[string]any{"clients": append([]string{}, clients...), "open": open})
	r, _ := http.NewRequestWithContext(l.ctx, "PUT", l.url+"/v2/enrollment", strings.NewReader(string(body)))
	r.Header.Set("Authorization", "Bearer "+host.token)
	resp, err := http.DefaultClient.Do(r)
	if err != nil {
		l.t.Fatal(err)
	}
	defer resp.Body.Close()
	var h store.Host
	if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&h) != nil || h.ID != host.id {
		l.t.Fatalf("enrollment: %d %+v", resp.StatusCode, h)
	}
	return h.Code
}

func TestRevokedPhoneCannotReturnWithTheOldCode(t *testing.T) {
	l := newAttackLab(t)
	mac := l.host()
	revoked, good := l.phone(mac), l.phone(mac)
	control := l.dial("/v2/control", mac.token)
	l.offer(control, "ready")
	// It filled the host's tunnels with fresh identities before the Mac revoked it.
	for range 7 {
		ws := l.dial("/v2/connect", l.phone(mac).token)
		l.offer(control, "open")
		defer ws.CloseNow()
	}
	l.enroll(mac, false, good.id)
	if got := l.status("GET", "/v2/connect", revoked.token, ""); got != 401 {
		t.Fatalf("a phone the Mac does not name still connects: %d", got)
	}
	if _, got := l.register(mac.code); got != 401 {
		t.Fatalf("registered while the Mac waits for nobody: %d", got)
	}
	fresh := l.enroll(mac, true, good.id)
	if fresh == mac.code {
		t.Fatal("a new invitation reuses the old code")
	}
	if _, got := l.register(mac.code); got != 401 {
		t.Fatalf("the old code works during a new invitation: %d", got)
	}
	added, got := l.register(fresh)
	if got != 200 {
		t.Fatalf("the invited phone was refused: %d", got)
	}
	l.enroll(mac, false, good.id, added.id)
	for _, phone := range []attacker{good, added} {
		l.dial("/v2/connect", phone.token)
		if offer := l.offer(control, "open"); offer.ClientID != phone.id {
			t.Fatalf("offer for %s", offer.ClientID)
		}
	}
	if _, err := l.app.Store.DB.Exec(l.ctx, `UPDATE hosts SET enrollment_until=now()-interval '1 second' WHERE id=$1`, mac.id); err != nil {
		t.Fatal(err)
	}
	if _, got := l.register(fresh); got != 401 {
		t.Fatalf("registered after the invitation expired: %d", got)
	}
}

func TestEnrollmentIsOnlyForItsOwnHost(t *testing.T) {
	l := newAttackLab(t)
	victim, mallory := l.host(), l.host()
	phone := l.phone(victim)
	l.enroll(mallory, false)
	if got := l.status("PUT", "/v2/enrollment", phone.token, `{"clients":[],"open":true}`); got != 403 {
		t.Fatalf("a phone manages enrollment: %d", got)
	}
	for _, body := range []string{`{"open":false}`, `{"clients":null,"open":false}`, `{"clients":["` + strings.Repeat(`a","`, 64) + `a"],"open":false}`} {
		if got := l.status("PUT", "/v2/enrollment", victim.token, body); got != 400 {
			t.Fatalf("%.40s: %d", body, got)
		}
	}
	if _, err := l.app.Store.Authenticate(l.ctx, phone.token); err != nil {
		t.Fatal("the phone lost access to its Mac")
	}
	// A Mac from before this never manages enrollment and keeps pairing.
	if _, got := l.register(victim.code); got != 200 {
		t.Fatalf("older Mac cannot pair: %d", got)
	}
}

func TestClosingEnrollmentWinsAgainstRegistrations(t *testing.T) {
	l := newAttackLab(t)
	mac := l.host()
	for range 10 {
		code := l.enroll(mac, true)
		var wg sync.WaitGroup
		for range 6 {
			wg.Go(func() { l.register(code) })
		}
		l.enroll(mac, false)
		wg.Wait()
		if clients, err := l.app.Store.Clients(l.ctx, mac.id); err != nil || len(clients) != 0 {
			t.Fatalf("a phone survived closing: %d %v", len(clients), err)
		}
	}
}

func TestRemovedHostLosesItsControlConnection(t *testing.T) {
	l := newAttackLab(t)
	l.app.Tunnels.controlCheck = 50 * time.Millisecond
	mac := l.host()
	control := l.dial("/v2/control", mac.token)
	l.offer(control, "ready")
	if _, err := l.app.Store.DB.Exec(l.ctx, "DELETE FROM hosts WHERE id=$1", mac.id); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(l.ctx, 5*time.Second)
	defer cancel()
	if _, _, err := control.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatalf("still connected: %v", err)
	}
}

func TestNULIsABadRequest(t *testing.T) {
	l := newAttackLab(t)
	mac := l.host()
	body := fmt.Sprintf(`{"id":"%s","token":"%s","code":"%s","name":"a\u0000b"}`, store.RandomToken(27), store.RandomToken(32), mac.code)
	if got := l.status("POST", "/v2/clients", "", body); got != 400 {
		t.Fatalf("NUL in a name: %d", got)
	}
	if got := l.status("DELETE", "/v2/clients/%00", mac.token, ""); got != 400 {
		t.Fatalf("NUL in an ID: %d", got)
	}
}
