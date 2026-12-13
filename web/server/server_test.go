package main

import (
	"bytes"

	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func example(t *testing.T, name string) []byte {
	return caseData(t, "sim-"+name+".json")
}
func req(handler http.Handler, method, uri, origin, content string, b []byte) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, uri, bytes.NewReader(b))
	r.Header.Set("Origin", origin)
	r.Header.Set("Content-Type", content)
	r.Header.Set("Access-Control-Request-Method", "POST")
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, r)
	return w
}
func TestEvidence(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	cases := caseNames("sim-")
	if len(cases) < 12 {
		t.Fatal("run the simulation matrix first")
	}
	for _, name := range cases {
		b := caseData(t, name)
		if strings.Contains(name, "good") {
			e, err := decode(b)
			if err != nil || e.A.Boot != boot || e.B.DSP != dsp || e.A.MCU != original {
				t.Fatal("digest")
			}
			continue
		}
		b = bytes.Replace(b, []byte(`"web":8`), []byte(`"web":10`), 1)
		b = form(b, exampleContact)
		w := req(s, "POST", endpoint, site, "application/json", b)
		if w.Code != 201 {
			t.Fatal(name, w.Code)
		}
		code, _ := identity("main", secret, exampleContact)
		if !goodID.MatchString(code) {
			t.Fatal("id")
		}
		rec, err := load(s.dir, code)
		if err != nil {
			t.Fatal(err)
		}
		if rec.Origin != "main" {
			t.Fatal("origin")
		}
		replayed := strings.Join(replay(rec.Payload), "/")
		for token, want := range map[string]string{"localMissing": "连接耳 FC04 没有有效记录", "peerFlag": "另一耳 FB03 实际 00", "both": "另一耳 FB00 实际 02", "equal": "D201", "same": "D203", "good": "未复现", "all": "抽样页误判"} {
			if strings.Contains(name, token) && !strings.Contains(replayed, want) {
				t.Fatal(name, replayed)
			}
		}
		if strings.Contains(name, "good") {
			if rec.Payload.A.Boot != boot || rec.Payload.B.DSP != dsp || rec.Payload.A.MCU != original {
				t.Fatal("digest mismatch")
			}
		}
		if err := lookup(s.dir, []string{"delete", grouped(code)}); err != nil {
			t.Fatal(err)
		}
		if _, err = load(s.dir, code); err == nil {
			t.Fatal("after delete")
		}
	}
}
func TestNarrowIngest(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	b := form(body10(t, "peerFlag-main"), exampleContact)
	for _, x := range []struct {
		method, path, origin, ct string
		expect                   int
	}{
		{"OPTIONS", endpoint, mirror, "", 204}, {"GET", endpoint, site, "", 405}, {"POST", endpoint + "?a=1", site, "application/json", 404},
		{"POST", endpoint, "https://example.invalid", "application/json", 403}, {"POST", endpoint, "", "application/json", 403},
		{"POST", endpoint, site, "multipart/form-data", 415}, {"POST", endpoint, site, "text/plain", 415},
	} {
		if w := req(s, x.method, x.path, x.origin, x.ct, b); w.Code != x.expect {
			t.Fatal(x, w.Code)
		}
	}
	for _, payload := range [][]byte{
		nil, []byte("{}"), append([]byte("{\"serial\":\"test\","), b[1:]...), append([]byte("{\"v\":1,"), b[1:]...),
		bytes.Repeat([]byte("0"), 3500), bytes.Replace(b, []byte(original), []byte("filename"), 1),
		bytes.Replace(b, []byte("D301"), []byte("D999"), 1), bytes.Replace(b, []byte("\"FC04\""), []byte("\"email\""), 1),
	} {
		if bytes.Equal(payload, b) {
			continue
		}
		if w := req(s, "POST", endpoint, site, "application/json", payload); w.Code < 400 {
			t.Fatal("accepted bad data")
		}
	}
	if n, _ := os.ReadDir(s.dir); len(n) > 0 {
		t.Fatal("rejected body saved")
	}
	w := req(s, "POST", endpoint, mirror, "application/json", b)
	if w.Code != 201 || w.Header().Get("Access-Control-Allow-Origin") != mirror {
		t.Fatal(w.Code)
	}
	if w := req(s, "GET", endpoint, site, "", nil); w.Code != 405 || w.Body.Len() != 0 {
		t.Fatal("public read")
	}
}
func TestRetention(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	b := form(body10(t, "equal-live"), exampleContact)
	if w := req(s, "POST", endpoint, site, "application/json", b); w.Code != 201 {
		t.Fatal(w.Code)
	}
	name, _ := identity("main", secret, exampleContact)
	info, err := os.Stat(filepath.Join(s.dir, name))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm()&0077 != 0 && os.PathSeparator == '/' {
		t.Fatal("permissions")
	}
	if err = s.purge(time.Now().Add(6 * 24 * time.Hour)); err != nil || s.count != 1 {
		t.Fatal(err)
	}
	if err = s.purge(time.Now().Add(retention)); err != nil || s.count != 0 {
		t.Fatal(err)
	}
	if _, err = load(s.dir, name); err == nil {
		t.Fatal("retained")
	}
	s.count = maxRecords
	if w := req(s, "POST", endpoint, site, "application/json", b); w.Code != 503 {
		t.Fatal("capacity")
	}
}
