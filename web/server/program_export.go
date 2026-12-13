package main

import (
	"archive/zip"
	"io"
)

// Owner-only command on the host. Never exposed via HTTP. The output is
// streamed for private diagnosis and is intentionally not a restore ZIP.
func exportPrograms(w io.Writer, p Report, b []byte) error {
	if verifyParts(p, b) != nil {
		return bad
	}
	out := zip.NewWriter(w)
	list, _ := parts(p)
	for _, v := range list {
		name := []string{"connected/", "peer/"}[v.role] + v.name + ".bin"
		f, e := out.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store})
		if e != nil {
			return e
		}
		if _, e = f.Write(b[v.off : v.off+v.size]); e != nil {
			return e
		}
	}
	return out.Close()
}
