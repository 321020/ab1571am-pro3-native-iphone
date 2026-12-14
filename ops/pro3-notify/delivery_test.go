package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fake func(*http.Request) (*http.Response, error)

func (f fake) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
func testConfig() config {
	return config{"resend", "alerts@example.invalid", "owner@example.invalid", strings.Repeat("a", 32), "re_" + strings.Repeat("x", 21)}
}
func TestProviderReceiptAndMinimalPayload(t *testing.T) {
	for _, x := range []struct {
		provider string
		code     int
		body     string
		want     result
	}{
		{"resend", 200, `{"id":"message"}`, accepted}, {"resend", 200, `{}`, uncertain}, {"resend", 401, "", rejected}, {"resend", 429, "", temporary},
		{"resend", 503, "", uncertain}, {"resend", 301, "", rejected},
		{"cloudflare", 200, `{"success":true,"result":{"message_id":"ok","queued":["owner@example.invalid"]}}`, accepted},
		{"cloudflare", 200, `{"success":true,"result":{"message_id":"ok","delivered":["someone@example.invalid"]}}`, uncertain},
		{"cloudflare", 200, `{"success":true,"result":{"message_id":"ok","suppressed_recipients":["owner@example.invalid"]}}`, rejected},
	} {
		c := testConfig()
		c.provider = x.provider
		n := notice{"failed", sample(5, "download", "fail", 3*time.Minute)}
		n.Event.Actor = "private actor"
		calls := 0
		api := fake(func(r *http.Request) (*http.Response, error) {
			calls++
			if r.Method != "POST" || r.URL.Scheme != "https" || r.Header.Get("Authorization") != "Bearer "+c.key {
				t.Fatal("bad request")
			}
			if x.provider == "resend" {
				if r.Header.Get("Idempotency-Key") != "pro3/alert" || r.URL.Host != "api.resend.com" {
					t.Fatal("resend")
				}
			} else if r.URL.Host != "api.cloudflare.com" || r.Header.Get("Idempotency-Key") != "" {
				t.Fatal("wrong transport")
			}
			body, _ := io.ReadAll(r.Body)
			var m message
			if json.Unmarshal(body, &m) != nil || len(m.To) != 1 || m.To[0] != c.to || m.From != c.from || !strings.Contains(m.Text, "D304") || !strings.Contains(m.Text, n.Event.Run) || strings.Contains(m.Text, n.Event.Actor) || strings.Contains(string(body), c.key) {
				t.Fatal("unexpected message")
			}
			return &http.Response{StatusCode: x.code, Header: http.Header{"Location": []string{"https://example.invalid/"}}, Body: io.NopCloser(strings.NewReader(x.body)), Request: r}, nil
		})
		if actual := sendVia(c, api)(context.Background(), n, "alert"); actual != x.want || calls != 1 {
			t.Fatalf("%s wanted %s, got %s, calls %d", x.provider, x.want, actual, calls)
		}
	}
}
func TestAmbiguousDeliveryAndSingleTest(t *testing.T) {
	for _, provider := range []string{"resend", "cloudflare"} {
		c := testConfig()
		c.provider = provider
		file := filepath.Join(t.TempDir(), "ledger.json")
		l, _ := readLedger(file, clock)
		persist := func() error { return saveLedger(file, l) }
		calls := 0
		keys := []string{}
		send := func(_ context.Context, _ notice, id string) result {
			calls++
			keys = append(keys, id)
			return uncertain
		}
		if err := l.smoke(context.Background(), clock, c, send, persist); err != nil {
			t.Fatal(err)
		}
		l, _ = readLedger(file, clock)
		if err := l.smoke(context.Background(), clock, c, send, persist); err != nil || calls != 1 {
			t.Fatal("test double send")
		}
		n := notice{"complete", sample(9, "complete", "ok", time.Minute)}
		l.refresh([]notice{n}, clock)
		l.dispatch(context.Background(), n.key(), clock, c, send, persist)
		l, _ = readLedger(file, clock)
		if _, ok := l.next(c, clock); ok {
			t.Fatal("backoff")
		}
		later := clock.Add(2 * time.Minute)
		k, ok := l.next(c, later)
		if ok != (provider == "resend") {
			t.Fatal("retry contract")
		}
		if ok {
			if err := l.dispatch(context.Background(), k, later, c, send, persist); err != nil || keys[1] != keys[2] {
				t.Fatal("changed retry")
			}
		}
	}
}
func TestUnwritableLedgerNeverSends(t *testing.T) {
	l := &ledger{Entries: map[string]delivery{}}
	n := notice{"failed", sample(4, "backup", "fail", 3*time.Minute)}
	l.refresh([]notice{n}, clock)
	fail := func() error { return errors.New("disk full") }
	never := func(context.Context, notice, string) result { t.Fatal("unrecorded attempt"); return rejected }
	if l.dispatch(context.Background(), n.key(), clock, testConfig(), never, fail) == nil {
		t.Fatal("lost error")
	}
	if l.smoke(context.Background(), clock, testConfig(), never, fail) == nil {
		t.Fatal("lost error")
	}
}
func TestAddressAndConfiguration(t *testing.T) {
	for _, v := range []string{"x@y.com, extra@else.net", "a\nBcc: x@y.com", "name <not@ok.invalid>", ""} {
		c := testConfig()
		c.to = v
		if c.validate() == nil {
			t.Fatal("unsafe recipient")
		}
	}
	if c := testConfig(); !strings.Contains(compose(c, notice{Kind: "test"}).Subject, "测试") {
		t.Fatal("label")
	}
}
