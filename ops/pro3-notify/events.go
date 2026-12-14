// Command pro3-notify watches the primary site's existing pseudonymous event
// files. It never opens a case, an attachment, an address book or a web port.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

const (
	failureGrace = 2 * time.Minute
	idleGrace    = 15 * time.Minute
	reviewGrace  = 30 * time.Minute
	horizon      = 24 * time.Hour
	maxFile      = 512 * 1024
)

var (
	hex16       = regexp.MustCompile(`^[a-f0-9]{16}$`)
	bucket      = regexp.MustCompile(`^[0-9]{10}\.jsonl$`)
	clientLabel = map[string]string{"ios": "iOS App", "desktop": "电脑网页", "android": "安卓网页", "web-ios": "iPhone 网页", "other": "其他网页"}
	targetLabel = map[string]string{"popup": "iPhone 原生控制弹窗版", "upgrade": "iPhone 原生控制版", "rollback": "原版固件", "backup": "仅备份", "none": "未选定"}
	stepLabel   = map[string]string{
		"connect": "连接", "model": "型号核对", "inspect": "双耳检测", "hardware": "硬件检查", "ready": "预检",
		"backup": "读取双耳备份", "snapshot": "校验备份", "archive": "生成备份", "save": "保存备份", "import": "导入备份",
		"package": "成品校验", "download": "下载固件", "prepared": "准备完成", "confirm": "用户确认", "staging": "双耳暂存",
		"first": "第一耳写入", "switch": "切换连接耳", "second": "第二耳写入", "verify": "暂存校验", "staged": "暂存完毕",
		"committing": "提交安装", "sent": "等待重启", "reboot": "重连复核", "complete": "双耳复核",
	}
	reasonLabel = map[string]string{
		"-": "未提供具体错误", "D100": "浏览器不支持蓝牙串口", "D101": "用户取消", "D102": "蓝牙连接或授权失败",
		"D103": "对耳连接未确认", "D104": "蓝牙超时或中断", "D105": "耳机回复异常", "D110": "型号或布局不符",
		"D111": "双耳版本或角色不一致", "D112": "启动程序或音频程序不同", "D113": "电量不足", "D114": "升级状态异常",
		"D201": "抽样相同", "D202": "备份期间连接或数据变化", "D203": "无法区分双耳", "D204": "分区校验失败",
		"D301": "旧版配置限制", "D302": "配置记录异常", "D303": "备份文件核验失败", "D304": "成品下载中断",
		"D305": "目标版本不适用", "D401": "未确认完成暂存", "D402": "安装结果待复核", "D499": "当前步骤未完成",
	}
)

type event struct {
	At      int64  `json:"at"`
	Actor   string `json:"actor"`
	Run     string `json:"run"`
	Client  string `json:"client"`
	Seq     int    `json:"seq"`
	Step    string `json:"step"`
	Result  string `json:"result"`
	Target  string `json:"target"`
	Code    string `json:"code"`
	Percent int    `json:"percent"`
	V       int    `json:"v"`
}

func has(s, set string) bool {
	return s != "" && !strings.ContainsAny(s, " \t\n\r") && strings.Contains(" "+set+" ", " "+s+" ")
}
func (e event) valid() bool {
	return e.V == 1 && hex16.MatchString(e.Actor) && hex16.MatchString(e.Run) && e.Seq > 0 && e.Seq <= 2048 && e.Percent >= 0 && e.Percent <= 100 &&
		clientLabel[e.Client] != "" && targetLabel[e.Target] != "" && reasonLabel[e.Code] != "" &&
		(stepLabel[e.Step] != "" || has(e.Step, "open choose report attachment")) && has(e.Result, "start ok fail cancel pause resume leave progress wait")
}

type session struct {
	actor, client                  string
	last, complete                 event
	began, review, proof, terminal int
	clash                          bool
}

