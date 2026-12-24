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
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"sync"
	"time"

	"github.com/JesusPaz/afk/server/internal/store"
)

const (
	apnsProduction = "https://api.push.apple.com"
	apnsSandbox    = "https://api.sandbox.push.apple.com"
	// Phones one alert may reach; the Mac serves at most eight at once.
	pushClients = 16
	// Alerts per host and hour.
	pushesPerHour = 60
)

var (
	errPushGone    = errors.New("device token no longer valid")
	errPushFailed  = errors.New("push rejected")
	validPushToken = regexp.MustCompile(`^([0-9a-f]{2}){32,100}$`)
	validAppleID   = regexp.MustCompile(`^[A-Z0-9]{10}$`)
	validTopic     = regexp.MustCompile(`^[A-Za-z0-9.-]{1,155}$`)
)

// Push asks Apple to wake phones. What it sends is fixed: the relay never learns what was asked.
type Push struct {
	key                 *ecdsa.PrivateKey
	keyID, teamID       string
	topic               string
	production, sandbox string
	http                *http.Client
	slots, requests     chan struct{}
	mu                  sync.Mutex
	jwt                 string
	signed              time.Time
	sent                map[string]bucket
}

// NewPush returns nil without a key, key ID and team ID. Setting only some of them is a mistake.
func NewPush(keyFile, keyID, teamID, topic string) (*Push, error) {
	if keyFile == "" && keyID == "" && teamID == "" {
		return nil, nil
	}
	if topic == "" {
		topic = "com.jesuspaz.afk.ios"
	}
	if keyFile == "" || !validAppleID.MatchString(keyID) || !validAppleID.MatchString(teamID) || !validTopic.MatchString(topic) {
		return nil, errors.New("invalid APNs configuration")
	}
	data, err := os.ReadFile(keyFile)
	if err != nil {
		return nil, errors.New("APNs key file cannot be read")
	}
	block, _ := pem.Decode(data)
	if block == nil {
		return nil, errors.New("invalid APNs key")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	key, ok := parsed.(*ecdsa.PrivateKey)
	if err != nil || !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("invalid APNs key")
	}
	return &Push{
		key: key, keyID: keyID, teamID: teamID, topic: topic, production: apnsProduction, sandbox: apnsSandbox,
		http: &http.Client{Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
		// For every host together: concurrent sends to Apple, and alerts being handled.
		slots: make(chan struct{}, 16), requests: make(chan struct{}, 32), sent: map[string]bucket{},
	}, nil
}

// allowed counts one alert against the host's hourly budget.
func (p *Push) allowed(host string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	for k, v := range p.sent {
		if now.Sub(v.start) > time.Hour {
			delete(p.sent, k)
		}
	}
	b := p.sent[host]
	if b.start.IsZero() {
		if len(p.sent) >= 4096 {
			return false
		}
		b.start = now
	}
	b.count++
	p.sent[host] = b
	return b.count <= pushesPerHour
}

// authorization signs Apple's provider token, which must be renewed between 20 and 60 minutes.
func (p *Push) authorization() (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := time.Now()
	if p.jwt != "" && now.Sub(p.signed) < 50*time.Minute {
		return p.jwt, nil
	}
	encode := base64.RawURLEncoding.EncodeToString
	header, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": p.keyID})
	claims, _ := json.Marshal(map[string]any{"iss": p.teamID, "iat": now.Unix()})
	unsigned := encode(header) + "." + encode(claims)
	digest := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, p.key, digest[:])
	if err != nil {
		return "", errPushFailed
	}
	signature := make([]byte, 64)
	r.FillBytes(signature[:32])
	s.FillBytes(signature[32:])
	p.jwt, p.signed = unsigned+"."+encode(signature), now
	return p.jwt, nil
}

