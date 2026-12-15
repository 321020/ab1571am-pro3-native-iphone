package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDifferentiateUnstableReadsAndHardware(t *testing.T) {
	p := report12(t)
	p.Step = "hardware"
	p.Issue = "D204"
	p.A.Boot = strings.Repeat("0", 64)
	p.Debug.Cause = Cause{Why: "digest-empty", Ear: 0, At: 0x3000, Detail: -1}
	text := strings.Join(replay(p), "/")
	if strings.Contains(text, "D112") || !strings.Contains(text, "无效") {
		t.Fatal("bad read marked as hardware mismatch", text)
	}
	p.Issue = "D201"
	p.Sample = "ff"
	p.A.Boot = boot
	p.Binding = "-"
	text = strings.Join(replay(p), "/")
	if strings.Contains(text, "旧版会在此停止") || !strings.Contains(text, "D201") {
		t.Fatal("a sample collision should not identify a web version")
	}
}

// Optional local test uses only simulated UI forms, never customer files or contacts.
func TestLocalCompatibilityForms(t *testing.T) {
	root := os.Getenv("PRO3_SYNTHETIC_FORMS")
	if root == "" {
		t.Skip("run the local UI harness for exact browser JSON")
	}
	for _, name := range []string{"boot", "bootDifferent", "dsp", "unfamiliar"} {
		data, err := os.ReadFile(filepath.Join(root, "synthetic-"+name+".json"))
		if err != nil {
			t.Fatal(err)
		}
		s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
		w := req(s, "POST", endpoint, site, "application/json", data)
		if w.Code != 201 {
			t.Fatalf("%s rejected: %d", name, w.Code)
		}
		id, _ := identity("main", strings.Repeat("a", 64), "mock@example.invalid")
		r, err := load(s.dir, id)
		if err != nil {
			t.Fatal(err)
		}
		p := r.Payload
		if p.Issue != "D112" || !p.ZIP || p.Step != "hardware" || p.Binding != "distinct" || p.wantsProgram() != (name != "bootDifferent") {
			t.Fatalf("unexpected case %s", name)
		}
		want := "连接耳启动程序不同"
		if !strings.HasPrefix(name, "boot") {
			want = "另一耳音频程序不同"
		}
		if !strings.Contains(strings.Join(replay(p), "/"), want) {
			t.Fatal("missing component/ear attribution", name)
		}
	}
}
