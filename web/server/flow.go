package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

const flowEndpoint = "/pro3/api/flow"
const flowIOS = "application/vnd.helious.pro3.ios-v1.flow+json"
const maxFlowHour = 512 * 1024
const flowSteps = "open choose connect model inspect hardware ready backup snapshot archive save import package download prepared confirm staging first switch second verify staged committing sent reboot complete report attachment"
const flowResults = "start ok fail cancel pause resume leave progress wait"

var randomID = regexp.MustCompile(`^[a-f0-9]{32}$`)
var shortID = regexp.MustCompile(`^[a-f0-9]{16}$`)
var flowName = regexp.MustCompile(`^[0-9]{10}\.jsonl$`)

// Never accept URLs, free text, device attributes, user identifiers or raw errors.
// Random browser/app label, rotated after at most 7 days.
type FlowEvent struct {
	Actor   string `json:"actor"`
	Client  string `json:"client"`
	Code    string `json:"code"`
	MS      int    `json:"ms"`
	Percent int    `json:"percent"`
	Result  string `json:"result"`
	Run     string `json:"run"`
	Seq     int    `json:"seq"`
	Step    string `json:"step"`
	Target  string `json:"target"`
	V       int    `json:"v"`
}
type flowRow struct {
	At int64 `json:"at"`
	FlowEvent
}

func (e FlowEvent) valid() bool {
	return e.V == 1 && one(e.Client, "ios android desktop web-ios other") &&
		(e.Code == "-" || one(e.Code, issues)) && in(e.MS, 0, 86400000) && in(e.Percent, 0, 100) &&
		in(e.Seq, 1, 2048) && one(e.Step, flowSteps) && one(e.Result, flowResults) &&
		one(e.Target, "none popup upgrade rollback backup") &&
		(e.Code == "-" || e.Result == "fail" || e.Result == "cancel")
}
func tag(kind, id string) string {
	sum := sha256.Sum256([]byte("pro3-flow-v1/" + kind + "/" + id))
	return hex.EncodeToString(sum[:8])
}
func (s *storage) receiveFlow(w http.ResponseWriter, r *http.Request) {
	if r.Method != "POST" || r.Header.Get("Content-Encoding") != "" {
		w.WriteHeader(405)
		return
	}
	origin := r.Header.Get("Origin")
	mime := r.Header.Get("Content-Type")
	native := origin == "" && mime == flowIOS
	if !native && (origin != site || mime != "application/json") {
		w.WriteHeader(403)
		return
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 512))
	if err != nil {
		w.WriteHeader(413)
		return
	}
	var e FlowEvent
	if json.Unmarshal(raw, &e) != nil || !e.valid() || native != (e.Client == "ios") ||
		!randomID.MatchString(e.Actor) || !randomID.MatchString(e.Run) || e.Actor == e.Run {
		w.WriteHeader(400)
		return
	}
	data, _ := json.Marshal(e)
	if !bytes.Equal(data, raw) {
		w.WriteHeader(400)
		return
	}
	if s.appendFlow(e, time.Now()) != nil {
		w.WriteHeader(503)
		return
	}
	w.WriteHeader(204)
}

var flowMu sync.Mutex

