package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func event() FlowEvent {
	return FlowEvent{strings.Repeat("d", 32), "android", "-", 10, 30, "start", strings.Repeat("e", 32), 1, "download", "upgrade", 1}
}
func TestFlowProtocolStrict(t *testing.T) {
	s := &storage{dir: t.TempDir()}
	send := func(origin, kind string, b []byte) int { return req(s, "POST", flowEndpoint, origin, kind, b).Code }
	j := "application/json"
	ev := event()
	ev.Target = "popup"
	raw, _ := json.Marshal(ev)
	if send(site, j, raw) != 204 || send("", flowIOS, raw) != 400 || send(mirror, j, raw) != 403 || send("", j, raw) != 403 || send(site, flowIOS, raw) != 403 {
		t.Fatal("browser boundary")
	}
	ev.Client = "ios"
	ios, _ := json.Marshal(ev)
	if send("", flowIOS, ios) != 204 || send(site, j, ios) != 400 {
		t.Fatal("native boundary")
	}
	if req(s, "GET", flowEndpoint, site, j, nil).Code < 400 || req(s, "POST", flowEndpoint+"?q", site, j, raw).Code < 400 {
		t.Fatal("ingress only")
	}
	for _, v := range [][]byte{
		append([]byte{'{'}, append([]byte(`"contact":"x",`), raw[1:]...)...),
		append(raw, byte(10)), nil, bytes.Replace(raw, []byte(`"v":1`), []byte(`"v":1,"v":1`), 1),
		bytes.Replace(raw, []byte("download"), []byte("some device"), 1),
		bytes.Replace(raw, []byte("start"), []byte("an error"), 1),
		bytes.Replace(raw, []byte(ev.Run), []byte("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"), 1),
		bytes.Replace(raw, []byte(`"seq":1`), []byte(`"seq":0`), 1),
		bytes.Replace(raw, []byte(`"percent":30`), []byte(`"percent":101`), 1),
		bytes.Repeat([]byte("x"), 513),
	} {
		if send(site, j, v) < 400 {
			t.Fatal("accepted unexpected field")
		}
	}
	if s.count != 0 || s.uploads != 0 {
		t.Fatal("must not count against support limits")
	}
	files, err := os.ReadDir(flowDir(s.dir))
	if err != nil || len(files) < 1 {
		t.Fatal(err)
	}
	count := 0
	if err := scanFlows(s.dir, time.Now(), func(r flowRow) {
		if r.Actor != tag("actor", ev.Actor) || r.Run != tag("run", ev.Run) {
			t.Fatal("pseudonymization")
		}
		count++
	}); err != nil || count != 2 {
		t.Fatal("count", count, err)
	}
	for _, file := range files {
		raw, err := os.ReadFile(filepath.Join(flowDir(s.dir), file.Name()))
		if err != nil || bytes.Contains(raw, []byte(ev.Actor)) || bytes.Contains(raw, []byte(ev.Run)) {
			t.Fatal("raw id retained")
		}
	}
	if err := s.purge(time.Now().Add(retention + time.Minute)); err != nil {
		t.Fatal(err)
	}
	kept, _ := os.ReadDir(flowDir(s.dir))
	if len(kept) != 0 {
		t.Fatal("expired analytics")
	}
}
func TestFlowAggregation(t *testing.T) {
	now := time.Now()
	s := &storage{dir: t.TempDir()}
	add := func(run string, seq int, step, result, code string, age time.Duration) {
		e := event()
		e.Seq = seq
		e.Run = run
		e.Step = step
		e.Result = result
		e.Code = code
		if err := s.appendFlow(e, now.Add(-age)); err != nil {
			t.Fatal(err)
		}
	}
	// Arrival order and duplicate sends must not turn a recovered error into a drop.
	add("a", 6, "complete", "ok", "-", time.Minute)
	add("a", 1, "download", "fail", "D304", time.Minute)
	add("a", 1, "download", "fail", "D304", time.Minute)
	add("a", 3, "download", "ok", "-", time.Minute)
	add("a", 7, "open", "leave", "-", time.Minute)
	add("b", 2, "backup", "progress", "-", time.Hour*2)
	add("c", 3, "sent", "ok", "-", time.Hour*2)
	add("d", 1, "connect", "cancel", "-", time.Minute)
	add("e", 1, "staging", "fail", "D401", time.Minute)
	add("e", 2, "report", "ok", "-", time.Minute)
	add("f", 1, "download", "pause", "-", time.Hour*2)
	add("g", 2, "ready", "ok", "-", time.Minute)
	add("g", 3, "ready", "leave", "-", time.Minute)
	add("h", 3, "ready", "ok", "-", time.Minute)
	add("i", 5, "download", "progress", "-", time.Minute*40)
	var out bytes.Buffer
	if err := flowCLI(s.dir, []string{"funnel", "android"}, &out, now); err != nil {
		t.Fatal(err)
	}
	for _, part := range []string{"1 个编号，9 次流程", "已复核安装 1", "待复核 1", "主动取消 1", "失败 1", "已暂停 1", "离开页面或后台 1", "一小时无后续 1", "进行中 2", "download  3  1  1", "staging  1  0  1  1"} {
		if !strings.Contains(out.String(), part) {
			t.Fatal(part, out.String())
		}
	}
	out.Reset()
	if err := flowCLI(s.dir, []string{"flow", tag("run", "a")}, &out, now); err != nil ||
		strings.Count(out.String(), "D304") != 1 || strings.Index(out.String(), "#1") > strings.Index(out.String(), "#6") {
		t.Fatal("ordered timeline", err, out.String())
	}
	if flowCLI(s.dir, []string{"flow", "../bad"}, &out, now) == nil {
		t.Fatal("invalid flow lookup")
	}
}
