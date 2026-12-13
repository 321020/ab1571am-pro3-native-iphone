package main

import (
	"crypto/rsa"
	"encoding/base32"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime/debug"
	"sort"
	"strings"
	"sync"
	"time"
)

const site = "https://www.helious.xyz"
const mirror = "https://pro3-firmware.seritacremaroje42.chatgpt.site"
const endpoint = "/pro3/api/report"
const state = "/var/lib/pro3diag"
const maxRecords = 10000
const retention = 7 * 24 * time.Hour

var alphabet = base32.NewEncoding("0123456789ABCDEFGHJKMNPQRSTVWXYZ").WithPadding(base32.NoPadding)
var zone = time.FixedZone("CST", 8*3600)
var full = errors.New("at capacity")

type storage struct {
	dir      string
	mu       sync.Mutex
	count    int
	programs int
	uploads  int
	key      *rsa.PublicKey
}

func (s *storage) purge(now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	files, err := os.ReadDir(s.dir)
	if err != nil {
		return err
	}
	s.count = 0
	for _, f := range files {
		if f.IsDir() || !goodID.MatchString(f.Name()) {
			continue
		}
		info, err := f.Info()
		if err != nil {
			continue
		}
		if now.Sub(info.ModTime()) >= retention-time.Minute {
			if os.Remove(filepath.Join(s.dir, f.Name())) == nil {
				continue
			}
		}
		s.count++
	}
	if err := s.sweepPrograms(files, now); err != nil {
		return err
	}
	return purgeFlows(s.dir, now)
}
func (s *storage) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("X-Content-Type-Options", "nosniff")
	if r.URL.Path == flowEndpoint && r.URL.RawQuery == "" {
		s.receiveFlow(w, r)
		return
	}
	if (r.URL.Path != endpoint && r.URL.Path != programEndpoint) || r.URL.RawQuery != "" {
		w.WriteHeader(404)
		return
	}
	if r.Header.Get("Origin") == "" {
		s.native(w, r)
		return
	}
	origin := r.Header.Get("Origin")
	if origin != site && origin != mirror {
		w.WriteHeader(403)
		return
	}
	h.Set("Vary", "Origin")
	h.Set("Access-Control-Allow-Origin", origin)
	if r.Method == "OPTIONS" {
		if r.Header.Get("Access-Control-Request-Method") != "POST" {
			w.WriteHeader(405)
			return
		}
		h.Set("Access-Control-Allow-Methods", "POST")
		h.Set("Access-Control-Allow-Headers", "Content-Type")
		h.Set("Access-Control-Max-Age", "600")
		w.WriteHeader(204)
		return
	}
	if r.Method != "POST" {
		w.WriteHeader(405)
		return
	}
	via := "main"
	if origin == mirror {
		via = "mirror"
	}
	if r.URL.Path == programEndpoint {
		s.upload(w, r, via)
		return
	}
	if r.Header.Get("Content-Type") != "application/json" || r.Header.Get("Content-Encoding") != "" {
		w.WriteHeader(415)
		return
	}
	s.receiveReport(w, r, via)
}

func (s *storage) receiveReport(w http.ResponseWriter, r *http.Request, via string) {
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxRequest))
	if err != nil {
		w.WriteHeader(413)
		return
	}
	if via == "ios" {
		raw, err = normalizeIOS(raw)
		if err != nil {
			w.WriteHeader(400)
			return
		}
	}
	handleCase(s, w, via, raw)
}

