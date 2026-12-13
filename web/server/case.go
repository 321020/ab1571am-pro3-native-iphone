package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

func writeCase(dir, code string, r Saved, replace bool) error {
	b, err := json.Marshal(r)
	if err != nil || len(b) > maxStored || !goodID.MatchString(code) {
		return bad
	}
	final := filepath.Join(dir, code)
	f, err := os.CreateTemp(dir, ".pending-")
	if err != nil {
		return err
	}
	name := f.Name()
	defer os.Remove(name)
	defer f.Close()
	if _, err = f.Write(b); err != nil {
		return err
	}
	if replace {
		meta, err := os.Lstat(final)
		if err != nil || !meta.Mode().IsRegular() {
			return bad
		}
		stat, ok := meta.Sys().(*syscall.Stat_t)
		if !ok {
			return bad
		}
		if int(stat.Uid) != os.Geteuid() {
			if err = f.Chown(int(stat.Uid), int(stat.Gid)); err != nil {
				return err
			}
		}
	}
	start := time.Unix(r.Time, 0)
	if err = os.Chtimes(name, start, start); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	if replace {
		return os.Rename(name, final)
	}
	return os.Link(name, final)
}
