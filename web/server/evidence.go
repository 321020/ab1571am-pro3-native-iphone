// Fixed, bounded v11 transport observations. No arbitrary text, blobs or identifiers.
package main

import (
	"fmt"
	"regexp"
	"strings"
)

const maxRequest = 8192
const maxStored = 12288

type Observation struct {
	Model    string `json:"model"`
	Build    string `json:"build"`
	SDK      string `json:"sdk"`
	Known    int    `json:"known"`
	Version  string `json:"version"`
	Level    int    `json:"level"`
	State    int    `json:"state"`
	MCU      string `json:"mcu"`
	Boot     string `json:"boot"`
	DSP      string `json:"dsp"`
	Staged   string `json:"staged"`
	Blocks   string `json:"blocks"`
	Active   int    `json:"active"`
	Old      [3]int `json:"old"`
	Identity [2]int `json:"identity"`
}
type Event struct {
	Seq     int    `json:"seq"`
	Cmd     string `json:"cmd"`
	Ear     int    `json:"ear"`
	Relay   bool   `json:"relay"`
	Key     int    `json:"key"`
	At      int    `json:"at"`
	End     int    `json:"end"`
	Depth   int    `json:"depth"`
	Interim bool   `json:"interim"`
	Out     string `json:"out"`
	Status  int    `json:"status"`
	Size    int    `json:"size"`
	Ms      int    `json:"ms"`
}
type Cause struct {
	Why    string `json:"why"`
	Ear    int    `json:"ear"`
	At     int    `json:"at"`
	Detail int    `json:"detail"`
}
type Evidence struct {
	Major       int            `json:"major"`
	Hidden      bool           `json:"hidden"`
	Backgrounds int            `json:"backgrounds"`
	Backup      string         `json:"backup"`
	Review      bool           `json:"review"`
	KnownPair   bool           `json:"knownPair"`
	Channel     int            `json:"channel"`
	Switched    int            `json:"switched"`
	Pass        int            `json:"pass"`
	Commit      string         `json:"commit"`
	Sent        [2]int         `json:"sent"`
	Ack         [2]int         `json:"ack"`
	Pages       [2]int         `json:"pages"`
	Count       int            `json:"count"`
	Relayed     int            `json:"relayed"`
	Ignored     int            `json:"ignored"`
	Ears        [2]Observation `json:"ears"`
	Events      []Event        `json:"events"`
	Cause       Cause          `json:"cause"`
	Group       string         `json:"group"`
}

var blockMap = regexp.MustCompile(`^(-|[=?]{9}[op?][=?]{26})$`)

const knownFaults = "- select service open protocol read-end write-end malformed cancel switch-notice unsolicited reply timeout busy status invalid-response role-reply role-drift routes sdk platform model build layout layout-end version-pair mcu-pair mcu-invalid role-state page-format sample-changed sample-equal digest-scope digest-empty digest-drift digest-read config-digest identity-format identity-value identity-same identity-swap identity-local identity-other identity-pair identity-restore nvdm-header nvdm-size nvdm-crc nvdm-name nvdm-duplicate nvdm-model nvdm-binding nvdm-key nvdm-gate snapshot-mcu identical staged-image archive-size archive-format archive-crc archive-index archive-manifest archive-coverage archive-sha archive-target network http url length content packet mcu-payload blank-scope blank-data staged-digest stored-digest switched-digest stage-state switch-channel switch-state stage-echo active-echo interval pending hidden review retry-check"