func flowDir(dir string) string { return filepath.Join(dir, "flows") }
func (s *storage) appendFlow(e FlowEvent, now time.Time) error {
	flowMu.Lock()
	defer flowMu.Unlock()
	// Raw client tokens never enter the event store.
	e.Actor = tag("actor", e.Actor)
	e.Run = tag("run", e.Run)
	dir := flowDir(s.dir)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	name := filepath.Join(dir, now.UTC().Format("2006010215")+".jsonl")
	b, err := json.Marshal(flowRow{now.UnixMilli(), e})
	if err != nil {
		return err
	}
	b = append(b, '\n')
	f, err := os.OpenFile(name, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil || !stat.Mode().IsRegular() || stat.Size()+int64(len(b)) > maxFlowHour {
		return full
	}
	_, err = f.Write(b)
	return err
}
func purgeFlows(dir string, now time.Time) error {
	flowMu.Lock()
	defer flowMu.Unlock()
	entries, err := os.ReadDir(flowDir(dir))
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	for _, f := range entries {
		if !f.Type().IsRegular() || !flowName.MatchString(f.Name()) {
			continue
		}
		hour, e := time.Parse("2006010215", f.Name()[:10])
		// Remove a whole bucket at the oldest event's deadline.
		if e == nil && now.Sub(hour) >= retention-time.Minute {
			if err = os.Remove(filepath.Join(flowDir(dir), f.Name())); err != nil && !os.IsNotExist(err) {
				return err
			}
		}
	}
	return nil
}
func scanFlows(dir string, now time.Time, visit func(flowRow)) error {
	files, err := os.ReadDir(flowDir(dir))
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	for _, f := range files {
		if !f.Type().IsRegular() || !flowName.MatchString(f.Name()) {
			continue
		}
		h, err := os.Open(filepath.Join(flowDir(dir), f.Name()))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return err
		}
		sc := bufio.NewScanner(io.LimitReader(h, maxFlowHour))
		for sc.Scan() {
			var row flowRow
			if json.Unmarshal(sc.Bytes(), &row) != nil || !row.valid() || !shortID.MatchString(row.Actor) || !shortID.MatchString(row.Run) ||
				row.At > now.UnixMilli() || row.At <= now.Add(-retention).UnixMilli() {
				continue
			}
			visit(row)
		}
		h.Close()
		if sc.Err() != nil {
			return sc.Err()
		}
	}
	return nil
}

type flowSummary struct {
	last                flowRow
	latest              int64
	reached, failed, ok uint64
	left, ack, complete int
}

