package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"sort"
	"strings"
	"testing"
)

// Use the public browser serializer with non-device inputs. This also checks
// strict JSON ordering and type compatibility without shipping support cases.
var synthetic map[string]json.RawMessage

func TestMain(m *testing.M) {
	cmd := exec.Command("node", "../tests/support-cases.mjs")
	cmd.Stderr = os.Stderr
	raw, err := cmd.Output()
	if err != nil {
		fmt.Fprintln(os.Stderr, "Generating synthetic samples requires Node.js 22.22 or 24.", err)
		os.Exit(1)
	}
	if err = json.Unmarshal(raw, &synthetic); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(m.Run())
}
func caseNames(prefix string) []string {
	var files []string
	for file := range synthetic {
		if strings.HasPrefix(file, prefix) {
			files = append(files, file)
		}
	}
	sort.Strings(files)
	return files
}
func caseData(t *testing.T, name string) []byte {
	t.Helper()
	b, ok := synthetic[name]
	if !ok {
		t.Fatal("unknown synthetic fixture", name)
	}
	return b
}
