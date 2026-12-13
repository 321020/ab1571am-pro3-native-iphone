package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestPopupFlowReference(t *testing.T) {
	p, err := decode(caseData(t, "web14-interrupted.json"))
	if err != nil {
		t.Fatal(err)
	}
	p.Target = "popup"
	p.Extra.Run = strings.Repeat("a", 32)
	p.A.MCU = popup
	p.B.MCU = popup
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	id := register(t, s, p)
	r, err := load(s.dir, id)
	if err != nil || r.Payload.Extra.Run != p.Extra.Run || r.Payload.Target != "popup" || !strings.Contains(family(r.Payload.A.MCU), "弹窗") {
		t.Fatal(err)
	}
	p.Extra.Run = "user@example.invalid"
	if _, err = decode(json12(t, p)); err == nil {
		t.Fatal("freeform reference accepted")
	}
}

func TestWeb14DownloadDiagnostics(t *testing.T) {
	key := testKey(t)
	for _, name := range caseNames("web14-") {
		p, e := decode(caseData(t, name))
		if e != nil || p.Web != 14 {
			t.Fatal(name, e)
		}
	}
	raw := caseData(t, "web14-interrupted.json")
	p, e := decode(raw)
	if e != nil || p.Extra.Transfer == nil {
		t.Fatal(e)
	}
	n := p.Extra.Transfer
	if p.Issue != "D304" || p.Step != "download" || p.Percent != 63 || n.Tries != 4 || n.Resumes != 2 || n.Reason != "idle" || n.Bytes != 1506828 {
		t.Fatal("download details", p.Percent, n)
	}
	s := &storage{dir: t.TempDir(), key: &key.PublicKey}
	id := register(t, s, p)
	got, e := load(s.dir, id)
	if e != nil || got.Contact == "" {
		t.Fatal(e)
	}
	summary := strings.Join(replay(got.Payload), " ")
	if !strings.Contains(summary, "连续 180 秒无新数据") || !strings.Contains(summary, "1506828 / 2355200") || strings.Contains(summary, exampleContact) {
		t.Fatal(summary)
	}
	for _, mutate := range []func(*Report){
		func(x *Report) { x.Web = 13 }, func(x *Report) { x.Extra.Transfer.Tries = 5 },
		func(x *Report) { x.Extra.Transfer.Bytes = 2355201 }, func(x *Report) { x.Extra.Transfer.Resumes = 5 },
		func(x *Report) { x.Extra.Transfer.Reason = "arbitrary text" }, func(x *Report) { x.Extra.Transfer.MS = 5 },
		func(x *Report) { x.Extra.Transfer.Status = 711 },
	} {
		copy, _ := decode(raw)
		mutate(&copy)
		encoded, _ := json.Marshal(copy)
		if _, err := decode(encoded); err == nil {
			t.Fatal("invalid metadata accepted")
		}
	}
	if s.purge(time.Now().Add(retention)) != nil || s.count != 0 {
		t.Fatal("retention")
	}
}
