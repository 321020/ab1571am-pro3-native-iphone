package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestWeb13OptionalFeatureChecks(t *testing.T) {
	fixtures := caseNames("web13-")
	if len(fixtures) < 20 {
		t.Fatal("missing web13 cases")
	}
	sk := testKey(t)
	for _, name := range fixtures {
		b := caseData(t, name)
		p, err := decode(b)
		if err != nil || p.Web != 13 || p.Extra == nil || p.Extra.Info == nil {
			t.Fatal(name, err)
		}
		s := &storage{dir: t.TempDir(), key: &sk.PublicKey}
		id := register(t, s, p)
		got, err := load(s.dir, id)
		if err != nil {
			t.Fatal(err)
		}
		lines := strings.Join(replay(got.Payload), " ")
		if strings.Contains(lines, "D301") || strings.Contains(lines, "预期 01") {
			t.Fatal(name, lines)
		}
		if strings.Contains(name, "all-main") {
			if !strings.Contains(lines, "功能提示") || !strings.Contains(lines, "HTTP 503") ||
				!strings.Contains(lines, "允许已知近距广播路径") || !strings.Contains(lines, "上报组未能核实") {
				t.Fatal(name, lines)
			}
		}
	}
}
func TestWeb13EvidenceDoesNotAcceptFieldContents(t *testing.T) {
	raw := caseData(t, "web13-all-main.json")
	for _, v := range []string{"", "0101010", "010101011", "0101001A", "AAAAAAAA", "config", "real name"} {
		p, e := decode(raw)
		if e != nil {
			t.Fatal(e)
		}
		p.Extra.Info[1] = v
		b, _ := json.Marshal(p)
		if _, e = decode(b); e == nil {
			t.Fatal("extra metadata accepted", v)
		}
	}
	p, _ := decode(raw)
	p.Extra.Consent = "program-v1"
	if !p.wantsProgram() || !p.validExtra() {
		t.Fatal("attachment not available")
	}
	p.Extra.Info = nil
	if _, e := decode(json12(t, p)); e == nil {
		t.Fatal("missing status mask")
	}
	p.Web = 12
	if _, e := decode(json12(t, p)); e != nil {
		t.Fatal("legacy record unreadable", e)
	}
}