func in(v, lo, hi int) bool { return v >= lo && v <= hi }
func addr(v int) bool       { return v == -1 || in(v, 0, 0x7fffff) && v%256 == 0 }
func (d *Evidence) valid() bool {
	if d == nil || !in(d.Major, -1, 999) || !in(d.Backgrounds, 0, 255) || !one(d.Backup, "- fast full") ||
		!in(d.Channel, -1, 1) || !in(d.Switched, -1, 1) || !in(d.Pass, -1, 1) || !one(d.Commit, "- attempt ack refused") ||
		!in(d.Count, 0, 1000000) || !in(d.Relayed, 0, 1000000) || !in(d.Ignored, 0, 1000000) ||
		d.Events == nil || len(d.Events) > 18 || len(d.Events) > d.Count ||
		!one(d.Group, "- NotAllowedError SecurityError NetworkError NotFoundError TimeoutError AbortError InvalidStateError QuotaExceededError NotReadableError TypeError RangeError SyntaxError") ||
		!one(d.Cause.Why, knownFaults) || !in(d.Cause.Ear, -1, 1) || !in(d.Cause.At, -1, 0x7fffff) || !in(d.Cause.Detail, -1, 65535) {
		return false
	}
	for i, e := range d.Ears {
		if !in(d.Sent[i], 0, 6608) || d.Sent[i]%2 != 0 || !in(d.Ack[i], 0, d.Sent[i]) || d.Ack[i]%2 != 0 || !in(d.Pages[i], 0, 1000000) ||
			!model.MatchString(e.Model) || !build.MatchString(e.Build) || !sdk.MatchString(e.SDK) || !version.MatchString(e.Version) ||
			!in(e.Known, -1, 1) || !in(e.Level, -1, 100) || !in(e.State, -1, 65535) || !hash.MatchString(e.MCU) || !hash.MatchString(e.DSP) || !hash.MatchString(e.Boot) ||
			!one(e.Staged, "- match other blank") || !blockMap.MatchString(e.Blocks) || !in(e.Active, -1, 16) {
			return false
		}
		for _, v := range e.Old {
			if !in(v, -1, 2048) {
				return false
			}
		}
		for _, v := range e.Identity {
			if !in(v, -1, 4) {
				return false
			}
		}
	}
	seen := make(map[int]bool)
	for _, e := range d.Events {
		if !in(e.Seq, 1, d.Count) || seen[e.Seq] || e.Cmd == "-" || !command.MatchString(e.Cmd) || !in(e.Ear, -1, 1) ||
			!in(e.Key, -1, 2) || e.Key != -1 && e.Cmd != "0a00" || !addr(e.At) || !in(e.End, -1, 0x7fffff) ||
			!in(e.Depth, 1, 4) || !one(e.Out, "ok timeout refused invalid interrupted failed unmatched") ||
			!in(e.Status, -1, 255) || !in(e.Size, -1, 8196) || !in(e.Ms, 0, 86400000) {
			return false
		}
		if e.At != -1 && !one(e.Cmd, "0402 0403 0431 0433") || e.Relay && e.Ear != 1 {
			return false
		}
		if e.End != -1 && (!one(e.Cmd, "0402 0431 0433") || e.End < e.At) {
			return false
		}
		if e.Status != -1 && one(e.Cmd, "0a00 0301 1e08 0d00") && !(e.Relay && e.Out == "refused") {
			return false
		}
		seen[e.Seq] = true
	}
	return true
}

