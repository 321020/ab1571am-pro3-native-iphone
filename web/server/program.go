// Optional support-only program copies. These are never served over HTTP
// or passed to an updater. The HTTP service can encrypt but cannot decrypt.
package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const programEndpoint = "/pro3/api/firmware"
const maxProgram = 0x5ca000
const maxProgramFiles = 128
const programMagic = "P3PROG01"
const suffix = ".program"
const uploadPrefix = 64

// Fixed-size transport metadata only. Never ingest headers, URLs or exception text.
type Transfer struct {
	Bytes   int    `json:"bytes"`
	Tries   int    `json:"tries"`
	Resumes int    `json:"resumes"`
	MS      int    `json:"ms"`
	Idle    int    `json:"idle"`
	Status  int    `json:"status"`
	Reason  string `json:"reason"`
}

func (t Transfer) valid() bool {
	return in(t.Bytes, 0, 2355200) && in(t.Tries, 1, 4) && in(t.Resumes, 0, t.Tries) &&
		in(t.MS, 0, 86400000) && in(t.Idle, 0, t.MS) && (t.Status == 0 || in(t.Status, 100, 599)) &&
		one(t.Reason, "- idle network http url length range content short")
}

type Extra struct {
	Consent    string     `json:"consent"`
	Connection string     `json:"connection"`
	Routes     int        `json:"routes"`
	Relation   [2]string  `json:"relation"`
	Retired    [2][2]int  `json:"retired"`
	Match      string     `json:"match"`
	Info       *[2]string `json:"info,omitempty"`
	Transfer   *Transfer  `json:"transfer,omitempty"`
	Run        string     `json:"run,omitempty"`
}

func (p Report) wantsProgram() bool {
	return in(p.Web, 12, 14) && p.Extra != nil && p.Extra.Consent == "program-v1"
}
func (p Report) validExtra() bool {
	if p.Web < 12 {
		return p.Extra == nil
	}
	e := p.Extra
	if !in(p.Web, 12, 14) || e == nil || !one(e.Consent, "none program-v1") || !one(e.Connection, "- picker reuse") ||
		!in(e.Routes, -1, 2) || !one(e.Match, "- ordered swapped same changed") {
		return false
	}
	if e.Run != "" && (p.Web != 14 || !randomID.MatchString(e.Run)) {
		return false
	}
	if e.Transfer != nil && (p.Web != 14 || !e.Transfer.valid()) {
		return false
	}
	if (p.Web >= 13) != (e.Info != nil) {
		return false
	}
	if e.Info != nil {
		for _, bits := range *e.Info {
			if bits != "-" && (len(bits) != 8 || strings.Trim(bits, "01") != "") {
				return false
			}
		}
	}
	for i, x := range e.Relation {
		if !one(x, "- same different") {
			return false
		}
		for _, v := range e.Retired[i] {
			if !in(v, -1, 2048) {
				return false
			}
		}
	}
	if !p.wantsProgram() {
		return true
	}
	if !p.ZIP || !one(p.Source, "web zip ios") || p.Model != "A3065" || p.A.MCU != p.B.MCU || one(p.Issue, "D000 D101") {
		return false
	}
	for _, v := range []Ear{p.A, p.B} {
		for _, s := range []string{v.Boot, v.DSP, v.MCU} {
			if len(s) != 64 || !hash.MatchString(s) {
				return false
			}
		}
	}
	return true
}

// Fixed program partition sizes and ordering. The client cannot supply
// filenames, a range, offsets or a generic archive. Each of six regions must
// independently match the original report, even when transferred only once.
type programPart struct {
	role      int
	name      string
	off, size int
	sum       string
}

