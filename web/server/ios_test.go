package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func swiftFixture(t *testing.T) []byte {
	t.Helper()
	data, err := os.ReadFile("../tests/ios-v1.contract.json")
	if err != nil {
		t.Fatal(err)
	}
	return data
}
func TestIOSSwiftContract(t *testing.T) {
	sk := testKey(t)
	s := &storage{dir: t.TempDir(), key: &sk.PublicKey}
	data := swiftFixture(t)
	tkt := strings.Repeat("a", 64)
	contact := "ios-rehearsal@example.invalid"
	id, _ := identity("ios", tkt, contact)
	for i := 0; i < 2; i++ {
		w := req(s, "POST", endpoint, "", iosReport, data)
		if w.Code != 201 || w.Body.String() != `{"received":true,"firmware":"ready"}` || w.Header().Get("Access-Control-Allow-Origin") != "" || s.count != 1 {
			t.Fatal("report receipt", w.Code, w.Body.String())
		}
	}
	row, e := load(s.dir, id)
	if e != nil || row.Origin != "ios" || row.Payload.IOS == nil || row.Payload.IOS.Reason != "download" || row.Payload.Extra.Transfer.Bytes != 1570134 {
		t.Fatal("observations", e)
	}
	if c, e := unseal(sk, id, row.Contact); e != nil || c != contact {
		t.Fatal("sealed contact", e)
	}
	saved, _ := os.ReadFile(filepath.Join(s.dir, id))
	if bytes.Contains(saved, []byte(contact)) || bytes.Contains(saved, []byte(tkt)) {
		t.Fatal("plaintext")
	}
	if !strings.Contains(strings.Join(replay(row.Payload), "/"), "iOS 0.2.0/1") {
		t.Fatal("operator summary")
	}
	body := append(bytes.Repeat([]byte{1}, 0x10000), bytes.Repeat([]byte{2}, 0x1b6000)...)
	body = append(body, bytes.Repeat([]byte{3}, 0x23e000)...)
	full := append([]byte(tkt), body...)
	if uploadReq(s, site, full) != 403 {
		t.Fatal("cross-client ticket accepted")
	}
	for i := 0; i < 2; i++ {
		w := req(s, "POST", programEndpoint, "", iosProgram, full)
		if w.Code != 201 || w.Body.String() != `{"firmware":"verified","bytes":4210688,"sha256":"`+digestFor(body)+`"}` {
			t.Fatal("program", w.Code, w.Body.String())
		}
	}
	got, e := unsealProgram(sk, s.dir, id, row)
	if e != nil || !bytes.Equal(got, body) || s.programs != 1 {
		t.Fatal("verified program", e)
	}
}
func TestIOSPopupReport(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	data := bytes.Replace(swiftFixture(t), []byte(`"target":"upgrade"`), []byte(`"target":"popup"`), 1)
	data = bytes.Replace(data, []byte("program-v1"), []byte("none"), 1)
	w := req(s, "POST", endpoint, "", iosReport, data)
	if w.Code != 201 || w.Body.String() != `{"received":true}` || s.count != 1 || s.programs != 0 {
		t.Fatal("popup receipt", w.Code)
	}
	id, _ := identity("ios", strings.Repeat("a", 64), "ios-rehearsal@example.invalid")
	row, err := load(s.dir, id)
	if err != nil || row.Origin != "ios" || row.Payload.Target != "popup" {
		t.Fatal("popup misclassified", err)
	}
}

func TestIOSNoOptInNoProgram(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	data := bytes.Replace(swiftFixture(t), []byte("program-v1"), []byte("none"), 1)
	w := req(s, "POST", endpoint, "", iosReport, data)
	if w.Code != 201 || w.Body.String() != `{"received":true}` {
		t.Fatal(w.Code)
	}
	if req(s, "POST", endpoint, "", iosReport, swiftFixture(t)).Code != 409 {
		t.Fatal("changed consent under same ticket")
	}
	if req(s, "POST", programEndpoint, "", iosProgram, append(bytes.Repeat([]byte{'a'}, 64), make([]byte, 0x404000)...)).Code != 403 {
		t.Fatal("attachment allowed")
	}
}
func TestIOSSeparationAndStrictFields(t *testing.T) {
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	data := swiftFixture(t)
	for _, op := range [][4]string{{"POST", endpoint, site, iosReport}, {"POST", endpoint, "", "application/json"}, {"POST", endpoint, "null", iosReport}, {"OPTIONS", endpoint, "", iosReport}, {"POST", programEndpoint, "", iosReport}, {"POST", endpoint, "", iosProgram}} {
		if req(s, op[0], op[1], op[2], op[3], data).Code < 400 {
			t.Fatal(op)
		}
	}
	typed, e := normalizeIOS(data)
	if e != nil || req(s, "POST", endpoint, site, "application/json", typed).Code != 400 {
		t.Fatal("web accepted ios")
	}
	for _, p := range [][2]string{
		{`"ios":{`, `"ios":{"name":"private",`}, {`"v":3`, `"v":3,"v":3`}, {`"role":1`, `"role":3`},
		{`"offset":81920`, `"offset":13`}, {`"app":"0.2.0/1"`, `"app":"secret"`}, {`"reason":"download"`, `"reason":"URL"`},
		{`"source":"ios"`, `"source":"web"`}, {`"distinct"`, `"same"`}, {`"zip":true`, `"zip":false`}, {`"target":"upgrade"`, `"target":"unknown"`},
		{`"web":14`, `"web":13`},
		{`"transfer":{`, `"transfer":{"ip":"0",`},
	} {
		b := bytes.Replace(data, []byte(p[0]), []byte(p[1]), 1)
		if bytes.Equal(b, data) {
			t.Fatal("unused mutation", p)
		}
		if req(s, "POST", endpoint, "", iosReport, b).Code != 400 {
			t.Fatal("accepted", p)
		}
	}
	if s.count != 0 || s.programs != 0 {
		t.Fatal("unexpected storage")
	}
}