var causeLabel = map[string]string{
	"select":           "系统选择或授权耳机时中止",
	"service":          "设备没有目标蓝牙服务",
	"open":             "串口打开失败",
	"read-end":         "蓝牙读取流中断",
	"write-end":        "浏览器提交串口数据失败",
	"malformed":        "数据帧头或长度异常",
	"cancel":           "耳机主动取消更新",
	"switch-notice":    "未预期的双耳切换通知",
	"unsolicited":      "返回的地址或顺序与所有在途请求均不符",
	"reply":            "回复的通道或格式不符合要求",
	"timeout":          "等待有效回复超时",
	"busy":             "请求超出窗口",
	"status":           "设备拒绝了请求或转发",
	"invalid-response": "指令回复不完整",
	"role-reply":       "转发回复与请求不匹配",
	"role-drift":       "复查时型号、构建或双耳连接角色发生变化",
	"routes":           "无法确定唯一的另一耳",
	"sdk":              "SDK 两次读取不能互相验证",
	"platform":         "平台或构建信息格式不符",
	"model":            "型号不支持",
	"build":            "双耳构建信息不同",
	"layout":           "分区表与目标布局不符",
	"layout-end":       "分区表结束标记错误",
	"version-pair":     "双耳固件版本字符串不一致或为空",
	"mcu-pair":         "双耳主控程序的 SHA-256 不同",
	"mcu-invalid":      "主控校验值无效",
	"page-format":      "读取页状态、长度或地址不符",
	"sample-changed":   "重复读取的样本改变",
	"sample-equal":     "双耳抽样页相同，缺少独立核对依据",
	"digest-scope":     "耳机未按请求范围返回摘要",
	"digest-empty":     "摘要为空或无效",
	"digest-drift":     "程序摘要在预检后变化",
	"digest-read":      "分区读回与耳机计算的摘要不同",
	"config-digest":    "配置区读回与耳机摘要不同，不能采用配置值",
	"identity-format":  "实时识别记录长度异常",
	"identity-value":   "实时识别记录为空值或擦除态",
	"identity-same":    "实时读取的两耳识别记录相同",
	"identity-swap":    "两耳识别记录顺序与本次备份相反",
	"identity-local":   "连接耳识别记录与本次备份不同",
	"identity-other":   "另一耳识别记录与本次备份不同",
	"identity-pair":    "两耳识别记录与本次备份不匹配",
	"identity-restore": "连接耳机与恢复备份不匹配",
	"nvdm-header":      "配置块标记或格式版本异常",
	"nvdm-size":        "配置记录长度或偏移越界",
	"nvdm-crc":         "配置记录校验和错误",
	"nvdm-name":        "配置记录名称格式异常",
	"nvdm-duplicate":   "同组有效配置重复",
	"nvdm-model":       "备份型号字段缺失、重复或不匹配",
	"nvdm-binding":     "有效识别记录不唯一",
	"nvdm-key":         "关键配置重复或长度异常",
	"nvdm-gate":        "关键配置未达到安装条件，安装包下载前拦截",
	"snapshot-mcu":     "备份主控与设备校验值不同",
	"identical":        "双耳备份完全相同",
	"staged-image":     "暂存区存在非目标数据",
	"archive-size":     "ZIP 大小不符",
	"archive-format":   "ZIP 文件头、顺序或格式不符",
	"archive-crc":      "ZIP 文件 CRC 校验失败",
	"archive-index":    "ZIP 目录或结尾异常",
	"archive-manifest": "双耳清单格式、来源或会话不一致",
	"archive-coverage": "ZIP 覆盖范围校验失败",
	"archive-sha":      "备份与清单 SHA-256 不一致",
	"archive-target":   "备份主控没有对应成品包，仅可留档",
	"network":          "下载连接未完成",
	"http":             "安装包 HTTP 状态异常",
	"url":              "响应来源地址不符",
	"length":           "安装包声明长度不符",
	"content":          "安装包接收中断或实际长度不符",
	"packet":           "安装包 SHA-256 不符",
	"mcu-payload":      "安装包内的主控校验失败",
	"blank-scope":      "暂存区检查返回范围异常",
	"blank-data":       "暂存扇区空白状态与计划不同",
	"staged-digest":    "暂存完成后整包校验失败",
	"stored-digest":    "已有暂存包的校验值不符",
	"switched-digest":  "切换连接耳后第一次暂存校验失败",
	"stage-state":      "两耳暂存状态不符合当前阶段",
	"switch-channel":   "未收到正确的切换通知",
	"switch-state":     "切换后版本、通道或状态不符",
	"stage-echo":       "升级步骤返回值异常",
	"active-echo":      "设备没有确认快速传输模式",
	"interval":         "设备返回的传输间隔未通过验证",
	"pending":          "还有未复核的安装",
	"hidden":           "页面进入后台，安全停止",
	"review":           "重启后目标主控或完成状态尚未通过复核",
	"protocol":         "协议回复格式不符",
	"role-state":       "复查时双耳角色或状态发生变化",
	"retry-check":      "重试前条件已改变",
}