func (s *flowSummary) add(r flowRow) {
	if r.At > s.latest {
		s.latest = r.At
	}
	if one(r.Step, "report attachment") {
		return
	}
	if r.Result == "leave" {
		s.left = max(s.left, r.Seq)
		return
	}
	for i, stage := range strings.Fields(flowSteps) {
		if stage != r.Step {
			continue
		}
		bit := uint64(1) << i
		s.reached |= bit
		if r.Result == "fail" {
			s.failed |= bit
		}
		if r.Result == "ok" {
			s.ok |= bit
		}
		break
	}
	if r.Step == "sent" && one(r.Result, "ok wait") {
		s.ack = max(s.ack, r.Seq)
	}
	if r.Step == "complete" && r.Result == "ok" {
		s.complete = max(s.complete, r.Seq)
	}
	if r.Seq > s.last.Seq {
		s.last = r
	}
}
func (s flowSummary) outcome(now time.Time) string {
	r := s.last
	switch {
	case s.complete > 0:
		return "已复核安装"
	case r.Result == "fail":
		return "失败"
	case r.Result == "cancel":
		return "主动取消"
	case s.ack > 0 || r.Step == "sent" || r.Step == "reboot":
		return "待复核"
	case r.Result == "pause":
		return "已暂停"
	case r.Step == "save" && r.Result == "ok" && r.Target == "backup":
		return "仅备份"
	case s.left > r.Seq:
		return "离开页面或后台"
	case now.Sub(time.UnixMilli(r.At)) >= time.Hour:
		return "一小时无后续"
	default:
		return "进行中"
	}
}
func flowTime(ms int64) string { return time.UnixMilli(ms).In(zone).Format("01-02 15:04:05.000") }
func flowCLI(dir string, args []string, w io.Writer, now time.Time) error {
	action, filter := "", ""
	if len(args) > 0 {
		action = args[0]
	}
	if len(args) == 2 {
		filter = args[1]
	}
	if len(args) > 2 || !one(action, "flow flows funnel") || action == "flow" && !shortID.MatchString(filter) ||
		action != "flow" && filter != "" && !one(filter, "ios android desktop web-ios other") {
		return fmt.Errorf("usage: pro3-diag flows|funnel [ios|android|desktop|web-ios|other] or flow RUN")
	}
	summaries := map[string]*flowSummary{}
	lines := map[int]flowRow{}
	err := scanFlows(dir, now, func(r flowRow) {
		if action == "flow" {
			if r.Run == filter {
				if _, found := lines[r.Seq]; !found {
					lines[r.Seq] = r
				}
			}
			return
		}
		if filter != "" && filter != r.Client {
			return
		}
		if summaries[r.Run] == nil {
			summaries[r.Run] = new(flowSummary)
		}
		summaries[r.Run].add(r)
	})
	if err != nil {
		return err
	}
	fmt.Fprintln(w, "近 7 天已开启统计的流程 · 北京时间 · 编号代表浏览器或 App，非实名人数。")
	if action == "flow" {
		if len(lines) == 0 {
			return fmt.Errorf("没有此流程记录")
		}
		fmt.Fprintln(w, "接收时间  来源  用户编号  序号  经过秒数  固件  步骤  结果  进度  错误")
		for i := 1; i <= 2048; i++ {
			if r, ok := lines[i]; ok {
				fmt.Fprintf(w, "%s  %s  %s  #%d  %.1f  %s  %s  %s  %d%%  %s\n", flowTime(r.At), r.Client, r.Actor, r.Seq, float64(r.MS)/1000, r.Target, r.Step, r.Result, r.Percent, r.Code)
			}
		}
		return nil
	}
	list := make([]*flowSummary, 0, len(summaries))
	users := map[string]bool{}
	outcomes := map[string]int{}
	for _, s := range summaries {
		if s.last.Seq == 0 {
			continue
		}
		list = append(list, s)
		users[s.last.Actor] = true
		outcomes[s.outcome(now)]++
	}
	fmt.Fprintf(w, "%d 个编号，%d 次流程。只统计已收到的事件，退出及无后续不等于放弃。\n", len(users), len(list))
	if action == "flows" {
		sort.Slice(list, func(i, j int) bool { return list[i].latest > list[j].latest })
		fmt.Fprintln(w, "最近接收  来源  用户编号  流程编号  目标  最后操作  结果  进度  错误")
		for _, s := range list[:min(50, len(list))] {
			r := s.last
			fmt.Fprintf(w, "%s  %s  %s  %s  %s  %s  %s  %d%%  %s\n", flowTime(s.latest), r.Client, r.Actor, r.Run, r.Target, r.Step, s.outcome(now), r.Percent, r.Code)
		}
		return nil
	}
	for _, k := range strings.Fields("已复核安装 仅备份 待复核 失败 主动取消 已暂停 离开页面或后台 一小时无后续 进行中") {
		fmt.Fprintf(w, "%s %d  ", k, outcomes[k])
	}
	fmt.Fprintln(w, "\n每个步骤按流程去重，同一流程可能先失败再成功。最后五列统计最终停留的步骤。")
	fmt.Fprintln(w, "步骤  到达  完成  曾失败  失败停止  主动取消  暂停  离开  一小时无后续")
	for i, step := range strings.Fields(flowSteps) {
		if one(step, "report attachment") {
			continue
		}
		bit := uint64(1) << i
		seen, ok, failed := 0, 0, 0
		stop := map[string]int{}
		for _, s := range list {
			if s.reached&bit != 0 {
				seen++
			}
			if s.ok&bit != 0 {
				ok++
			}
			if s.failed&bit != 0 {
				failed++
			}
			if s.last.Step == step {
				stop[s.outcome(now)]++
			}
		}
		if seen > 0 {
			fmt.Fprintf(w, "%s  %d  %d  %d  %d  %d  %d  %d  %d\n", step, seen, ok, failed, stop["失败"], stop["主动取消"], stop["已暂停"], stop["离开页面或后台"], stop["一小时无后续"])
		}
	}
	return nil
}