func parts(p Report) ([]programPart, int) {
	var out []programPart
	var size int
	for _, row := range []struct {
		name string
		n    int
		a, b string
	}{
		{"boot", 0x10000, p.A.Boot, p.B.Boot}, {"dsp", 0x1b6000, p.A.DSP, p.B.DSP}, {"mcu", 0x23e000, p.A.MCU, p.B.MCU},
	} {
		at := size
		out = append(out, programPart{0, row.name, at, row.n, row.a})
		size += row.n
		if row.a != row.b {
			at = size
			size += row.n
		}
		out = append(out, programPart{1, row.name, at, row.n, row.b})
	}
	return out, size
}
func verifyParts(p Report, b []byte) error {
	if !p.wantsProgram() || !p.validExtra() {
		return bad
	}
	all, size := parts(p)
	if len(b) != size || size > maxProgram {
		return bad
	}
	for _, v := range all {
		region := b[v.off : v.off+v.size]
		if region[0] == 0 || region[0] == 255 {
			blank := true
			for _, b := range region {
				if b != region[0] {
					blank = false
					break
				}
			}
			if blank {
				return bad
			}
		}
		sum := sha256.Sum256(region)
		if hex.EncodeToString(sum[:]) != v.sum {
			return bad
		}
	}
	return nil
}
func ticketProof(via, ticket string) string {
	v := sha256.Sum256([]byte("pro3-program-upload-v1/" + via + "/" + ticket))
	return hex.EncodeToString(v[:])
}
func authorized(row Saved, via, ticket string) bool {
	return row.Origin == via && row.Payload.wantsProgram() && row.Payload.validExtra() &&
		subtle.ConstantTimeCompare([]byte(row.ProgramProof), []byte(ticketProof(via, ticket))) == 1
}
func aad(code string, r Saved) []byte {
	msg, _ := json.Marshal(r.Payload)
	return []byte(fmt.Sprintf("pro3-program-v1/%s/%s/%d/%x", code, r.Origin, r.Time, sha256.Sum256(msg)))
}
func gcm(key []byte) (cipher.AEAD, error) {
	a, e := aes.NewCipher(key)
	if e != nil {
		return nil, e
	}
	return cipher.NewGCM(a)
}
func sealProgram(pub *rsa.PublicKey, code string, r Saved, b []byte) ([]byte, []byte, error) {
	if pub == nil || !goodID.MatchString(code) {
		return nil, nil, bad
	}
	key := make([]byte, 32)
	defer clear(key)
	if _, e := io.ReadFull(rand.Reader, key); e != nil {
		return nil, nil, e
	}
	ad := aad(code, r)
	wrapped, e := rsa.EncryptOAEP(sha256.New(), rand.Reader, pub, key, ad)
	if e != nil {
		return nil, nil, e
	}
	a, e := gcm(key)
	if e != nil {
		return nil, nil, e
	}
	nonce := make([]byte, a.NonceSize())
	if _, e := io.ReadFull(rand.Reader, nonce); e != nil {
		return nil, nil, e
	}
	sealed := a.Seal(b[:0], nonce, b, ad)
	dig := sha256.New()
	dig.Write(wrapped)
	dig.Write(nonce)
	dig.Write(sealed)
	header := append([]byte(programMagic), dig.Sum(nil)...)
	header = append(header, wrapped...)
	header = append(header, nonce...)
	return header, sealed, nil
}
func fileBytes(pub *rsa.PublicKey, r Saved) int64 {
	_, size := parts(r.Payload)
	return int64(len(programMagic) + 32 + pub.Size() + 12 + size + 16)
}
func programPath(dir, code string) string { return filepath.Join(dir, code+suffix) }

