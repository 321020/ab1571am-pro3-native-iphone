package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

var clock = time.Date(2026, 12, 13, 22, 14, 0, 0, time.UTC)

func sample(seq int, step, status string, ago time.Duration) event {
	e := event{At: clock.Add(-ago).UnixMilli(), Actor: "0123456789abcdef", Run: "0123456789abcd01", Client: "android", Seq: seq, Step: step, Result: status, Target: "popup", Percent: 40, V: 1, Code: "-"}
	if status == "ok" {
		e.Percent = 100
	}
	if status == "fail" {
		e.Code = "D304"
	}
	return e
}
func sequence(rows ...event) session {
	var s session
	for _, e := range rows {
		s.add(e)
	}
	return s
}
func outcome(s session, at time.Time) string {
	n, ok := s.decide(at, clock.Add(-5*time.Hour).UnixMilli())
	if !ok {
		return ""
	}
	return n.Kind
}
func TestClassification(t *testing.T) {
	open := sample(1, "open", "ok", 2*time.Hour)
	begun := sample(2, "connect", "start", time.Hour)
	table := []struct {
		step, status string
		age          time.Duration
		want         string
	}{
		{"open", "ok", 4 * time.Hour, ""}, {"choose", "ok", time.Hour, ""}, {"ready", "ok", 2 * time.Hour, ""},
		{"confirm", "start", time.Hour, ""}, {"prepared", "ok", time.Hour, ""}, {"staged", "ok", time.Hour, ""},
		{"backup", "cancel", 2 * time.Hour, ""}, {"download", "pause", 2 * time.Hour, ""},
		{"save", "ok", 2 * time.Hour, ""}, {"connect", "start", 2 * time.Hour, ""}, {"committing", "start", time.Hour, "idle"},
		{"download", "fail", 119 * time.Second, ""}, {"download", "fail", 2 * time.Minute, "failed"},
		{"staging", "progress", 14 * time.Minute, ""}, {"download", "progress", 15 * time.Minute, "idle"},
		{"backup", "start", 15 * time.Minute, "idle"}, {"reboot", "start", 15 * time.Minute, "idle"},
		{"second", "start", time.Hour, "idle"}, {"sent", "wait", 29 * time.Minute, ""}, {"sent", "wait", time.Hour, "pending"},
		{"complete", "ok", time.Hour, ""}, {"sent", "ok", time.Minute, ""}, {"report", "ok", time.Hour, ""},
	}
	for _, c := range table {
		s := sequence(open, begun, sample(3, c.step, c.status, c.age))
		if got := outcome(s, clock); got != c.want {
			t.Errorf("%s %s %v got=%q", c.step, c.status, c.age, got)
		}
	}
}
func TestNoFalseAlarms(t *testing.T) {
	start := sample(2, "download", "start", 2*time.Hour)
	fail := sample(3, "download", "fail", time.Hour)
	for _, end := range []event{sample(5, "download", "ok", time.Second), sample(5, "download", "cancel", time.Hour), sample(5, "download", "pause", time.Hour), sample(5, "download", "progress", time.Second)} {
		if got := outcome(sequence(end, fail, start), clock); got != "" {
			t.Errorf("recovered failure: %s", got)
		}
	}
	if got := outcome(sequence(start, sample(3, "download", "leave", time.Hour)), clock); got != "" {
		t.Fatal("background")
	}
	if got := outcome(sequence(start, fail, sample(4, "report", "ok", time.Second), sample(5, "attachment", "fail", time.Second)), clock); got != "failed" {
		t.Fatal("support hid failure")
	}
	if got := outcome(sequence(start, fail, sample(4, "download", "leave", time.Minute)), clock); got != "failed" {
		t.Fatal("exiting after error")
	}
	if got := outcome(sequence(start, sample(4, "save", "ok", time.Hour)), clock); got != "idle" {
		t.Fatal("concurrent zip")
	}
	test := fail
	test.Code = "D101"
	if outcome(sequence(start, test), clock) != "" {
		t.Fatal("user cancellation")
	}
	if _, ok := sequence(start, fail).decide(clock, clock.UnixMilli()); ok {
		t.Fatal("pre-deploy failure")
	}
	test = fail
	test.Client = "ios"
	if outcome(sequence(start, test), clock) != "" {
		t.Fatal("client collision")
	}
	test = fail
	test.Actor = "fedcba9876543210"
	if outcome(sequence(start, test), clock) != "" {
		t.Fatal("actor collision")
	}
}
func TestSuccessRequiresReviewAndSurvivesReordering(t *testing.T) {
	end := sample(10, "complete", "ok", 30*time.Second)
	verify := sample(9, "reboot", "ok", 30*time.Second)
	before := sample(5, "sent", "wait", time.Hour)
	if got := outcome(sequence(end, before, verify, end), clock); got != "complete" {
		t.Fatal(got)
	}
	if outcome(sequence(end, before), clock) != "" {
		t.Fatal("missing evidence")
	}
	end.Percent = 99
	if outcome(sequence(verify, end), clock) != "" {
		t.Fatal("partial progress")
	}
}
func TestStrictIngestAndRealEventFormat(t *testing.T) {
	dir := t.TempDir()
	f := filepath.Join(dir, clock.Format("2006010215")+".jsonl")
	a := sample(4, "download", "start", 7*time.Minute)
	b := sample(5, "download", "fail", 3*time.Minute)
	in := []byte("not-json\n")
	for _, e := range []event{a, b, b} {
		raw, _ := json.Marshal(e)
		in = append(in, raw...)
		in = append(in, 10)
	}
	for _, bad := range []func(*event){
		func(e *event) { e.Run = "email@example.invalid" }, func(e *event) { e.Client = "\nBcc:someone@example.invalid" },
		func(e *event) { e.At = clock.Add(-25 * time.Hour).UnixMilli() }, func(e *event) { e.At = clock.Add(time.Hour).UnixMilli() },
		func(e *event) { e.Code = "secret" }, func(e *event) { e.Step = "key" }, func(e *event) { e.Percent = 101 }, func(e *event) { e.Target = "arbitrary" },
	} {
		x := a
		x.Seq = 9
		bad(&x)
		raw, _ := json.Marshal(x)
		in = append(in, raw...)
		in = append(in, 10)
	}
	if err := os.WriteFile(f, in, 0600); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(dir, "unrelated-case"), []byte("unused"), 0600)
	runs, err := loadSessions(dir, clock)
	if err != nil || len(runs) != 1 {
		t.Fatal("input", err)
	}
	c := candidates(runs, clock, clock.Add(-time.Hour).UnixMilli())
	if len(c) != 1 || c[0].Kind != "failed" || c[0].Event.Seq != 5 {
		t.Fatal("unexpected summary")
	}
}
func TestDeduplicationRecoveryAndRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ledger.json")
	l, err := readLedger(path, clock.Add(-time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	save := func() error { return saveLedger(path, l) }
	n := notice{"failed", sample(3, "download", "fail", 3*time.Minute)}
	if !l.refresh([]notice{n}, clock) || len(l.Entries) != 1 {
		t.Fatal("not queued")
	}
	if _, ok := l.next(config{provider: "queue"}, clock); ok {
		t.Fatal("delivery not configured")
	}
	if !l.refresh(nil, clock) || len(l.Entries) != 0 {
		t.Fatal("stale queue item")
	}
	l.refresh([]notice{n}, clock)
	count := 0
	send := func(ctx context.Context, e notice, k string) result { count++; return accepted }
	c := config{provider: "resend"}
	k, ok := l.next(c, clock)
	if !ok {
		t.Fatal("ready")
	}
	if err = l.dispatch(context.Background(), k, clock, c, send, save); err != nil {
		t.Fatal(err)
	}
	l, err = readLedger(path, clock)
	if err != nil {
		t.Fatal(err)
	}
	l.refresh([]notice{{"idle", sample(4, "staging", "progress", time.Hour)}}, clock)
	if _, ok = l.next(c, clock.Add(time.Hour)); ok {
		t.Fatal("duplicate stall")
	}
	done := notice{"complete", sample(8, "complete", "ok", time.Minute)}
	l.refresh([]notice{done}, clock)
	k, ok = l.next(c, clock)
	if !ok {
		t.Fatal("completion missing")
	}
	l.dispatch(context.Background(), k, clock, c, send, save)
	if count != 2 {
		t.Fatal(count)
	}
	l.refresh(nil, clock.Add(8*24*time.Hour))
	if len(l.Entries) != 0 {
		t.Fatal("retention")
	}
}
func TestUnknownReceiptStopsWhenProgressResumes(t *testing.T) {
	n := notice{"idle", sample(5, "download", "progress", 20*time.Minute)}
	l := &ledger{Entries: map[string]delivery{n.key(): {Item: n, First: clock.UnixMilli(), Provider: "resend", Attempt: 1, Status: "unknown"}}}
	if !l.refresh(nil, clock) {
		t.Fatal("unknown acknowledgement stayed live")
	}
	if _, ok := l.next(testConfig(), clock.Add(time.Minute)); ok {
		t.Fatal("stale retry")
	}
}
func TestRateLimit(t *testing.T) {
	l := &ledger{Entries: map[string]delivery{}}
	for i := 0; i < 13; i++ {
		l.Entries[fmt.Sprint(i)] = delivery{Attempt: 1, Last: clock.UnixMilli(), Status: "accepted"}
	}
	l.Entries["next"] = delivery{First: clock.UnixMilli(), Status: "queued"}
	if _, ok := l.next(config{provider: "resend"}, clock); ok {
		t.Fatal("burst")
	}
	if _, ok := l.next(config{provider: "resend"}, clock.Add(61*time.Minute)); !ok {
		t.Fatal("permanent block")
	}
}