func serve() error {
	debug.SetMemoryLimit(44 << 20)
	if os.Getenv("LISTEN_FDS") != "1" || os.Getenv("LISTEN_PID") != fmt.Sprint(os.Getpid()) {
		return errors.New("requires socket activation")
	}
	socket := os.NewFile(3, "diagnostics")
	l, err := net.FileListener(socket)
	socket.Close()
	if err != nil {
		return err
	}
	if l.Addr().Network() != "unix" {
		return errors.New("local socket only")
	}
	key, err := publicKey()
	if err != nil {
		return err
	}
	s := &storage{dir: state, key: key}
	if err = s.purge(time.Now()); err != nil {
		return err
	}
	go func() {
		for now := range time.Tick(time.Minute) {
			if err := s.purge(now); err != nil {
				log.Print("retention check failed")
			}
		}
	}()
	server := http.Server{Handler: s, MaxHeaderBytes: 4096, ReadHeaderTimeout: 3 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 45 * time.Second, IdleTimeout: 8 * time.Second, ErrorLog: log.New(io.Discard, "", 0)}
	return server.Serve(l)
}
func normalized(input string) string { return strings.ReplaceAll(strings.ToUpper(input), "-", "") }
func grouped(id string) string       { return id[0:4] + "-" + id[4:8] + "-" + id[8:12] + "-" + id[12:16] }
func load(dir, code string) (Saved, error) {
	var s Saved
	if !goodID.MatchString(code) {
		return s, bad
	}
	file := filepath.Join(dir, code)
	stat, err := os.Lstat(file)
	if err != nil || !stat.Mode().IsRegular() || stat.Size() > maxStored {
		return s, bad
	}
	raw, err := os.ReadFile(file)
	if err != nil || json.Unmarshal(raw, &s) != nil || time.Since(time.Unix(s.Time, 0)) >= retention {
		return Saved{}, bad
	}
	data, err := json.Marshal(s.Payload)
	if err != nil {
		return Saved{}, bad
	}
	if _, err = decode(data); err != nil {
		return Saved{}, bad
	}
	return s, nil
}
func brief(code string, r Saved) {
	p := r.Payload
	fmt.Printf("%s  %s  %s  %s  %s/%s  %s  %s  %s  %d%%\n",
		time.Unix(r.Time, 0).In(zone).Format("01-02 15:04:05"), grouped(code), caseLabel(r), p.Issue, r.Origin, p.Source, p.Step, p.Mode, family(p.A.MCU), p.Percent)
}
func lookup(dir string, args []string) error {
	if len(args) == 0 {
		args = []string{"recent"}
	}
	if len(args) == 1 && (args[0] == "recent" || args[0] == "stats" || args[0] == "inbox") {
		type pair struct {
			id string
			s  Saved
		}
		files, err := os.ReadDir(dir)
		if err != nil {
			return err
		}
		counts := map[string]int{}
		var rows []pair
		for _, file := range files {
			if !goodID.MatchString(file.Name()) {
				continue
			}
			v, err := load(dir, file.Name())
			if err != nil {
				continue
			}
			if args[0] == "inbox" && v.Status != "received" {
				continue
			}
			counts[v.Payload.Issue]++
			rows = append(rows, pair{file.Name(), v})
		}
		fmt.Printf("近 7 天 %d 份记录。时间为北京时间。\n", len(rows))
		if args[0] == "stats" {
			fmt.Println(counts)
			return nil
		}
		sort.Slice(rows, func(i, j int) bool { return rows[i].s.Time > rows[j].s.Time })
		if len(rows) > 30 {
			rows = rows[:30]
		}
		for _, r := range rows {
			brief(r.id, r.s)
		}
		return nil
	}
	cmd := "show"
	if len(args) == 2 {
		cmd = args[0]
		args = args[1:]
	}
	if len(args) != 1 || !one(cmd, "show explain json done delete verify-program program-archive") {
		return errors.New("usage: pro3-diag [recent|inbox|stats|CODE|explain CODE|verify-program CODE|program-archive CODE|json CODE|done CODE|delete CODE]")
	}
	code := normalized(args[0])
	r, err := load(dir, code)
	if err != nil {
		return errors.New("排障码无效、记录不存在或已过期")
	}
	if cmd == "delete" {
		if err := os.Remove(filepath.Join(dir, code)); err != nil {
			return err
		}
		err := os.Remove(programPath(dir, code))
		if err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	}
	if cmd == "verify-program" || cmd == "program-archive" {
		return verifyProgramCLI(dir, code, r, cmd == "program-archive")
	}
	if cmd == "done" {
		r.Status = "done"
		return writeCase(dir, code, r, true)
	}
	if cmd == "json" {
		r.Contact = ""
		r.TicketHash = ""
		r.ProgramProof = ""
		return json.NewEncoder(os.Stdout).Encode(r)
	}
	brief(code, r)
	if x := r.Payload.Extra; x != nil && x.Run != "" {
		fmt.Println("关联流程", tag("run", x.Run))
	}
	if cmd == "show" && r.Contact != "" {
		contact, err := openContact(code, r.Contact)
		if err != nil {
			return errors.New("联系方式解密失败，请检查服务端私钥权限")
		}
		fmt.Println("联系方式", contact)
	}
	p := r.Payload
	fmt.Printf("版本 v%d  %s/%s  目标 %s  指令 %s  历时 %d 秒  已生成备份或读取 ZIP %t\n", p.Web, p.Platform, p.Browser, p.Target, p.Command, p.Seconds, p.ZIP)
	fmt.Printf("型号 %s  接口版本 %s  构建 %s  SDK %s\n", p.Model, p.Version, p.Build, p.SDK)
	fmt.Printf("0x087f8300 抽样 %s  双耳记录 %s\n", p.Sample, p.Binding)
	for i, e := range []Ear{p.A, p.B} {
		status := "-"
		level := "-"
		if e.State >= 0 {
			status = fmt.Sprintf("0x%04X", e.State)
		}
		if e.Level >= 0 {
			level = fmt.Sprintf("%d%%", e.Level)
		}
		fmt.Printf("%s 电量 %s  状态 %s  FC04/FB03/FB00 %s  记录偏移 %v\n", []string{"连接耳", "另一耳"}[i], level, status, strings.Join(e.Keys[:], "/"), e.Offsets)
		fmt.Printf("  MCU %s  引导 %s  DSP %s\n", short(e.MCU), short(e.Boot), short(e.DSP))
	}
	fmt.Println(stepsString(p))
	fmt.Println("根据客户端记录回放检查，仅反映当时观测")
	for _, line := range replay(p) {
		fmt.Println(" ·", line)
	}
	if message := programSummary(dir, code, r); message != "" {
		fmt.Println(message)
	}
	timeline(p)
	return nil
}
func main() {
	var err error
	if len(os.Args) == 2 && os.Args[1] == "serve" {
		err = serve()
	} else if len(os.Args) >= 2 && one(os.Args[1], "flows flow funnel") {
		err = flowCLI(state, os.Args[1:], os.Stdout, time.Now())
	} else {
		err = lookup(state, os.Args[1:])
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
