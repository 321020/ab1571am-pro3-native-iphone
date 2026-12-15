// Pro 3 support receipts. The contact field is validated and encrypted separately.
// All reports are untrusted client observations, not evidence of actual installation.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
)

type Ear struct {
	Level   int       `json:"level"`
	State   int       `json:"state"`
	MCU     string    `json:"mcu"`
	Boot    string    `json:"boot"`
	DSP     string    `json:"dsp"`
	Keys    [3]string `json:"keys"`
	Offsets [3]int    `json:"offsets"`
}
type Point struct {
	Step string `json:"step"`
	Sec  int    `json:"s"`
}
type Report struct {
	V        int        `json:"v"`
	Web      int        `json:"web"`
	Source   string     `json:"source"`
	Platform string     `json:"platform"`
	Browser  string     `json:"browser"`
	Issue    string     `json:"issue"`
	Step     string     `json:"step"`
	Mode     string     `json:"mode"`
	Target   string     `json:"target"`
	Percent  int        `json:"percent"`
	Seconds  int        `json:"seconds"`
	ZIP      bool       `json:"zip"`
	Model    string     `json:"model"`
	Version  string     `json:"version"`
	Build    string     `json:"build"`
	SDK      string     `json:"sdk"`
	Sample   string     `json:"sample"`
	Binding  string     `json:"binding"`
	Command  string     `json:"command"`
	A        Ear        `json:"a"`
	B        Ear        `json:"b"`
	Trace    []Point    `json:"trace"`
	Debug    *Evidence  `json:"debug,omitempty"`
	Extra    *Extra     `json:"extra,omitempty"`
	IOS      *IOSDetail `json:"ios,omitempty"`
}
type Saved struct {
	Time         int64  `json:"time"`
	Origin       string `json:"origin"`
	Payload      Report `json:"report"`
	TicketHash   string `json:"ticket_hash,omitempty"`
	Status       string `json:"status,omitempty"`
	Contact      string `json:"sealed_contact,omitempty"`
	ProgramProof string `json:"program_proof,omitempty"`
}

const original = "4618fb38ff33a8453ced99e3d797b6ebd5f841039748116d7cc2bf6c7a474fb4"
const popup = "aa3d241e359d71d2694c5f9d62cdc700294e7d36bf95e12addab00c5eccbcfc9"
const patched = "4e472427dbb9c277a4ea030b2bf383a53e2c030ebd10f5d624e0dbab48c7b9e7"
const boot = "d317425d5cd7a0525fd80c719fb3caef9474b8bd50d93c19794cabba7275de28"
const dsp = "5f4f3e3da51cfd62163b7f1234fccc8123a3b89bd520ed7cf254ba3df022e469"

var (
	goodID  = regexp.MustCompile(`^[0-9A-HJKMNP-TV-Z]{16}$`)
	hash    = regexp.MustCompile(`^(-|[a-f0-9]{64})$`)
	model   = regexp.MustCompile(`^(-|A[0-9]{4})$`)
	cfg     = regexp.MustCompile(`^(-|--|!!|\+\+|[0-9A-F]{2})$`)
	version = regexp.MustCompile(`^(-|V[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,4}\.[0-9]{1,4})$`)
	build   = regexp.MustCompile(`^(-|20[0-9]{2}/[0-9]{2}/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT [+-][0-9]{2}:[0-9]{2})$`)
	sdk     = regexp.MustCompile(`^(-|V[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})$`)
	command = regexp.MustCompile(`^(-|0301|1e08|0d00|0d01|040[23]|043[13]|0a00|0cd[467]|1c(01|06|07|08|0a|11|12|14|1b|1c))$`)
	bad     = errors.New("invalid report")
)

const steps = "start connect model inspect hardware ready backup snapshot archive package download import offline config staging first switch second verify staged committing sent reboot complete"
const issues = "D000 D100 D101 D102 D103 D104 D105 D110 D111 D112 D113 D114 D201 D202 D203 D204 D301 D302 D303 D304 D305 D401 D402 D499"