// Re-read the stored envelope, including on retries, before acknowledging it.
func intact(path string, expected int64) bool {
	s, e := os.Lstat(path)
	if e != nil || !s.Mode().IsRegular() || s.Mode().Perm() != 0600 || s.Size() != expected {
		return false
	}
	f, e := os.Open(path)
	if e != nil {
		return false
	}
	defer f.Close()
	head := make([]byte, len(programMagic)+32)
	if _, e = io.ReadFull(f, head); e != nil || !bytes.Equal(head[:len(programMagic)], []byte(programMagic)) {
		return false
	}
	h := sha256.New()
	n, e := io.Copy(h, f)
	return e == nil && n+int64(len(head)) == expected && bytes.Equal(h.Sum(nil), head[len(programMagic):])
}
func unsealProgram(sk *rsa.PrivateKey, dir, code string, r Saved) ([]byte, error) {
	if sk == nil || !goodID.MatchString(code) || !r.Payload.wantsProgram() || !r.Payload.validExtra() {
		return nil, bad
	}
	path := programPath(dir, code)
	size := fileBytes(&sk.PublicKey, r)
	if !intact(path, size) {
		return nil, bad
	}
	raw, e := os.ReadFile(path)
	if e != nil || int64(len(raw)) != size {
		return nil, bad
	}
	data := raw[len(programMagic)+32:]
	ad := aad(code, r)
	key, e := rsa.DecryptOAEP(sha256.New(), rand.Reader, sk, data[:sk.Size()], ad)
	if e != nil {
		return nil, bad
	}
	defer clear(key)
	a, e := gcm(key)
	if e != nil {
		return nil, e
	}
	data = data[sk.Size():]
	buf := data[a.NonceSize():]
	b, e := a.Open(buf[:0], data[:a.NonceSize()], buf, ad)
	if e != nil || verifyParts(r.Payload, b) != nil {
		return nil, bad
	}
	return b, nil
}
func spaceOK(dir string) bool {
	var info syscall.Statfs_t
	return syscall.Statfs(dir, &info) == nil && uint64(info.Bavail)*uint64(info.Bsize) > 1024*1024*1024
}
func (s *storage) saveProgram(id string, r Saved, head, body []byte) error {
	path := programPath(s.dir, id)
	size := fileBytes(s.key, r)
	s.mu.Lock()
	defer s.mu.Unlock()
	fresh, e := load(s.dir, id)
	if e != nil || fresh.ProgramProof != r.ProgramProof || !bytes.Equal(aad(id, r), aad(id, fresh)) {
		return bad
	}
	if _, e := os.Lstat(path); e == nil {
		if intact(path, size) {
			return nil
		}
		return bad
	} else if !os.IsNotExist(e) {
		return e
	}
	if s.programs >= maxProgramFiles || !spaceOK(s.dir) {
		return full
	}
	f, e := os.CreateTemp(s.dir, ".pending-program-")
	if e != nil {
		return e
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	defer f.Close()
	if _, e = f.Write(head); e != nil {
		return e
	}
	if _, e = f.Write(body); e != nil {
		return e
	}
	stamp := time.Unix(r.Time, 0)
	if e = os.Chtimes(tmp, stamp, stamp); e != nil {
		return e
	}
	if e = f.Sync(); e != nil {
		return e
	}
	if e = f.Close(); e != nil {
		return e
	}
	if !intact(tmp, size) {
		return bad
	}
	if e = os.Link(tmp, path); e != nil {
		return e
	}
	s.programs++
	if d, e := os.Open(s.dir); e == nil {
		defer d.Close()
		return d.Sync()
	} else {
		return e
	}
}

func (s *storage) upload(w http.ResponseWriter, r *http.Request, via string) {
	mime := "application/octet-stream"
	if via == "ios" {
		mime = iosProgram
	}
	if r.Header.Get("Content-Type") != mime || r.Header.Get("Content-Encoding") != "" {
		w.WriteHeader(415)
		return
	}
	if r.ContentLength > maxProgram+uploadPrefix {
		w.WriteHeader(413)
		return
	}
	if r.ContentLength >= 0 && r.ContentLength < 0x404000+uploadPrefix {
		w.WriteHeader(400)
		return
	}
	s.mu.Lock()
	if s.uploads >= 2 || s.key == nil {
		s.mu.Unlock()
		w.WriteHeader(503)
		return
	}
	s.uploads++
	s.mu.Unlock()
	defer func() { s.mu.Lock(); s.uploads--; s.mu.Unlock() }()
	ctl := http.NewResponseController(w)
	// The long body allowance applies only after the matching ticket is verified.
	_ = ctl.SetReadDeadline(time.Now().Add(60 * time.Second))
	_ = ctl.SetWriteDeadline(time.Now().Add(21*time.Minute + 30*time.Second))
	body := http.MaxBytesReader(w, r.Body, maxProgram+uploadPrefix)
	var secret [uploadPrefix]byte
	if _, e := io.ReadFull(body, secret[:]); e != nil || !hash.Match(secret[:]) {
		w.WriteHeader(400)
		return
	}
	ticket := string(secret[:])
	id, _ := identity(via, ticket, "")
	rec, e := load(s.dir, id)
	if e != nil || !authorized(rec, via, ticket) {
		w.WriteHeader(403)
		return
	}
	_ = ctl.SetReadDeadline(time.Now().Add(21 * time.Minute))
	_, n := parts(rec.Payload)
	if n > maxProgram || (r.ContentLength >= 0 && int(r.ContentLength) != n+uploadPrefix) {
		w.WriteHeader(400)
		return
	}
	buf := make([]byte, n, n+16)
	defer clear(buf)
	var more [1]byte
	if _, e = io.ReadFull(body, buf); e != nil {
		w.WriteHeader(400)
		return
	}
	if _, e = io.ReadFull(body, more[:]); e != io.EOF || verifyParts(rec.Payload, buf) != nil {
		w.WriteHeader(422)
		return
	}
	sum := sha256.Sum256(buf)
	head, sealed, e := sealProgram(s.key, id, rec, buf)
	if e != nil || s.saveProgram(id, rec, head, sealed) != nil {
		w.WriteHeader(503)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(201)
	fmt.Fprintf(w, `{"firmware":"verified","bytes":%d,"sha256":"%x"}`, n, sum)
}

// The retention clock is that of the contact, never extended by a late
// upload, retry, lookup, export or status change.
func (s *storage) sweepPrograms(files []os.DirEntry, now time.Time) error {
	s.programs = 0
	var err error
	for _, f := range files {
		name := f.Name()
		if f.IsDir() {
			continue
		}
		file := filepath.Join(s.dir, name)
		if strings.HasPrefix(name, ".pending-program-") {
			// saveProgram also holds the same mutex
			if e := os.Remove(file); e != nil && !os.IsNotExist(e) {
				err = e
			}
			continue
		}
		if !strings.HasSuffix(name, suffix) {
			continue
		}
		code := strings.TrimSuffix(name, suffix)
		if !goodID.MatchString(code) {
			continue
		}
		info, e := f.Info()
		parent, pErr := os.Lstat(filepath.Join(s.dir, code))
		if os.IsNotExist(pErr) || (pErr == nil && now.Sub(parent.ModTime()) >= retention-time.Minute) ||
			(e == nil && now.Sub(info.ModTime()) >= retention-time.Minute) {
			if e := os.Remove(file); e == nil || os.IsNotExist(e) {
				continue
			} else {
				err = e
			}
		}
		s.programs++
	}
	return err
}
func programSummary(dir, id string, r Saved) string {
	if !r.Payload.wantsProgram() {
		return ""
	}
	s, e := os.Lstat(programPath(dir, id))
	if e != nil || !s.Mode().IsRegular() {
		return "已同意附带程序，附件尚未确认收到"
	}
	_, size := parts(r.Payload)
	return fmt.Sprintf("已接收加密程序附件，共 %d 字节去重数据，使用 -VerifyFirmware 复核", size)
}
func pairingSummary(p Report) []string {
	x := p.Extra
	if x == nil {
		return nil
	}
	var out []string
	if x.Connection != "-" {
		via := map[string]string{"picker": "系统选择", "reuse": "重新使用已授权设备"}[x.Connection]
		peer := "尚未确认转发连接"
		if x.Routes >= 0 {
			peer = []string{"未发现另一耳", "发现唯一另一耳", "发现多个转发目标"}[x.Routes]
		}
		out = append(out, fmt.Sprintf("本次连接由%s打开，%s。", via, peer))
	}
	for i, m := range x.Relation {
		if m == "-" && x.Retired[0][i] < 0 && x.Retired[1][i] < 0 {
			continue
		}
		cmp := map[string]string{"-": "未能比较", "different": "不同", "same": "相同"}[m]
		out = append(out, fmt.Sprintf("第 %d 项双耳识别记录%s，非当前记录数 %d / %d。", i+1, cmp, x.Retired[0][i], x.Retired[1][i]))
	}
	if x.Match != "-" {
		result := map[string]string{"ordered": "与备份顺序一致", "swapped": "与备份相比顺序互换", "same": "两耳结果相同，无法区分", "changed": "与备份不一致"}[x.Match]
		out = append(out, "双耳比对"+result+"。")
	}
	return out
}

func verifyProgramCLI(dir, id string, r Saved, export bool) error {
	if !r.Payload.wantsProgram() {
		return errors.New("本次反馈没有授权上传程序附件")
	}
	key, e := privateKey()
	if e != nil {
		return errors.New("无法使用离线解密密钥")
	}
	b, e := unsealProgram(key, dir, id, r)
	if e != nil {
		return errors.New("程序附件未收到、已清理或未通过完整性验证")
	}
	defer clear(b)
	if export {
		return exportPrograms(os.Stdout, r.Payload, b)
	}
	all, n := parts(r.Payload)
	fmt.Printf("已验证双耳 6 个程序分区，去重后 %d 字节。\n", n)
	for _, v := range all {
		fmt.Printf("%s %s %d 字节 SHA-256 %s\n", ear(v.role), v.name, v.size, v.sum)
	}
	for _, line := range pairingSummary(r.Payload) {
		fmt.Println(line)
	}
	return nil
}
