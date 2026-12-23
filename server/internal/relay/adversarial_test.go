package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/JesusPaz/afk/server/internal/store"
	"github.com/JesusPaz/afk/server/migrations"
	"github.com/coder/websocket"
	"github.com/jackc/pgx/v5/pgxpool"
)

// attackLab is a disposable relay with helpers for hostile hosts and phones.
type attackLab struct {
	t   *testing.T
	ctx context.Context
	app *Server
	url string
}

type attacker struct{ id, code, token string }

// withoutBudget serves tests that make many requests at once; the budget has its own tests.
func withoutBudget(app *Server) http.Handler {
	handler := app.Handler()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		app.mu.Lock()
		clear(app.attempts)
		app.mu.Unlock()
		handler.ServeHTTP(w, r)
	})
}

func newAttackLab(t *testing.T) *attackLab {
	t.Helper()
	database := os.Getenv("AFK_TEST_DATABASE_URL")
	if database == "" {
		t.Skip("requires PostgreSQL")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	t.Cleanup(cancel)
	db, err := pgxpool.New(ctx, database)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	if err = migrations.Apply(ctx, db); err != nil {
		t.Fatal(err)
	}
	app := New(&store.Store{DB: db})
	srv := httptest.NewServer(withoutBudget(app))
	t.Cleanup(srv.Close)
	t.Cleanup(app.Tunnels.Close)
	return &attackLab{t: t, ctx: ctx, app: app, url: srv.URL}
}

func (l *attackLab) host() attacker {
	l.t.Helper()
	a := attacker{id: store.RandomToken(27), token: store.RandomToken(32)}
	h, err := l.app.Store.Register(l.ctx, a.id, "adversarial test", a.token)
	if err != nil {
		l.t.Fatal(err)
	}
	a.code = h.Code
	l.t.Cleanup(func() {
		_, _ = l.app.Store.DB.Exec(context.Background(), "DELETE FROM hosts WHERE id=$1", a.id)
	})
	return a
}

func (l *attackLab) phone(host attacker) attacker {
	l.t.Helper()
	a := attacker{id: store.RandomToken(27), token: store.RandomToken(32), code: host.code}
	if _, err := l.app.Store.RegisterClient(l.ctx, a.id, a.token, host.code, "phone"); err != nil {
		l.t.Fatal(err)
	}
	return a
}

func (l *attackLab) dial(path, token string) *websocket.Conn {
	l.t.Helper()
	ws, _, err := websocket.Dial(l.ctx, "ws"+strings.TrimPrefix(l.url, "http")+path,
		&websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + token}}})
	if err != nil {
		l.t.Fatal(err)
	}
	l.t.Cleanup(func() { ws.CloseNow() })
	return ws
}

