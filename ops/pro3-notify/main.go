package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
func run() error {
	if len(os.Args) != 1 {
		return errors.New("no arguments accepted")
	}
	c := settings()
	if err := c.validate(); err != nil {
		return err
	}
	dir := os.Getenv("STATE_DIRECTORY")
	if dir == "" {
		dir = "/var/lib/pro3-notify"
	}
	path := filepath.Join(dir, "delivery.json")
	lock, err := os.OpenFile(filepath.Join(dir, "lock"), os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return err
	}
	now := time.Now()
	l, err := readLedger(path, now)
	if err != nil {
		return err
	}
	persist := func() error { return saveLedger(path, l) }
	if err = persist(); err != nil {
		return err
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	// No transparent HTTP transport retries for providers without idempotency.
	transport.DisableKeepAlives = true
	deliver := sendVia(c, transport)
	if os.Getenv("PRO3_TEST") == "once" && c.provider != "queue" {
		if err = l.smoke(ctx, now, c, deliver, persist); err != nil {
			return err
		}
	}
	fmt.Printf("ready mode=%s test=%s\n", c.provider, l.testStatus())
	// Refresh deadlines even if no new events arrive. Never run a second
	// sender in parallel, and never run network I/O in the web service.
	tick := time.NewTicker(30 * time.Second)
	defer tick.Stop()
	for {
		now = time.Now()
		runs, err := loadSessions("/run/pro3-notify-input", now)
		if err != nil {
			return err
		}
		if l.refresh(candidates(runs, now, l.Since), now) {
			if err = persist(); err != nil {
				return err
			}
			fmt.Printf("updated states=%v\n", l.stats())
		}
		if key, ok := l.next(c, now); ok && (l.Test == nil || l.Test.Status == string(accepted)) {
			if err = l.dispatch(ctx, key, now, c, deliver, persist); err != nil {
				return err
			}
		}
		select {
		case <-ctx.Done():
			return nil
		case <-tick.C:
		}
	}
}
func (l *ledger) testStatus() string {
	if l.Test == nil {
		return "not-requested"
	}
	return l.Test.Status
}
func (l *ledger) smoke(ctx context.Context, now time.Time, c config, send sender, persist func() error) error {
	if (l.Test != nil && !has(l.Test.Status, "rejected retryable")) || c.provider == "queue" {
		return nil
	}
	item := notice{Kind: "test", Event: event{At: now.UnixMilli()}}
	l.Test = &delivery{Item: item, First: now.UnixMilli(), Provider: c.provider, Attempt: 1, Last: now.UnixMilli(), Status: "inflight"}
	if err := persist(); err != nil {
		return err
	}
	l.Test.Status = string(send(ctx, item, stableKey(item)))
	return persist()
}
