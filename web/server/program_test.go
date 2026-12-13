package main

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func report12(t *testing.T) Report {
	t.Helper()
	b := caseData(t, "web12-all-main.json")
	p, e := decode(b)
	if e != nil || p.Web != 12 || p.Extra == nil {
		t.Fatal("v12 decode", e)
	}
	return p
}
func json12(t *testing.T, p Report) []byte {
	b, e := json.Marshal(p)
	if e != nil {
		t.Fatal(e)
	}
	return b
}
func digestFor(b []byte) string { v := sha256.Sum256(b); return hex.EncodeToString(v[:]) }
func makeFixture(t *testing.T, diff int) (Report, []byte, map[string][]byte) {
	p := report12(t)
	p.Extra.Consent = "program-v1"
	var data []byte
	all := map[string][]byte{}
	for i, part := range []struct {
		name string
		n    int
	}{{"boot", 65536}, {"dsp", 1794048}, {"mcu", 2351104}} {
		for j, ear := range []*Ear{&p.A, &p.B} {
			different := j == 1 && diff&(1<<i) > 0
			b := bytes.Repeat([]byte{byte(133 + i)}, part.n)
			if different {
				b[217] ^= 1
			}
			copy(b, []byte("SIMULATED-CODE-ONLY"))
			sum := digestFor(b)
			switch i {
			case 0:
				ear.Boot = sum
			case 1:
				ear.DSP = sum
			case 2:
				ear.MCU = sum
			}
			if j == 0 || different {
				data = append(data, b...)
			}
			all[[]string{"connected/", "peer/"}[j]+part.name+".bin"] = b
		}
	}
	return p, data, all
}
func uploadReq(s *storage, origin string, raw []byte) int {
	return req(s, "POST", programEndpoint, origin, "application/octet-stream", raw).Code
}
func register(t *testing.T, s *storage, p Report) string {
	w := req(s, "POST", endpoint, site, "application/json", form(json12(t, p), exampleContact))
	if w.Code != 201 || strings.Contains(w.Body.String(), "ready") != p.wantsProgram() {
		t.Fatal("bad registration", w.Code, w.Body.String())
	}
	id, _ := identity("main", secret, exampleContact)
	return id
}