func (l *attackLab) status(method, path, token, body string) int {
	l.t.Helper()
	r, err := http.NewRequestWithContext(l.ctx, method, l.url+path, strings.NewReader(body))
	if err != nil {
		l.t.Fatal(err)
	}
	if token != "" {
		r.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(r)
	if err != nil {
		l.t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func (l *attackLab) offer(control *websocket.Conn, kind string) tunnelOffer {
	l.t.Helper()
	ctx, cancel := context.WithTimeout(l.ctx, 5*time.Second)
	defer cancel()
	_, b, err := control.Read(ctx)
	var offer tunnelOffer
	if err != nil || json.Unmarshal(b, &offer) != nil || offer.Type != kind {
		l.t.Fatalf("expected %s offer, got %q: %v", kind, b, err)
	}
	return offer
}

func (l *attackLab) echo(from, to *websocket.Conn) {
	l.t.Helper()
	ctx, cancel := context.WithTimeout(l.ctx, 5*time.Second)
	defer cancel()
	if err := from.Write(ctx, websocket.MessageBinary, []byte("opaque")); err != nil {
		l.t.Fatal(err)
	}
	if _, b, err := to.Read(ctx); err != nil || !bytes.Equal(b, []byte("opaque")) {
		l.t.Fatalf("tunnel broken: %q %v", b, err)
	}
}

func TestOtherTenantCannotTouchTunnel(t *testing.T) {
	l := newAttackLab(t)
	victim, mallory := l.host(), l.host()
	phone, malloryPhone := l.phone(victim), l.phone(mallory)
	control := l.dial("/v2/control", victim.token)
	l.offer(control, "ready")
	client := l.dial("/v2/connect", phone.token)
	offer := l.offer(control, "open")

	for name, got := range map[string]int{
		"other host accepts":           l.status("GET", "/v2/accept/"+offer.ID, mallory.token, ""),
		"unknown channel":              l.status("GET", "/v2/accept/"+strings.Repeat("0", 32), mallory.token, ""),
		"already-known ID as own host": l.status("GET", "/v2/accept/"+victim.id, victim.token, ""),
	} {
		if got != 404 {
			t.Errorf("%s: got %d", name, got)
		}
	}
	for name, got := range map[string]int{
		"phone accepts":         l.status("GET", "/v2/accept/"+offer.ID, phone.token, ""),
		"phone opens control":   l.status("GET", "/v2/control", phone.token, ""),
		"host opens connect":    l.status("GET", "/v2/connect", victim.token, ""),
		"phone revokes sibling": l.status("DELETE", "/v2/clients/"+phone.id, malloryPhone.token, ""),
		"phone revokes itself":  l.status("DELETE", "/v2/clients/"+phone.id, phone.token, ""),
	} {
		if got != 403 {
			t.Errorf("%s: got %d", name, got)
		}
	}
	remote := l.dial("/v2/accept/"+offer.ID, victim.token)
	l.echo(client, remote)
	if got := l.status("GET", "/v2/accept/"+offer.ID, victim.token, ""); got != 404 {
		t.Errorf("claimed channel accepted twice: %d", got)
	}
	// Another tenant's revocation is scoped to its own rows and leaves the tunnel up.
	l.status("DELETE", "/v2/clients/"+phone.id, mallory.token, "")
	if _, err := l.app.Store.Authenticate(l.ctx, phone.token); err != nil {
		t.Fatal("cross-tenant revocation:", err)
	}
	// Its control generation must not cancel tunnels of other hosts either.
	l.offer(l.dial("/v2/control", mallory.token), "ready")
	l.echo(remote, client)
	// Taking over a phone or host ID needs its token.
	for name, body := range map[string]string{
		"/v2/clients": `{"id":"` + phone.id + `","token":"` + store.RandomToken(32) + `","code":"` + victim.code + `","name":"x"}`,
		"/v2/hosts":   `{"id":"` + victim.id + `","token":"` + store.RandomToken(32) + `","name":"x"}`,
	} {
		if got := l.status("POST", name, "", body); got != 401 {
			t.Errorf("identity takeover on %s: %d", name, got)
		}
	}
}

func TestRevokeOverHTTPCutsLiveTunnelAndRaces(t *testing.T) {
	l := newAttackLab(t)
	host := l.host()
	control := l.dial("/v2/control", host.token)
	l.offer(control, "ready")
	phone := l.phone(host)
	client := l.dial("/v2/connect", phone.token)
	remote := l.dial("/v2/accept/"+l.offer(control, "open").ID, host.token)
	l.echo(client, remote)
	if got := l.status("DELETE", "/v2/clients/"+phone.id, host.token, ""); got != 204 {
		t.Fatal(got)
	}
	for _, ws := range []*websocket.Conn{client, remote} {
		ctx, cancel := context.WithTimeout(l.ctx, 3*time.Second)
		if _, _, err := ws.Read(ctx); err == nil || ctx.Err() != nil {
			t.Error("revoked tunnel stayed open")
		}
		cancel()
	}
	if got := l.status("GET", "/v2/connect", phone.token, ""); got != 401 {
		t.Fatal("revoked phone reconnected:", got)
	}
	// Connections racing a revocation must never outlive it.
	go func() {
		for {
			if _, _, err := control.Read(l.ctx); err != nil {
				return
			}
		}
	}()
	for range 20 {
		phone := l.phone(host)
		var wg sync.WaitGroup
		for range 3 {
			wg.Go(func() {
				ws, _, err := websocket.Dial(l.ctx, "ws"+strings.TrimPrefix(l.url, "http")+"/v2/connect",
					&websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + phone.token}}})
				if err != nil {
					return
				}
				defer ws.CloseNow()
				ctx, cancel := context.WithTimeout(l.ctx, 3*time.Second)
				defer cancel()
				_, _, _ = ws.Read(ctx)
				if ctx.Err() != nil {
					t.Error("connection survived a concurrent revocation")
				}
			})
		}
		if err := l.app.Store.Revoke(l.ctx, host.id, phone.id); err != nil {
			t.Error(err)
		}
		l.app.Tunnels.Revoke(host.id, phone.id)
		wg.Wait()
	}
}

