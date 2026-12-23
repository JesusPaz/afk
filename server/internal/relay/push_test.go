package relay

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"log/slog"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/JesusPaz/afk/server/internal/store"
	"github.com/JesusPaz/afk/server/migrations"
	"github.com/jackc/pgx/v5/pgxpool"
)

type apnsRequest struct {
	path, body string
	header     http.Header
	proto      int
}

// fakeAPNs answers like Apple and points the sender at itself.
type fakeAPNs struct {
	mu       sync.Mutex
	requests []apnsRequest
	status   int
	reason   string
	push     *Push
	hold     chan struct{} // while set, Apple does not answer
}

func (f *fakeAPNs) answer(status int, reason string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.status, f.reason, f.requests = status, reason, nil
}
func (f *fakeAPNs) received() []apnsRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]apnsRequest(nil), f.requests...)
}
func writeKey(t *testing.T, curve elliptic.Curve) string {
	t.Helper()
	key, err := ecdsa.GenerateKey(curve, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	path := filepath.Join(t.TempDir(), "AuthKey.p8")
	if err := os.WriteFile(path, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}
func newFakeAPNs(t *testing.T) *fakeAPNs {
	t.Helper()
	f := &fakeAPNs{status: 200}
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		f.requests = append(f.requests, apnsRequest{r.URL.Path, string(body), r.Header, r.ProtoMajor})
		hold := f.hold
		f.mu.Unlock()
		if hold != nil {
			<-hold
		}
		f.mu.Lock()
		defer f.mu.Unlock()
		w.WriteHeader(f.status)
		if f.reason != "" {
			_ = json.NewEncoder(w).Encode(map[string]string{"reason": f.reason})
		}
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	t.Cleanup(server.Close)
	push, err := NewPush(writeKey(t, elliptic.P256()), "KEY1234567", "TEAM123456", "")
	if err != nil {
		t.Fatal(err)
	}
	push.http.Transport = server.Client().Transport
	push.production, push.sandbox = server.URL, server.URL+"/sandbox"
	f.push = push
	return f
}

func TestPushConfiguration(t *testing.T) {
	if p, err := NewPush("", "", "", ""); p != nil || err != nil {
		t.Fatal("push must be off without configuration")
	}
	key := writeKey(t, elliptic.P256())
	for name, c := range map[string][4]string{
		"no key":        {"", "KEY1234567", "TEAM123456", ""},
		"no key ID":     {key, "", "TEAM123456", ""},
		"no team":       {key, "KEY1234567", "", ""},
		"missing file":  {key + ".missing", "KEY1234567", "TEAM123456", ""},
		"wrong curve":   {writeKey(t, elliptic.P384()), "KEY1234567", "TEAM123456", ""},
		"header inject": {key, "KEY1234567", "TEAM123456", "a\r\nb"},
	} {
		if p, err := NewPush(c[0], c[1], c[2], c[3]); p != nil || err == nil || strings.Contains(err.Error(), key) {
			t.Errorf("%s: %v", name, err)
		}
	}
	p, err := NewPush(key, "KEY1234567", "TEAM123456", "")
	if err != nil || p.production != "https://api.push.apple.com" || p.sandbox != "https://api.sandbox.push.apple.com" {
		t.Fatal("only Apple's hosts may be used")
	}
}

func TestPushRequestToApple(t *testing.T) {
	f := newFakeAPNs(t)
	token := strings.Repeat("ab", 32)
	for range 2 {
		if err := f.push.send(context.Background(), store.PushToken{Token: token}, true); err != nil {
			t.Fatal(err)
		}
	}
	got := f.received()
	if len(got) != 2 || got[0].path != "/3/device/"+token || got[0].proto != 2 {
		t.Fatalf("wrong request: %d", len(got))
	}
	if got[0].body != `{"aps":{"alert":{"loc-key":"PUSH_BOT_NEEDS_YOU"},"sound":"default"}}` {
		t.Fatalf("payload must stay generic: %s", got[0].body)
	}
	for name, value := range map[string]string{"apns-topic": "com.jesuspaz.afk.ios", "apns-push-type": "alert", "apns-collapse-id": "afk"} {
		if got[0].header.Get(name) != value {
			t.Errorf("%s: %q", name, got[0].header.Get(name))
		}
	}
	if got[0].header.Get("Authorization") != got[1].header.Get("Authorization") {
		t.Error("Apple rejects a provider token renewed too often")
	}
	parts := strings.Split(strings.TrimPrefix(got[0].header.Get("Authorization"), "bearer "), ".")
	signature, _ := base64.RawURLEncoding.DecodeString(parts[2])
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if len(signature) != 64 || !ecdsa.Verify(&f.push.key.PublicKey, digest[:], new(big.Int).SetBytes(signature[:32]), new(big.Int).SetBytes(signature[32:])) {
		t.Fatal("invalid ES256 signature")
	}
	header, _ := base64.RawURLEncoding.DecodeString(parts[0])
	claims, _ := base64.RawURLEncoding.DecodeString(parts[1])
	if string(header) != `{"alg":"ES256","kid":"KEY1234567"}` || !strings.Contains(string(claims), `"iss":"TEAM123456"`) {
		t.Fatalf("%s %s", header, claims)
	}
	f.answer(403, "ExpiredProviderToken")
	if f.push.send(context.Background(), store.PushToken{Token: token}, false) == nil || f.push.jwt != "" {
		t.Fatal("an expired provider token must be renewed")
	}
	if strings.Contains(f.received()[0].body, "sound") {
		t.Fatal("sound was off")
	}
}

func TestPushBudgetIsPerHost(t *testing.T) {
	p := &Push{sent: map[string]bucket{}}
	for range pushesPerHour {
		if !p.allowed("a") {
			t.Fatal("budget too small")
		}
	}
	if p.allowed("a") || !p.allowed("b") {
		t.Fatal("one host must not use another's budget")
	}
	p.sent["a"] = bucket{start: time.Now().Add(-61 * time.Minute), count: 1000}
	if !p.allowed("a") {
		t.Fatal("budget must recover")
	}
}

func TestPushEndpoints(t *testing.T) {
	url := os.Getenv("AFK_TEST_DATABASE_URL")
	if url == "" {
		t.Skip("requires PostgreSQL")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	db, err := pgxpool.New(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for range 2 { // Every start applies them again.
		if err := migrations.Apply(ctx, db); err != nil {
			t.Fatal(err)
		}
	}
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, nil)))
	defer slog.SetDefault(previous)

	st, f := &store.Store{DB: db}, newFakeAPNs(t)
	app := New(st)
	call := func(method, path, token, body string) int {
		t.Helper()
		app.attempts = map[string]bucket{}
		r := httptest.NewRequestWithContext(ctx, method, path, strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		app.Handler().ServeHTTP(w, r)
		return w.Code
	}
	type device struct{ id, token string }
	newHost := func() (device, []device) {
		h := device{store.RandomToken(27), store.RandomToken(32)}
		host, err := st.Register(ctx, h.id, "push test", h.token)
		if err != nil {
			t.Fatal(err)
		}
		var phones []device
		for range 2 {
			p := device{store.RandomToken(27), store.RandomToken(32)}
			if _, err := st.RegisterClient(ctx, p.id, p.token, host.Code, "phone"); err != nil {
				t.Fatal(err)
			}
			phones = append(phones, p)
		}
		return h, phones
	}
	mac, phones := newHost()
	otherMac, otherPhones := newHost()
	defer db.Exec(context.Background(), "DELETE FROM hosts WHERE id=ANY($1)", []string{mac.id, otherMac.id})
	tokenA, tokenB := strings.Repeat("a1", 32), strings.Repeat("b2", 32)
	register := func(token string) string { return `{"token":"` + token + `","sandbox":false}` }
	all, _ := json.Marshal(map[string]any{"clients": []string{phones[0].id, phones[1].id, otherPhones[0].id, "unknown"}, "sound": true})

	if call("PUT", "/v2/push/token", phones[0].token, register(tokenA)) != 404 || call("POST", "/v2/push", mac.token, string(all)) != 404 {
		t.Fatal("push must not exist without configuration")
	}
	app.Push = f.push
	for name, bad := range map[string]string{"short": register("ab"), "upper": register(strings.Repeat("AB", 32)), "path": register(strings.Repeat("a", 60) + "/../"), "long": register(strings.Repeat("a", 202)), "extra field": `{"token":"` + tokenA + `","clientID":"x"}`} {
		if code := call("PUT", "/v2/push/token", phones[0].token, bad); code != 400 {
			t.Errorf("%s: %d", name, code)
		}
	}
	if call("PUT", "/v2/push/token", mac.token, register(tokenA)) != 403 || call("PUT", "/v2/push/token", "unknown", register(tokenA)) != 401 {
		t.Fatal("only a phone registers a token")
	}
	for i, token := range []string{tokenA, tokenB} {
		if code := call("PUT", "/v2/push/token", phones[i].token, register(token)); code != 204 {
			t.Fatal(code)
		}
	}
	if call("PUT", "/v2/push/token", otherPhones[0].token, `{"token":"`+strings.Repeat("c3", 32)+`","sandbox":true}`) != 204 {
		t.Fatal("other phone")
	}
	if call("POST", "/v2/push", phones[0].token, string(all)) != 403 {
		t.Fatal("a phone must not push")
	}
	if call("POST", "/v2/push", mac.token, `{"clients":[]}`) != 400 {
		t.Fatal("empty push accepted")
	}
	if code := call("POST", "/v2/push", mac.token, string(all)); code != 204 {
		t.Fatal(code)
	}
	if got := f.received(); len(got) != 2 || strings.Contains(got[0].path+got[1].path, "c3c3") {
		t.Fatalf("a host reaches only its own phones: %d", len(got))
	}
	// The Mac names the phones it trusts.
	f.answer(200, "")
	if call("POST", "/v2/push", mac.token, `{"clients":["`+phones[1].id+`"]}`) != 204 || len(f.received()) != 1 || !strings.HasSuffix(f.received()[0].path, tokenB) {
		t.Fatal("wrong phone")
	}
	f.answer(200, "")
	if call("POST", "/v2/push", otherMac.token, `{"clients":["`+otherPhones[0].id+`"]}`) != 204 || !strings.HasPrefix(f.received()[0].path, "/sandbox/") {
		t.Fatal("development phones use Apple's sandbox")
	}
	f.answer(500, "InternalServerError")
	if call("POST", "/v2/push", mac.token, string(all)) != 503 {
		t.Fatal("the Mac must know it failed")
	}
	f.answer(410, "Unregistered")
	if call("POST", "/v2/push", mac.token, `{"clients":["`+phones[1].id+`"]}`) != 204 {
		t.Fatal("a removed app is not a failure")
	}
	f.answer(200, "")
	if call("POST", "/v2/push", mac.token, `{"clients":["`+phones[1].id+`"]}`) != 204 || len(f.received()) != 0 {
		t.Fatal("a dead token must be dropped")
	}
	// Revocation deletes the token and refuses a new one.
	if call("DELETE", "/v2/clients/"+phones[0].id, otherMac.token, "") != 204 {
		t.Fatal("foreign revocation")
	}
	stored := func(id string) (count int) {
		db.QueryRow(ctx, "SELECT count(*) FROM push_tokens WHERE client_id=$1", id).Scan(&count)
		return
	}
	if stored(phones[0].id) != 1 {
		t.Fatal("another host removed the token")
	}
	if call("DELETE", "/v2/clients/"+phones[0].id, mac.token, "") != 204 || stored(phones[0].id) != 0 {
		t.Fatal("revocation must delete the token")
	}
	if call("PUT", "/v2/push/token", phones[0].token, register(tokenA)) != 401 || st.SetPushToken(ctx, phones[0].id, tokenA, false) != store.ErrUnauthorized {
		t.Fatal("a revoked phone registered again")
	}
	if call("DELETE", "/v2/push/token", otherPhones[0].token, "") != 204 || stored(otherPhones[0].id) != 0 {
		t.Fatal("a phone can remove its own token")
	}
	// Pairing the same phone again moves its token, even across hosts.
	if call("PUT", "/v2/push/token", otherPhones[1].token, register(tokenA)) != 204 || call("PUT", "/v2/push/token", phones[1].token, register(tokenA)) != 204 {
		t.Fatal("token did not move")
	}
	if stored(otherPhones[1].id) != 0 || stored(phones[1].id) != 1 {
		t.Fatal("a token belongs to one client")
	}
	// While Apple does not answer, revocation and everything else go on, and a revoked phone gets nothing more.
	f.answer(200, "")
	hold, sent := make(chan struct{}), make(chan int)
	f.mu.Lock()
	f.hold = hold
	f.mu.Unlock()
	one := `{"clients":["` + phones[1].id + `"]}`
	go func() {
		r := httptest.NewRequestWithContext(ctx, "POST", "/v2/push", strings.NewReader(one))
		r.Header.Set("Authorization", "Bearer "+mac.token)
		w := httptest.NewRecorder()
		app.Handler().ServeHTTP(w, r)
		sent <- w.Code
	}()
	for len(f.received()) == 0 && ctx.Err() == nil {
		time.Sleep(5 * time.Millisecond)
	}
	started := time.Now()
	if st.Revoke(ctx, mac.id, phones[1].id) != nil || time.Since(started) > 2*time.Second {
		t.Fatal("a slow push must not hold the database")
	}
	close(hold)
	if code := <-sent; code != 204 {
		t.Fatal(code)
	}
	if call("POST", "/v2/push", mac.token, one) != 204 || len(f.received()) != 1 {
		t.Fatal("a revoked phone was notified")
	}
	// However a revocation and a registration interleave, no token survives.
	host, _ := st.Register(ctx, mac.id, "push test", mac.token)
	for i := range 40 {
		id, secret := store.RandomToken(27), store.RandomToken(32)
		if _, err := st.RegisterClient(ctx, id, secret, host.Code, "race"); err != nil {
			t.Fatal(err)
		}
		var wg sync.WaitGroup
		wg.Go(func() { _ = st.SetPushToken(ctx, id, strings.Repeat(string(rune('a'+i%6)), 64), false) })
		wg.Go(func() {
			if err := st.Revoke(ctx, mac.id, id); err != nil {
				t.Error(err)
			}
		})
		wg.Wait()
		if stored(id) != 0 {
			t.Fatal("a token outlived its revocation")
		}
	}
	for range cap(f.push.requests) {
		f.push.requests <- struct{}{}
	}
	if call("POST", "/v2/push", otherMac.token, string(all)) != 503 {
		t.Fatal("waiting alerts must be bounded")
	}
	for range cap(f.push.requests) {
		<-f.push.requests
	}
	for range pushesPerHour {
		call("POST", "/v2/push", mac.token, string(all))
	}
	if call("POST", "/v2/push", mac.token, string(all)) != 429 {
		t.Fatal("pushes must be limited")
	}
	if text := logs.String(); !strings.Contains(text, "push not delivered") || strings.Contains(text, tokenA) || strings.Contains(text, tokenB) {
		t.Fatal("logs must report failures without tokens")
	}
}
