package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"
)

type delivery struct {
	Item     notice `json:"item"`
	First    int64  `json:"first"`
	Next     int64  `json:"next,omitempty"`
	Attempt  int    `json:"attempt,omitempty"`
	Last     int64  `json:"last,omitempty"`
	Provider string `json:"provider,omitempty"`
	Status   string `json:"status"`
}
type ledger struct {
	Since   int64               `json:"since"`
	Entries map[string]delivery `json:"entries"`
	Test    *delivery           `json:"test,omitempty"`
}

func readLedger(path string, now time.Time) (*ledger, error) {
	b, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return &ledger{Since: now.UnixMilli(), Entries: map[string]delivery{}}, nil
	}
	if err != nil {
		return nil, err
	}
	var l ledger
	if json.Unmarshal(b, &l) != nil || l.Entries == nil || l.Since <= 0 {
		return nil, fmt.Errorf("invalid alert ledger")
	}
	for k, d := range l.Entries {
		if d.Item.key() != k || !d.Item.Event.valid() || !has(d.Item.Kind, "complete idle failed pending") {
			return nil, fmt.Errorf("invalid alert entry")
		}
	}
	return &l, nil
}
func saveLedger(path string, l *ledger) error {
	b, err := json.Marshal(l)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".pending-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(b); err == nil {
		err = f.Sync()
	}
	if e := f.Close(); err == nil {
		err = e
	}
	if err != nil {
		return err
	}
	if err = os.Rename(f.Name(), path); err != nil {
		return err
	}
	dir, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

// Suppress stale stalls if progress resumed while the transport was unavailable.
// An already accepted stall is never sent again. A later success is independent.
func (l *ledger) refresh(all []notice, now time.Time) bool {
	changed := false
	current := map[string]bool{}
	for _, n := range all {
		key := n.key()
		current[key] = true
		d, found := l.Entries[key]
		if !found || d.Attempt == 0 && d.Item.Event.Seq != n.Event.Seq {
			l.Entries[key] = delivery{Item: n, First: now.UnixMilli(), Status: "queued"}
			changed = true
		}
	}
	for key, d := range l.Entries {
		if now.Sub(time.UnixMilli(d.Item.Event.At)) >= 7*24*time.Hour || !current[key] && d.Attempt == 0 {
			delete(l.Entries, key)
			changed = true
			continue
		}
		if !current[key] && has(d.Status, "queued inflight retryable unknown") {
			d.Status = "resolved"
			l.Entries[key] = d
			changed = true
		}
	}
	return changed
}
func (l *ledger) next(c config, now time.Time) (string, bool) {
	if c.provider == "queue" {
		return "", false
	}
	var ready []string
	hour, day := 0, 0
	for key, d := range l.Entries {
		if d.Attempt > 0 {
			age := now.Sub(time.UnixMilli(d.Last))
			if age < time.Hour {
				hour++
			}
			if age < 24*time.Hour {
				day++
			}
		}
		if d.Next > now.UnixMilli() || d.Attempt >= 5 || now.Sub(time.UnixMilli(d.First)) >= 23*time.Hour {
			continue
		}
		if d.Provider != "" && d.Provider != c.provider {
			continue
		}
		if d.Status == "queued" || d.Status == "retryable" || c.provider == "resend" && has(d.Status, "inflight unknown") {
			ready = append(ready, key)
		}
	}
	// A single public flow endpoint must not turn into an unlimited mail relay.
	if hour >= 12 || day >= 48 || len(ready) == 0 {
		return "", false
	}
	sort.Slice(ready, func(i, j int) bool {
		a, b := l.Entries[ready[i]], l.Entries[ready[j]]
		if a.Last != b.Last {
			return a.Last < b.Last
		}
		if a.First != b.First {
			return a.First < b.First
		}
		return ready[i] < ready[j]
	})
	return ready[0], true
}
func (l *ledger) dispatch(ctx context.Context, key string, now time.Time, c config, send sender, persist func() error) error {
	d := l.Entries[key]
	d.Status = "inflight"
	d.Attempt++
	d.Last = now.UnixMilli()
	d.Provider = c.provider
	delay := []time.Duration{time.Minute, 5 * time.Minute, 15 * time.Minute, time.Hour, 2 * time.Hour}
	d.Next = now.Add(delay[min(d.Attempt-1, len(delay)-1)]).UnixMilli()
	// Save the attempt before the network operation. Only a provider with an
	// idempotency contract can safely retry a request with an unknown receipt.
	l.Entries[key] = d
	if err := persist(); err != nil {
		return err
	}
	d.Status = string(send(ctx, d.Item, stableKey(d.Item)))
	l.Entries[key] = d
	fmt.Printf("kind=%s result=%s attempt=%d\n", d.Item.Kind, d.Status, d.Attempt)
	return persist()
}
func (l *ledger) stats() map[string]int {
	states := map[string]int{}
	for _, d := range l.Entries {
		states[d.Status]++
	}
	return states
}