func one(s, group string) bool {
	for _, allowed := range strings.Fields(group) {
		if s == allowed {
			return true
		}
	}
	return false
}
func (e Ear) valid() bool {
	if e.Level < -1 || e.Level > 100 || e.State < -1 || e.State > 65535 || !hash.MatchString(e.MCU) || !hash.MatchString(e.Boot) || !hash.MatchString(e.DSP) {
		return false
	}
	for i, k := range e.Keys {
		if !cfg.MatchString(k) || e.Offsets[i] < -1 || e.Offsets[i] > 65535 {
			return false
		}
		if one(k, "- --") != (e.Offsets[i] == -1) {
			return false
		}
	}
	return true
}
func decode(raw []byte) (Report, error) {
	var p Report
	if len(raw) > maxRequest || json.Unmarshal(raw, &p) != nil {
		return Report{}, bad
	}
	// Only accept the canonical client schema, including field order. This also
	// excludes duplicate/unknown keys, nulls, extra array entries and trailing text.
	clean, err := json.Marshal(p)
	if err != nil || !bytes.Equal(clean, raw) {
		return Report{}, bad
	}
	if p.V != 1 || !in(p.Web, 8, 14) || !p.validExtra() || !p.validClient() || !one(p.Platform, "desktop android ios other") ||
		!one(p.Browser, "chrome edge other") || !one(p.Issue, issues) || !one(p.Step, steps) ||
		!one(p.Mode, "none fast full active background resume") || !one(p.Target, "none popup upgrade rollback") || (p.Target == "popup" && p.Web != 14) ||
		p.Seconds < 0 || p.Seconds > 86400 || p.Percent < 0 || p.Percent > 100 || !model.MatchString(p.Model) ||
		!version.MatchString(p.Version) || !build.MatchString(p.Build) || !sdk.MatchString(p.SDK) ||
		!one(p.Sample, "- ff zero equal different") || !one(p.Binding, "- same distinct missing") ||
		!command.MatchString(p.Command) || !p.A.valid() || !p.B.valid() ||
		len(p.Trace) < 1 || len(p.Trace) > 20 || p.Trace[0].Step != "start" || p.Trace[len(p.Trace)-1].Step != p.Step {
		return Report{}, bad
	}
	prev := 0
	for _, h := range p.Trace {
		if !one(h.Step, steps) || h.Sec < prev || h.Sec > p.Seconds {
			return Report{}, bad
		}
		prev = h.Sec
	}
	return p, nil
}

func short(s string) string {
	if len(s) > 12 {
		return s[:12]
	}
	return s
}
func family(s string) string {
	switch s {
	case "-":
		return "未取得"
	case original:
		return "实测原版"
	case patched:
		return "实测原生控制版"
	case popup:
		return "实测弹窗版"
	}
	return "未收录 " + short(s)
}
func stepsString(p Report) string {
	var items []string
	for _, pt := range p.Trace {
		items = append(items, fmt.Sprintf("%s(+%ds)", pt.Step, pt.Sec))
	}
	return strings.Join(items, " / ")
}

// Replay the actual comparison predicates independently. Never infer a
// completed transfer from a client claim, and never issue an approval token.
func featureLine(ear string, e Ear, bits string) string {
	if bits == "-" && e.Keys == ([3]string{"-", "-", "-"}) {
		return ""
	}
	terms := []string{}
	if e.Keys[0] != "00" {
		terms = append(terms, "服务偏好与参考样机不同")
	}
	switch e.Keys[1] {
	case "00":
		terms = append(terms, "允许已知近距广播路径")
	case "01":
		terms = append(terms, "跳过已知近距广播路径")
	case "02":
		terms = append(terms, "近距广播还取决于连接状态")
	default:
		terms = append(terms, "近距广播设置待确认")
	}
	switch e.Keys[2] {
	case "00":
		terms = append(terms, "信息上报配置为关")
	case "01":
		terms = append(terms, "信息上报配置为开")
	default:
		terms = append(terms, "信息上报设置待确认")
	}
	if len(bits) == 8 {
		names := []string{"FB00", "FB01", "FB17", "FB18", "FB02", "FB07", "FB19", "FB24"}
		var missing []string
		for j, c := range bits {
			if c == '0' {
				missing = append(missing, names[j])
			}
		}
		if len(missing) > 0 {
			terms = append(terms, "上报组未能核实 "+strings.Join(missing, "/"))
		}
	}
	return "功能提示 · " + ear + " · " + strings.Join(terms, "，") + "。仅反映已读配置，不阻止安装。"
}

