package main

import (
	"bytes"
	"crypto/rand"
	"crypto/rsa"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const exampleContact = "qa+test@example.invalid"

var secret = strings.Repeat("cf", 32)

func testKey(t *testing.T) *rsa.PrivateKey {
	t.Helper()
	sk, e := rsa.GenerateKey(rand.Reader, 2048)
	if e != nil {
		t.Fatal(e)
	}
	return sk
}
func body10(t *testing.T, name string) []byte {
	return bytes.Replace(example(t, name), []byte(`"web":8`), []byte(`"web":10`), 1)
}
func form(raw []byte, c string) []byte {
	b, err := json.Marshal(contactForm{3, secret, c, raw})
	if err != nil {
		panic(err)
	}
	return b
}
func TestContactsAndPrivacy(t *testing.T) {
	sk := testKey(t)
	for _, sample := range []string{exampleContact, "Tester_01", "+12025550104", "13900000000"} {
		s := &storage{dir: t.TempDir(), key: &sk.PublicKey}
		b := body10(t, "peerFlag-main")
		post := func(body []byte, n int) {
			w := req(s, "POST", endpoint, site, "application/json", body)
			if w.Code != n {
				t.Fatalf("got %d expected %d", w.Code, n)
			}
			if n == 201 {
				if w.Body.String() != `{"received":true}` {
					t.Fatal("ack disclosed extra fields")
				}
			} else if w.Body.Len() != 0 {
				t.Fatal("error disclosed data")
			}
		}
		post(form(b, sample), 201)
		post(form(b, sample), 201)
		if s.count != 1 {
			t.Fatal("duplicate created")
		}
		post(form(b, "TestOtherHandle"), 409)
		post(form(body10(t, "both-main"), sample), 409)
		code, _ := identity("main", secret, sample)
		details, err := load(s.dir, code)
		if err != nil {
			t.Fatal(err)
		}
		raw, _ := os.ReadFile(filepath.Join(s.dir, code))
		if bytes.Contains(raw, []byte(sample)) || bytes.Contains(raw, []byte(secret)) || details.Contact == "" {
			t.Fatal("unsealed")
		}
		opened, err := unseal(sk, code, details.Contact)
		if err != nil || opened != sample {
			t.Fatal("contact not recovered")
		}
		if _, err = unseal(sk, "wrong", details.Contact); err == nil {
			t.Fatal("wrong binding")
		}
		before, _ := os.Stat(filepath.Join(s.dir, code))
		if err = lookup(s.dir, []string{"done", code}); err != nil {
			t.Fatal(err)
		}
		after, _ := os.Stat(filepath.Join(s.dir, code))
		if !before.ModTime().Equal(after.ModTime()) || after.Mode().Perm() != 0600 {
			t.Fatal("retention or mode changed")
		}
		next, err := load(s.dir, code)
		if err != nil || next.Status != "done" || next.Contact != details.Contact {
			t.Fatal("mark done")
		}
		post([]byte(`{"v":2,"op":"status","ticket":"`+secret+`"}`), 400)
		post(form(b, sample), 201)
		if err = s.purge(time.Now().Add(retention)); err != nil || s.count != 0 {
			t.Fatal("expired")
		}
	}
}
func TestNoContactNoSubmission(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	post := func(raw []byte, n int) {
		w := req(s, "POST", endpoint, site, "application/json", raw)
		if w.Code != n {
			t.Fatalf("got %d want %d", w.Code, n)
		}
	}
	b := body10(t, "peerFlag-main")
	for _, v := range []string{"", " ", "bad", "abc@", "test@foo..org", "123456789012345678", "test\n@a.cn", "evil<test>", "a b c", strings.Repeat("x", 129)} {
		post(form(b, v), 400)
	}
	post(append([]byte(`{"spare":"anything",`), form(b, exampleContact)[1:]...), 400)
	post(form(body10(t, "good-zip"), exampleContact), 400)
	post(form(example(t, "equal-live"), exampleContact), 400)
	post(b, 400)
	s.key = nil
	post(form(b, exampleContact), 503)
	if n, _ := os.ReadDir(s.dir); len(n) > 0 {
		t.Fatal("invalid data stored")
	}
}