// send never returns an error that names the device: the request URL contains its token.
func (p *Push) send(ctx context.Context, t store.PushToken, sound bool) error {
	select {
	case p.slots <- struct{}{}:
		defer func() { <-p.slots }()
	case <-ctx.Done():
		return errPushFailed
	}
	jwt, err := p.authorization()
	if err != nil {
		return err
	}
	// The phone translates the key. The text says nothing about the question or who asks.
	aps := map[string]any{"alert": map[string]string{"loc-key": "PUSH_BOT_NEEDS_YOU"}}
	if sound {
		aps["sound"] = "default"
	}
	body, _ := json.Marshal(map[string]any{"aps": aps})
	base := p.production
	if t.Sandbox {
		base = p.sandbox
	}
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/3/device/"+t.Token, bytes.NewReader(body))
	if err != nil {
		return errPushFailed
	}
	r.Header.Set("Authorization", "bearer "+jwt)
	r.Header.Set("apns-topic", p.topic)
	r.Header.Set("apns-push-type", "alert")
	r.Header.Set("apns-priority", "10")
	r.Header.Set("apns-expiration", strconv.FormatInt(time.Now().Add(24*time.Hour).Unix(), 10))
	// They all say the same, so a new one replaces the last.
	r.Header.Set("apns-collapse-id", "afk")
	response, err := p.http.Do(r)
	if err != nil {
		return errPushFailed
	}
	defer response.Body.Close()
	if response.StatusCode == http.StatusOK {
		return nil
	}
	var reply struct {
		Reason string `json:"reason"`
	}
	_ = json.NewDecoder(io.LimitReader(response.Body, 1024)).Decode(&reply)
	switch {
	case response.StatusCode == http.StatusGone, reply.Reason == "BadDeviceToken", reply.Reason == "DeviceTokenNotForTopic":
		return errPushGone
	case reply.Reason == "ExpiredProviderToken":
		p.mu.Lock()
		if p.jwt == jwt {
			p.jwt = ""
		}
		p.mu.Unlock()
	}
	return fmt.Errorf("%w: status %d", errPushFailed, response.StatusCode)
}

// deliver reports whether every phone that has a token was notified.
func (s *Server) deliver(ctx context.Context, tokens []store.PushToken, sound bool) bool {
	results := make(chan error, len(tokens))
	for _, t := range tokens {
		go func() {
			err := s.Push.send(ctx, t, sound)
			if errors.Is(err, errPushGone) {
				// Nothing to retry: the phone registers again when it opens.
				err = s.Store.DropPushToken(ctx, t)
			}
			results <- err
		}()
	}
	ok := true
	for range tokens {
		if err := <-results; err != nil {
			slog.Warn("push not delivered", "error", err)
			ok = false
		}
	}
	return ok
}

func (s *Server) pushHandlers(mux *http.ServeMux) {
	mux.HandleFunc("PUT /v2/push/token", func(w http.ResponseWriter, r *http.Request) {
		id, ok := s.tunnelIdentity(w, r, "client")
		if !ok {
			return
		}
		var b struct {
			Token   string `json:"token"`
			Sandbox bool   `json:"sandbox"`
		}
		if !decode(w, r, &b) {
			return
		}
		if !validPushToken.MatchString(b.Token) {
			fail(w, 400, "invalid request")
			return
		}
		err := s.Store.SetPushToken(r.Context(), id.ID, b.Token, b.Sandbox)
		if errors.Is(err, store.ErrUnauthorized) {
			fail(w, 401, "unauthorized")
			return
		}
		if err != nil {
			fail(w, 503, "push unavailable")
			return
		}
		w.WriteHeader(204)
	})
	mux.HandleFunc("DELETE /v2/push/token", func(w http.ResponseWriter, r *http.Request) {
		id, ok := s.tunnelIdentity(w, r, "client")
		if !ok {
			return
		}
		if s.Store.ClearPushToken(r.Context(), id.ID) != nil {
			fail(w, 503, "push unavailable")
			return
		}
		w.WriteHeader(204)
	})
	mux.HandleFunc("POST /v2/push", func(w http.ResponseWriter, r *http.Request) {
		id, ok := s.tunnelIdentity(w, r, "host")
		if !ok {
			return
		}
		var b struct {
			Clients []string `json:"clients"`
			Sound   bool     `json:"sound"`
		}
		if !decode(w, r, &b) {
			return
		}
		if len(b.Clients) == 0 || len(b.Clients) > pushClients {
			fail(w, 400, "invalid request")
			return
		}
		if !s.Push.allowed(id.ID) {
			fail(w, 429, "too many requests")
			return
		}
		select {
		case s.Push.requests <- struct{}{}:
			defer func() { <-s.Push.requests }()
		default:
			// Apple is slow. The Mac tries once more later.
			fail(w, 503, "push unavailable")
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
		defer cancel()
		// Read first: no transaction or lock is held while Apple answers.
		tokens, err := s.Store.PushTokens(ctx, id.ID, b.Clients)
		if err != nil || !s.deliver(ctx, tokens, b.Sound) {
			fail(w, 503, "push unavailable")
			return
		}
		w.WriteHeader(204)
	})
}