func TestV12BackwardAndControllerCompatibility(t *testing.T) {
	files := caseNames("web12-")
	if len(files) < 16 {
		t.Fatal("fixture matrix")
	}
	for _, f := range files {
		b := caseData(t, f)
		p, e := decode(b)
		if e != nil || p.Web != 12 || p.Extra == nil || p.wantsProgram() {
			t.Fatal(f, e)
		}
		if strings.Contains(f, "all-main") && (p.Extra.Match != "ordered" || p.Extra.Routes != 1 || p.Extra.Connection != "picker" || p.Extra.Relation[0] != "different") {
			t.Fatal(p.Extra)
		}
		if strings.Contains(f, "swapped-main") && p.Extra.Match != "swapped" {
			t.Fatal(f)
		}
		if strings.Contains(f, "mismatch-main") && p.Extra.Match != "same" {
			t.Fatal(f)
		}
		if strings.Contains(f, "invalid-zip") && p.Extra.Connection != "-" {
			t.Fatal(f)
		}
	}
	t.Log("checked v12 reports", len(files))
}
func TestProgramRoundtripAllCombinations(t *testing.T) {
	sk := testKey(t)
	for diff := 0; diff <= 3; diff++ {
		s := &storage{dir: t.TempDir(), key: &sk.PublicKey}
		p, data, expected := makeFixture(t, diff)
		id := register(t, s, p)
		file := programPath(s.dir, id)
		record := filepath.Join(s.dir, id)
		first, _ := os.Stat(record)
		if _, e := os.Stat(file); !os.IsNotExist(e) {
			t.Fatal("unexpected program")
		}
		body := append([]byte(secret), data...)
		var original []byte
		for attempt := 0; attempt < 2; attempt++ {
			w := req(s, "POST", programEndpoint, site, "application/octet-stream", body)
			receipt := fmt.Sprintf(`{"firmware":"verified","bytes":%d,"sha256":"%s"}`, len(data), digestFor(data))
			if w.Code != 201 || w.Body.String() != receipt || s.programs != 1 {
				t.Fatal("receipt", diff, w.Code, w.Body.String())
			}
			got, e := os.ReadFile(file)
			if e != nil || bytes.Contains(got, []byte("SIMULATED-CODE-ONLY")) || bytes.Contains(got, []byte(secret)) || bytes.Contains(got, []byte(exampleContact)) {
				t.Fatal("raw bytes on disk", e)
			}
			if attempt > 0 && !bytes.Equal(original, got) {
				t.Fatal("retry replaced stored attachment")
			}
			original = got
		}
		info, _ := os.Stat(file)
		if info.Mode().Perm() != 0600 || !info.ModTime().Equal(first.ModTime()) {
			t.Fatal("permissions/expiry")
		}
		row, e := load(s.dir, id)
		if e != nil || row.ProgramProof == "" || row.Contact == "" {
			t.Fatal("missing receipt", e)
		}
		got, e := unsealProgram(sk, s.dir, id, row)
		if e != nil || !bytes.Equal(got, data) {
			t.Fatal("program recovery", e)
		}
		var out bytes.Buffer
		if e = exportPrograms(&out, p, got); e != nil {
			t.Fatal(e)
		}
		z, e := zip.NewReader(bytes.NewReader(out.Bytes()), int64(out.Len()))
		if e != nil || len(z.File) != 6 {
			t.Fatal("zip", e)
		}
		for _, f := range z.File {
			r, e := f.Open()
			if e != nil {
				t.Fatal(e)
			}
			raw, e := io.ReadAll(r)
			r.Close()
			if e != nil || !bytes.Equal(raw, expected[f.Name]) {
				t.Fatal("byte compare", f.Name, e)
			}
			delete(expected, f.Name)
		}
		if len(expected) != 0 {
			t.Fatal("missing output")
		}
		forged := row
		forged.Origin = "mirror"
		if _, e := unsealProgram(sk, s.dir, id, forged); e == nil {
			t.Fatal("re-bound report")
		}
		if e = lookup(s.dir, []string{"done", id}); e != nil {
			t.Fatal(e)
		}
		row, _ = load(s.dir, id)
		if _, e = unsealProgram(sk, s.dir, id, row); e != nil {
			t.Fatal("done lost data")
		}
		if e = s.purge(time.Now().Add(6 * 24 * time.Hour)); e != nil || s.count != 1 || s.programs != 1 {
			t.Fatal("premature expiry")
		}
		if e = s.purge(time.Now().Add(retention)); e != nil || s.count != 0 || s.programs != 0 {
			t.Fatal("expired")
		}
		if list, _ := os.ReadDir(s.dir); len(list) != 0 {
			t.Fatal("residual files")
		}
	}
}
func TestProgramRequiresExplicitIntentAndValidScope(t *testing.T) {
	sk := testKey(t)
	s := &storage{dir: t.TempDir(), key: &sk.PublicKey}
	p, data, _ := makeFixture(t, 0)
	blank := append([]byte(nil), data...)
	clear(blank[:65536])
	fake := p
	fake.A.Boot = digestFor(blank[:65536])
	fake.B.Boot = fake.A.Boot
	if verifyParts(fake, blank) == nil {
		t.Fatal("erased program accepted")
	}
	body := append([]byte(secret), data...)
	for _, test := range []struct {
		method, origin, ct, path string
		code                     int
	}{
		{"GET", site, "application/octet-stream", programEndpoint, 405}, {"POST", site, "application/json", programEndpoint, 415},
		{"POST", site, "application/octet-stream", programEndpoint + "?case=x", 404}, {"POST", site, "application/octet-stream", endpoint, 415},
		{"POST", "https://example.invalid", "application/octet-stream", programEndpoint, 403},
		{"OPTIONS", mirror, "", programEndpoint, 204},
	} {
		w := req(s, test.method, test.path, test.origin, test.ct, body)
		if w.Code != test.code || w.Body.Len() != 0 {
			t.Fatal(test, w.Code)
		}
	}
	if uploadReq(s, site, body) != 403 {
		t.Fatal("missing consent")
	}
	p.Extra.Consent = "none"
	id := register(t, s, p)
	if uploadReq(s, site, body) != 403 {
		t.Fatal("opt out accepted")
	}
	if e := lookup(s.dir, []string{"delete", id}); e != nil {
		t.Fatal(e)
	}
	p.Extra.Consent = "program-v1"
	register(t, s, p)
	if uploadReq(s, mirror, body) != 403 {
		t.Fatal("origin swap")
	}
	if uploadReq(s, site, append([]byte(strings.Repeat("b", 64)), data...)) != 403 {
		t.Fatal("ticket swap")
	}
	for _, cut := range []int{0, 44, len(body) - 1} {
		if uploadReq(s, site, body[:cut]) < 400 {
			t.Fatal("truncated")
		}
	}
	if uploadReq(s, site, append(body, 0)) < 400 {
		t.Fatal("extra")
	}
	if uploadReq(s, site, make([]byte, maxProgram+65)) != 413 {
		t.Fatal("oversized")
	}
	for _, pos := range []int{64, 64 + 65536, 64 + 65536 + 1794048, len(body) - 1} {
		body[pos] ^= 1
		if uploadReq(s, site, body) != 422 {
			t.Fatal("mismatched digest accepted", pos)
		}
		body[pos] ^= 1
	}
	s.programs = maxProgramFiles
	if uploadReq(s, site, body) != 503 {
		t.Fatal("quota")
	}
	s.programs = 0
	s.uploads = 2
	if uploadReq(s, site, body) != 503 {
		t.Fatal("no concurrency cap")
	}
	s.uploads = 0
	if n, _ := os.ReadDir(s.dir); len(n) != 1 {
		t.Fatal("unexpected sidecar")
	}
	if _, e := load(s.dir, id); e != nil {
		t.Fatal("small report lost")
	}
	for _, change := range []func(*Report){
		func(p *Report) { p.ZIP = false }, func(p *Report) { p.B.MCU = p.B.Boot },
		func(p *Report) { p.Source = "live" }, func(p *Report) { p.Model = "A3049" },
		func(p *Report) { p.Extra.Consent = "true" }, func(p *Report) { p.A.Boot = "-" },
		func(p *Report) { p.Extra.Relation[0] = "ac:33:ab:25:54:eb" }, func(p *Report) { p.Extra.Match = "phone" },
		func(p *Report) { p.Extra = nil }, func(p *Report) { p.Web = 11 },
	} {
		cur, e := decode(json12(t, p))
		if e != nil {
			t.Fatal(e)
		}
		change(&cur)
		if _, e = decode(json12(t, cur)); e == nil {
			t.Fatal("invalid intent accepted")
		}
	}
}