func (s *session) add(e event) {
	if s.actor == "" {
		s.actor = e.Actor
		s.client = e.Client
	}
	if e.Actor != s.actor || e.Client != s.client {
		s.clash = true
		return
	}
	if has(e.Step, "report attachment") {
		return
	}
	// An operator can request a ZIP while the web transfer is still running.
	if e.Step == "save" && e.Result == "ok" && e.Target != "backup" {
		return
	}
	if e.Step == "reboot" && e.Result == "ok" {
		s.proof = max(s.proof, e.Seq)
	}
	if e.Step == "reboot" && e.Result == "start" {
		s.review = max(s.review, e.Seq)
	}
	if e.Step == "complete" && e.Result == "ok" && e.Percent == 100 && has(e.Target, "popup upgrade rollback") && e.Seq > s.complete.Seq {
		s.complete = e
	}
	if has(e.Result, "start progress resume") && stepLabel[e.Step] != "" && e.Step != "complete" {
		if s.began == 0 || s.began > e.Seq {
			s.began = e.Seq
		}
	}
	if e.Result == "cancel" || e.Result == "pause" || e.Result == "leave" {
		if e.Seq > s.terminal {
			s.terminal = e.Seq
		}
		if e.Result == "leave" {
			return
		}
	}
	if e.Seq == s.last.Seq {
		if e.Step != s.last.Step || e.Result != s.last.Result || e.Code != s.last.Code || e.Target != s.last.Target {
			s.clash = true
		}
		return
	}
	if e.Seq > s.last.Seq {
		s.last = e
	}
}

type notice struct {
	Kind  string `json:"kind"`
	Event event  `json:"event"`
}

func (n notice) key() string {
	if n.Kind == "test" {
		return "test"
	}
	if n.Kind == "complete" {
		return n.Event.Run + "-complete"
	}
	return n.Event.Run + "-stuck"
}
func (s session) decide(now time.Time, since int64) (notice, bool) {
	e := s.last
	if s.clash || e.Seq == 0 {
		return notice{}, false
	}
	if s.complete.Seq > 0 {
		c := s.complete
		if c.At >= since && ((s.proof > 0 && s.proof < c.Seq) || (s.review > 0 && s.review < c.Seq)) &&
			now.Sub(time.UnixMilli(c.At)) >= 10*time.Second {
			return notice{"complete", c}, true
		}
		return notice{}, false
	}
	if e.At < since || s.began == 0 || e.Seq < s.began || e.Step == "complete" || e.Code == "D101" || stepLabel[e.Step] == "" || has(e.Result, "cancel pause") {
		return notice{}, false
	}
	age := now.Sub(time.UnixMilli(e.At))
	if e.Result == "fail" {
		// Leaving a failure screen to wait for help does not cancel the failure.
		if age >= failureGrace {
			return notice{"failed", e}, true
		}
		return notice{}, false
	}
	if s.terminal >= e.Seq {
		return notice{}, false
	}
	if e.Step == "sent" && has(e.Result, "start wait ok") {
		if age >= reviewGrace {
			return notice{"pending", e}, true
		}
		return notice{}, false
	}
	if age >= idleGrace && has(e.Result, "start progress resume") && has(e.Step, "model inspect hardware backup snapshot archive import package download staging first switch second verify committing reboot") {
		return notice{"idle", e}, true
	}
	return notice{}, false
}
func loadSessions(root string, now time.Time) (map[string]*session, error) {
	out := map[string]*session{}
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil, err
	}
	for _, f := range entries {
		if !bucket.MatchString(f.Name()) || !f.Type().IsRegular() {
			continue
		}
		hour, err := time.Parse("2006010215", f.Name()[:10])
		if err != nil || hour.After(now) || now.Sub(hour) > horizon+time.Hour {
			continue
		}
		file, err := os.Open(filepath.Join(root, f.Name()))
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		sc := bufio.NewScanner(io.LimitReader(file, maxFile))
		for sc.Scan() {
			var e event
			if json.Unmarshal(sc.Bytes(), &e) != nil || !e.valid() || e.At > now.UnixMilli() || e.At <= now.Add(-horizon).UnixMilli() {
				continue
			}
			if out[e.Run] == nil {
				out[e.Run] = &session{}
			}
			out[e.Run].add(e)
		}
		file.Close()
		if sc.Err() != nil {
			return nil, sc.Err()
		}
	}
	return out, nil
}
func candidates(runs map[string]*session, now time.Time, since int64) []notice {
	var items []notice
	for _, s := range runs {
		if n, ok := s.decide(now, since); ok {
			items = append(items, n)
		}
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].Event.At != items[j].Event.At {
			return items[i].Event.At < items[j].Event.At
		}
		return items[i].key() < items[j].key()
	})
	return items
}
