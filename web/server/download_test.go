package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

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