func TestProgramCorruptionAndConcurrentRetry(t *testing.T) {
	sk := testKey(t)
	s := &storage{dir: t.TempDir(), key: &sk.PublicKey}
	p, data, _ := makeFixture(t, 3)
	id := register(t, s, p)
	body := append([]byte(secret), data...)
	var wg sync.WaitGroup
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if uploadReq(s, site, body) != http.StatusCreated {
				t.Error("concurrent retry")
			}
		}()
	}
	wg.Wait()
	if s.programs != 1 {
		t.Fatal("duplicate upload", s.programs)
	}
	row, _ := load(s.dir, id)
	path := programPath(s.dir, id)
	raw, e := os.ReadFile(path)
	if e != nil {
		t.Fatal(e)
	}
	raw[len(raw)-1] ^= 1
	// Recompute the outer storage checksum. GCM still rejects tampering.
	dig := sha256.Sum256(raw[len(programMagic)+32:])
	copy(raw[len(programMagic):], dig[:])
	if e = os.WriteFile(path, raw, 0600); e != nil {
		t.Fatal(e)
	}
	if _, e = unsealProgram(sk, s.dir, id, row); e == nil {
		t.Fatal("forged ciphertext accepted")
	}
	if e = os.Truncate(path, 10); e != nil {
		t.Fatal(e)
	}
	if uploadReq(s, site, body) == 201 {
		t.Fatal("incomplete file acknowledged")
	}
	if e = lookup(s.dir, []string{"delete", id}); e != nil {
		t.Fatal(e)
	}
	if n, _ := os.ReadDir(s.dir); len(n) != 0 {
		t.Fatal("stale attachment after deletion")
	}
}