func replay(p Report) []string {
	out := append(detail(p), pairingSummary(p)...)
	if p.IOS != nil {
		out = append(out, p.IOS.description())
	}
	add := func(s string) { out = append(out, s) }
	if p.Extra != nil && p.Extra.Transfer != nil {
		d := p.Extra.Transfer
		cause := map[string]string{"-": "无下载异常", "idle": "连续 180 秒无新数据", "network": "连接错误", "http": "HTTP 状态异常", "url": "下载地址变化", "length": "长度不符", "range": "续传范围或版本不符", "content": "数据流中断", "short": "数据提前结束"}[d.Reason]
		add(fmt.Sprintf("固件下载 · %d / 2355200 字节（%.1f%%），%d 次请求，%d 次续传，耗时 %.1f 秒，末次等待 %.1f 秒。%s。", d.Bytes, float64(d.Bytes)*100/2355200, d.Tries, d.Resumes, float64(d.MS)/1000, float64(d.Idle)/1000, cause))
	}
	if p.Model != "-" && p.Model != "A3065" {
		add("D110 型号标识不在已验证范围。")
	}
	if one(p.Sample, "ff zero equal") {
		if p.Issue == "D201" {
			add("D201 固定页相同，未取得足够的双耳核对依据。")
		} else {
			add("固定页内容相同。仅凭该页不能判定是否为同一耳。")
		}
		if p.Binding == "distinct" {
			if p.Web >= 9 && p.Source == "web" && p.ZIP && p.Step != "import" {
				add("两耳独立记录不同，已通过增强核对。请继续查看其他拦截条件。")
			} else {
				add("两耳识别记录可区分，提示抽样页误判。")
			}
		}
	}
	if one(p.Binding, "same missing") {
		add("D203 双耳识别记录不足或相同，不能靠跳过抽样继续。")
	}
	if p.A.MCU != "-" && p.B.MCU != "-" && p.A.MCU != p.B.MCU {
		add("D111 两耳主控不同。")
	}
	for i, e := range []Ear{p.A, p.B} {
		ear := []string{"连接耳", "另一耳"}[i]
		if e.Level >= 0 && e.Level < 60 {
			add("D113 " + ear + "电量低于 60%。")
		}
		if e.State >= 0 && (e.State != 0xffff && e.State != 257 || p.A.State >= 0 && p.B.State >= 0 && p.A.State != p.B.State) {
			add("D114 " + ear + "状态异常或双耳状态不同，请先核实。")
		}
		if p.Issue != "D204" && e.Boot != "-" && e.Boot != boot {
			add("D112 " + ear + "启动程序不同。")
		}
		if p.Issue != "D204" && e.DSP != "-" && e.DSP != dsp {
			add("D112 " + ear + "音频程序不同。")
		}
		if p.Web >= 13 {
			if p.Extra != nil && p.Extra.Info != nil {
				if summary := featureLine(ear, e, p.Extra.Info[i]); summary != "" {
					add(summary)
				}
			}
			continue
		}
		// Only older web clients classified sample differences as D301.
		for j, k := range e.Keys {
			if k == "-" {
				continue
			}
			key := []string{"FC04", "FB03", "FB00"}[j]
			value := "实际 " + k
			if k == "++" || k == "!!" {
				add("D302 " + ear + " " + key + " 重复或长度异常。")
				continue
			}
			if k == "--" {
				value = "没有有效记录"
			}
			if !one(k, []string{"00", "01", "00 01"}[j]) {
				add("D301 " + ear + " " + key + " " + value + "，预期 " + []string{"00", "01", "00 或 01"}[j] + "。")
			}
		}
	}
	if len(out) == 0 {
		if p.Sample == "-" || p.A.Keys[0] == "-" || p.B.Keys[0] == "-" {
			add("现有字段不足以判断配置。请根据已记录阶段和状态排查，勿要求用户反复操作。")
		} else {
			add("抽样与配置条件未复现异常，结合步骤和设备状态分析。")
		}
	}
	if p.Debug == nil && one(p.Step, "staging first second switch verify staged committing sent reboot") {
		add("可能已写入或提交。不得重复提交，先复核实际主控和双耳状态。")
	}
	return out
}