func ear(n int) string {
	if n == 0 {
		return "连接耳"
	}
	if n == 1 {
		return "另一耳"
	}
	return "双耳或会话"
}
func offset(n int) string {
	if n < 0 {
		return ""
	}
	return fmt.Sprintf(" 偏移 0x%06X", n)
}
func detail(p Report) []string {
	d := p.Debug
	if d == nil {
		return nil
	}
	var out []string
	add := func(format string, args ...any) { out = append(out, fmt.Sprintf(format, args...)) }
	c := d.Cause
	if d.Review {
		add("正在复核上一次提交。同一页面保留双耳核对依据 %t。不能再次提交。", d.KnownPair)
	}
	if why, ok := causeLabel[c.Why]; ok {
		extra := ""
		switch c.Why {
		case "http", "length", "url", "content":
			if c.Detail >= 100 && c.Detail <= 599 {
				extra = fmt.Sprintf(" HTTP %d", c.Detail)
			}
		case "layout":
			if in(c.Detail, 0, 10) {
				extra = fmt.Sprintf(" 分区表第 %d 行", c.Detail+1)
			}
		case "nvdm-key", "nvdm-duplicate":
			if in(c.Detail, 0, 2) {
				extra = " " + []string{"FC04", "FB03", "FB00"}[c.Detail]
			}
		case "identity-format", "identity-value":
			if in(c.Detail, 0, 1) {
				extra = fmt.Sprintf(" 第 %d 项", c.Detail+1)
			}
		case "archive-crc", "archive-manifest", "archive-format", "archive-coverage", "archive-sha":
			if in(c.Detail, 0, 3) {
				extra = " " + []string{"连接耳镜像", "连接耳清单", "另一耳镜像", "另一耳清单"}[c.Detail]
			}
		case "routes":
			if in(c.Detail, 0, 2) {
				extra = " " + []string{"无目标", "回复不完整", "多个目标"}[c.Detail]
			}
		case "blank-data":
			if in(c.Detail, 0, 1) {
				extra = " " + []string{"非空白", "空白"}[c.Detail]
			}
		}
		add("停止点 · %s %s%s%s。", ear(c.Ear), why, offset(c.At), extra)
	}
	if d.Group != "-" {
		add("浏览器异常类别 %s。", d.Group)
	}
	if d.Hidden || d.Backgrounds > 0 {
		add("本次切入后台 %d 次，停止时位于后台 %t。仅为时间关联。", d.Backgrounds, d.Hidden)
	}
	if d.Ears[0].Version != "-" && d.Ears[1].Version != "-" && d.Ears[0].Version != d.Ears[1].Version {
		add("双耳版本差异 · 连接耳 %s，另一耳 %s。", d.Ears[0].Version, d.Ears[1].Version)
	}
	if d.Ears[0].Build != "-" && d.Ears[1].Build != "-" && d.Ears[0].Build != d.Ears[1].Build {
		add("双耳构建差异 · 连接耳 %s，另一耳 %s。", d.Ears[0].Build, d.Ears[1].Build)
	}
	for i, v := range d.Ears {
		e := []Ear{p.A, p.B}[i]
		if v.Model != "-" && v.Model != "A3065" {
			add("%s 型号 %s，预期 A3065。", ear(i), v.Model)
		}
		if v.MCU != "-" && e.MCU != "-" && e.MCU != v.MCU {
			add("%s 主控从 %s 变为 %s。", ear(i), family(e.MCU), family(v.MCU))
		}
		if v.Boot != "-" && e.Boot != "-" && e.Boot != v.Boot {
			add("%s 启动程序在复查时发生变化。", ear(i))
		}
		if v.DSP != "-" && e.DSP != "-" && e.DSP != v.DSP {
			add("%s 音频程序在复查时发生变化。", ear(i))
		}
		if v.Level >= 0 && v.Level < 60 && v.Level != e.Level {
			add("%s 最新电量 %d%%，低于 60%%。", ear(i), v.Level)
		}
		if v.State >= 0 && v.State != e.State {
			add("当前%s 最新升级状态 0x%04X。", ear(i), v.State)
		}
		if v.Staged != "-" {
			add("当前%s 最近一次暂存包校验结果为%s。", ear(i), map[string]string{"match": "匹配", "other": "不匹配", "blank": "空白"}[v.Staged])
		}
		for j, x := range v.Identity {
			if in(x, 0, 3) {
				add("%s 识别记录第 %d 项%s。", ear(i), j+1, []string{"缺失", "长度异常", "全为零", "处于擦除态"}[x])
			}
		}
		for j, k := range e.Keys {
			if k == "--" && v.Old[j] >= 0 {
				add("%s %s 有效记录缺失，已校验的非当前记录 %d 条。", ear(i), []string{"FC04", "FB03", "FB00"}[j], v.Old[j])
			}
		}
		if v.Blocks != "-" && (i == 0 || v.Blocks != d.Ears[0].Blocks) {
			var where []string
			for n, b := range v.Blocks {
				if b == '?' {
					where = append(where, fmt.Sprintf("0x%06X", 0x1ca000+n*65536))
				}
			}
			if len(where) > 0 {
				add("未收录的主控与两版参考程序均不同的 64 KiB 分块共 %d 处。起始偏移 %s。不能据此生成或放行固件。", len(where), strings.Join(where, ", "))
			}
		}
	}
	// Report the identified failure first. Adjacent cancelled requests are
	// collateral, not additional hardware failures.
	for i := len(d.Events) - 1; i >= 0; i-- {
		v := d.Events[i]
		if v.Out == "ok" {
			continue
		}
		state := map[string]string{"timeout": "超时", "refused": "被拒绝", "invalid": "回复无效", "interrupted": "等待时中断", "failed": "发送失败", "unmatched": "未匹配"}[v.Out]
		if v.Status > 0 {
			state += fmt.Sprintf("，状态码 0x%02X", v.Status)
		}
		if v.Interim && v.Out == "timeout" {
			state += "，已有接收确认但未等到最终回复"
		}
		if one(v.Cmd, "0402 0403") && v.At < 0 && one(v.Out, "refused invalid unmatched") {
			state += "，并发回复未能定位到单页"
		}
		if v.Relay && !v.Interim && v.Depth > 1 {
			state += "，并发中不能单独归属转发确认"
		}
		add("指令 %s · %s%s，%d 毫秒后%s。", v.Cmd, ear(v.Ear), offset(v.At), v.Ms, state)
		break
	}
	if d.Pass >= 0 || d.Commit != "-" || one(p.Step, "staging first second switch verify staged committing sent") {
		add("两轮写入请求页数 %d / %d，收到匹配确认 %d / %d。页确认不能证明安装完成。", d.Sent[0], d.Sent[1], d.Ack[0], d.Ack[1])
		add("提交状态 · %s。", map[string]string{"-": "本次未观察到提交指令", "attempt": "已尝试提交，未收到有效回执，禁止重复提交", "refused": "提交被拒绝，先核实状态", "ack": "收到提交回执，仍需核实重启后的主控"}[d.Commit])
	}
	return out
}
func timeline(p Report) {
	d := p.Debug
	if d == nil {
		return
	}
	fmt.Printf("浏览器主版本 %d  备份路径 %s  连接通道 %d  切换通知 %d  读取页数 %v\n", d.Major, d.Backup, d.Channel, d.Switched, d.Pages)
	for i, x := range d.Ears {
		fmt.Printf("最近观测 %s  型号 %s  SDK %s  版本 %s  构建 %s  活跃配置块 %d\n", ear(i), x.Model, x.SDK, x.Version, x.Build, x.Active)
	}
	fmt.Printf("最近 %d / %d 条指令，按响应顺序。转发确认 %d，未关联回复 %d。负数代表未观测到。\n", len(d.Events), d.Count, d.Relayed, d.Ignored)
	for _, e := range d.Events {
		fmt.Printf("  #%d  %s  %s%s  %s  状态 %d  长度 %d  耗时 %dms  窗口 %d  前置确认 %t\n", e.Seq, e.Cmd, ear(e.Ear), offset(e.At), e.Out, e.Status, e.Size, e.Ms, e.Depth, e.Interim)
	}
}