func TestHostileRequestsFailClosed(t *testing.T) {
	l := newAttackLab(t)
	id, token := store.RandomToken(27), store.RandomToken(32)
	valid := `{"id":"` + id + `","token":"` + token + `","name":"x"}`
	for name, c := range map[string]struct {
		method, path, token, body string
		want                      int
	}{
		"legacy disabled":        {"POST", "/v1/pair", "", `{}`, 426},
		"legacy encoded":         {"POST", "/%761/pair", "", `{}`, 426},
		"legacy encoded slash":   {"POST", "/v1%2Fpair", "", `{}`, 426},
		"oversized body":         {"POST", "/v2/hosts", "", `{"id":"` + strings.Repeat("a", 9000) + `"}`, 400},
		"trailing document":      {"POST", "/v2/hosts", "", valid + valid, 400},
		"unknown field":          {"POST", "/v2/hosts", "", `{"role":"host"}`, 400},
		"wrong types":            {"POST", "/v2/clients", "", `{"id":[1],"token":{}}`, 400},
		"nesting":                {"POST", "/v2/clients", "", strings.Repeat("[", 8000), 400},
		"SQL in code":            {"POST", "/v2/clients", "", `{"id":"` + id + `","token":"` + token + `","code":"' OR 1=1--","name":"x"}`, 401},
		"SQL in token":           {"GET", "/v2/connect", "' OR '1'='1", "", 401},
		"empty token":            {"GET", "/v2/connect", " ", "", 401},
		"oversized token":        {"GET", "/v2/connect", strings.Repeat("a", 4000), "", 401},
		"unauthenticated revoke": {"DELETE", "/v2/clients/" + id, "", "", 401},
	} {
		if got := l.status(c.method, c.path, c.token, c.body); got != c.want {
			t.Errorf("%s: got %d, want %d", name, got, c.want)
		}
	}
	for _, path := range []string{"/v2/control", "/v2/connect", "/v2/accept/x"} {
		r, _ := http.NewRequestWithContext(l.ctx, "GET", l.url+path, nil)
		r.Header.Set("Origin", "null")
		resp, err := http.DefaultClient.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != 403 {
			t.Errorf("browser origin on %s: %d", path, resp.StatusCode)
		}
	}
}

func TestConnectionChurnReleasesResources(t *testing.T) {
	l := newAttackLab(t)
	host := l.host()
	phones := []attacker{l.phone(host), l.phone(host), l.phone(host), l.phone(host)}
	control := l.dial("/v2/control", host.token)
	l.offer(control, "ready")
	before := runtime.NumGoroutine()
	for i := range 40 {
		client := l.dial("/v2/connect", phones[i%len(phones)].token)
		remote := l.dial("/v2/accept/"+l.offer(control, "open").ID, host.token)
		l.echo(client, remote)
		if i%2 == 0 {
			_ = client.Write(l.ctx, websocket.MessageBinary, make([]byte, tunnelFrameLimit+1))
		} else {
			remote.CloseNow()
		}
		for _, ws := range []*websocket.Conn{client, remote} {
			ctx, cancel := context.WithTimeout(l.ctx, 5*time.Second)
			if _, _, err := ws.Read(ctx); err == nil || ctx.Err() != nil {
				t.Fatal("peer of a broken tunnel stayed open")
			}
			cancel()
			ws.CloseNow()
		}
	}
	http.DefaultClient.CloseIdleConnections()
	deadline := time.Now().Add(5 * time.Second)
	for {
		l.app.Tunnels.mu.Lock()
		pending := len(l.app.Tunnels.pending)
		l.app.Tunnels.mu.Unlock()
		now := runtime.NumGoroutine()
		if pending == 0 && now <= before+8 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("leak: %d tunnels, goroutines %d -> %d", pending, before, now)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func FuzzDecode(f *testing.F) {
	f.Add([]byte(`{"id":"a","token":"b","code":"c","name":"d"}`))
	f.Add([]byte(`{} {}`))
	f.Add([]byte("[[[[\x00\xff"))
	f.Fuzz(func(t *testing.T, body []byte) {
		var v struct {
			ID string `json:"id"`
		}
		w := httptest.NewRecorder()
		ok := decode(w, httptest.NewRequest("POST", "/", bytes.NewReader(body)), &v)
		if ok && (len(body) > 8192 || !json.Valid(body)) {
			t.Fatal("accepted an oversized or malformed body")
		}
		if !ok && w.Code != 400 {
			t.Fatalf("rejected with %d", w.Code)
		}
	})
}
