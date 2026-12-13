package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"regexp"
)

// These media types select a protocol, not a trusted client. Do not grant
// native requests CORS, and never accept a browser Origin on this path.
const iosReport = "application/vnd.helious.pro3.ios-v1+json"
const iosProgram = "application/vnd.helious.pro3.ios-v1.program"

type IOSDetail struct {
	App    string `json:"app"`
	Reason string `json:"reason"`
	Role   int    `json:"role"`
	Offset int    `json:"offset"`
}

var appVersion = regexp.MustCompile(`^(-|[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/[0-9]{1,10})$`)
var iosReasons = map[string]string{
	"permission": "蓝牙不可用或未授权", "connect": "连接未完成", "disconnect": "连接断开",
	"timeout": "蓝牙等待超时", "response": "回复异常或设备拒绝", "route": "未能确认对耳",
	"model": "平台或型号不匹配", "layout": "分区布局不匹配", "mismatch": "双耳或版本发生变化",
	"hardware": "启动或音频程序不兼容", "battery": "电量不足", "state": "升级状态不允许",
	"sample": "抽样相同且无法独立复核", "identity": "双耳身份未通过", "settings": "配置格式或校验异常",
	"integrity": "镜像或程序校验失败", "archive": "备份文件未通过", "export": "未能保存或读回备份",
	"download": "网络或包校验失败", "prepare": "安装准备未通过", "stage": "暂存未确认",
	"commit": "提交未确认", "receipt": "安装结果待复核", "background": "应用切到后台", "unknown": "其他错误",
}

func (p Report) validClient() bool {
	if p.Source != "ios" {
		return p.IOS == nil && one(p.Source, "web zip live") &&
			((p.Web < 11 && p.Debug == nil) || (p.Web >= 11 && p.Debug.valid()))
	}
	n := p.IOS
	return p.Web == 14 && p.Platform == "ios" && p.Browser == "other" &&
		p.Debug == nil && p.Extra != nil && n != nil && appVersion.MatchString(n.App) && iosReasons[n.Reason] != "" &&
		in(n.Role, -1, 1) && addr(n.Offset) && one(p.Model, "- A3065") &&
		(!p.wantsProgram() || p.Binding == "distinct") &&
		(n.Reason != "download" || p.Issue == "D304" && p.Step == "download" && p.Extra.Transfer != nil)
}

func (n IOSDetail) description() string {
	return fmt.Sprintf("iOS %s · %s。最近指令对应耳 %d，分区偏移 %d（-1 表示未知）。",
		n.App, iosReasons[n.Reason], n.Role, n.Offset)
}

// Swift's JSONEncoder uses sorted keys. Round-trip the typed schema first,
// then sort every object to enforce the same exact shape as the web endpoint.
// This rejects unknown and duplicate keys, surplus array elements and nulls.
func normalizeIOS(raw []byte) ([]byte, error) {
	var f struct {
		V       int    `json:"v"`
		Ticket  string `json:"ticket"`
		Contact string `json:"contact"`
		Report  Report `json:"report"`
	}
	if json.Unmarshal(raw, &f) != nil || f.Report.Source != "ios" {
		return nil, bad
	}
	typed, err := json.Marshal(f)
	if err != nil {
		return nil, bad
	}
	var fields map[string]any
	if json.Unmarshal(typed, &fields) != nil {
		return nil, bad
	}
	sorted, err := json.Marshal(fields)
	if err != nil || !bytes.Equal(sorted, raw) {
		return nil, bad
	}
	return typed, nil
}

func (s *storage) native(w http.ResponseWriter, r *http.Request) {
	if r.Method != "POST" || r.Header.Get("Content-Encoding") != "" {
		w.WriteHeader(403)
		return
	}
	if r.URL.Path == programEndpoint && r.Header.Get("Content-Type") == iosProgram {
		s.upload(w, r, "ios")
		return
	}
	if r.URL.Path != endpoint || r.Header.Get("Content-Type") != iosReport {
		w.WriteHeader(403)
		return
	}
	s.receiveReport(w, r, "ios")
}
