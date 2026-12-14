package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/mail"
	"os"
	"regexp"
	"strings"
	"time"
)

var cst = time.FixedZone("CST", 8*3600)
var accountID = regexp.MustCompile(`^[0-9a-f]{32}$`)
var tokenShape = regexp.MustCompile(`^[a-zA-Z0-9_./~+=-]{15,512}$`)

type config struct {
	provider, from, to, account, key string
}

func settings() config {
	return config{os.Getenv("PRO3_PROVIDER"), os.Getenv("PRO3_FROM"), os.Getenv("PRO3_TO"), os.Getenv("PRO3_CF_ACCOUNT"), os.Getenv("PRO3_MAIL_KEY")}
}
func addressOK(v string) bool {
	a, err := mail.ParseAddress(v)
	return err == nil && a.Name == "" && a.Address == v && !strings.ContainsAny(v, "\n\r,;<>") && len(v) <= 254
}
func (c config) validate() error {
	if !addressOK(c.to) {
		return errors.New("owner mailbox not configured")
	}
	if c.provider == "queue" {
		return nil
	}
	if !addressOK(c.from) || !tokenShape.MatchString(c.key) {
		return errors.New("sender or authorization missing")
	}
	if c.provider == "resend" && strings.HasPrefix(c.key, "re_") {
		return nil
	}
	if c.provider == "cloudflare" && accountID.MatchString(c.account) {
		return nil
	}
	return errors.New("unknown or incomplete mail provider")
}

type message struct {
	From    string   `json:"from"`
	To      []string `json:"to"`
	Subject string   `json:"subject"`
	Text    string   `json:"text"`
}

func compose(c config, n notice) message {
	m := message{From: c.from, To: []string{c.to}}
	e := n.Event
	when := time.UnixMilli(e.At).In(cst).Format("2006-01-02 15:04:05")
	if n.Kind == "test" {
		m.Subject = "【测试】Pro 3 刷机邮件提醒"
		m.Text = "这是一封投递测试，没有真实用户故障。\n\n双耳安装复核成功，或操作失败后仍未恢复、刷写长时间没有新进度时，会向此邮箱发送提醒。仅打开页面、主动暂停、取消和只保存备份不会触发提醒。\n\n测试时间（北京时间） " + when + "\n\n此信来自 Pro 3 固件助手。"
		return m
	}
	step := stepLabel[e.Step]
	var summary, advice string
	switch n.Kind {
	case "complete":
		m.Subject = "【Pro 3】已复核安装 · " + targetLabel[e.Target]
		summary = "客户端报告两耳的主控校验和安装状态均已通过复核。"
		advice = "无需重复刷写。弹窗、音质等体验仍需用户实际确认。"
	case "failed":
		m.Subject = "【Pro 3】操作失败 · " + step + " · " + e.Code
		summary = "客户端报告操作失败，2 分钟内未观察到恢复。"
		advice = "错误 " + e.Code + " · " + reasonLabel[e.Code] + "。"
	case "idle":
		m.Subject = "【Pro 3】疑似卡住 · " + step
		summary = "操作已开始，至少 15 分钟没有收到新进度。"
		advice = "断网、应用退出或关闭统计也可能造成记录中断。"
	case "pending":
		m.Subject = "【Pro 3】待复核 · 提交后 30 分钟没有新进度"
		summary = "安装已进入提交阶段，尚未收到成功复核的记录。"
		advice = "可能已安装。应先重连复核，切勿重复提交。"
	}
	if n.Kind != "complete" && has(e.Step, "staging first switch second verify staged committing sent reboot") && n.Kind != "pending" {
		advice += " 可能已经写入。请先复核，切勿重复提交。"
	}
	m.Text = fmt.Sprintf("%s\n%s\n\n事件时间（北京时间） %s\n来源  %s\n目标  %s\n最近步骤  %s · %d%%\n流程编号  %s\n\n可在私有运维终端查看本次记录。\npro3-diag flow %s\n\n只根据客户端事件判断，邮件不含用户联系方式、配对信息或备份。", summary, advice, when, clientLabel[e.Client], targetLabel[e.Target], step, e.Percent, e.Run, e.Run)
	return m
}

type result string

const (
	accepted  result = "accepted"
	temporary result = "retryable"
	rejected  result = "rejected"
	uncertain result = "unknown"
)

type sender func(context.Context, notice, string) result

func sendVia(c config, transport http.RoundTripper) sender {
	client := http.Client{Timeout: 20 * time.Second, Transport: transport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return func(ctx context.Context, n notice, key string) result {
		if c.validate() != nil || c.provider == "queue" {
			return rejected
		}
		url := "https://api.resend.com/emails"
		if c.provider == "cloudflare" {
			url = "https://api.cloudflare.com/client/v4/accounts/" + c.account + "/email/sending/send"
		}
		raw, err := json.Marshal(compose(c, n))
		if err != nil {
			return rejected
		}
		req, err := http.NewRequestWithContext(ctx, "POST", url, bytes.NewReader(raw))
		if err != nil {
			return rejected
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+c.key)
		req.Header.Set("User-Agent", "Pro3-Operator-Alerts/1.0")
		if c.provider == "resend" {
			req.Header.Set("Idempotency-Key", "pro3/"+key)
		}
		reply, err := client.Do(req)
		if err != nil {
			return uncertain
		}
		defer reply.Body.Close()
		data, err := io.ReadAll(io.LimitReader(reply.Body, 65537))
		if reply.StatusCode == 429 {
			return temporary
		}
		if err != nil || len(data) > 65536 || reply.StatusCode >= 500 {
			return uncertain
		}
		if reply.StatusCode < 200 || reply.StatusCode > 299 {
			return rejected
		}
		if c.provider == "resend" {
			var a struct {
				ID string `json:"id"`
			}
			if json.Unmarshal(data, &a) == nil && a.ID != "" {
				return accepted
			}
		} else {
			var a struct {
				Success bool `json:"success"`
				Result  struct {
					ID         string   `json:"message_id"`
					Delivered  []string `json:"delivered"`
					Queued     []string `json:"queued"`
					Suppressed []string `json:"suppressed_recipients"`
				} `json:"result"`
			}
			if json.Unmarshal(data, &a) == nil && a.Success && a.Result.ID != "" {
				if len(a.Result.Suppressed) > 0 {
					return rejected
				}
				for _, addr := range append(a.Result.Delivered, a.Result.Queued...) {
					if strings.EqualFold(addr, c.to) {
						return accepted
					}
				}
			}
		}
		return uncertain
	}
}
func stableKey(n notice) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(fmt.Sprintf("flow-mail-v1/%s/%d", n.key(), n.Event.At))))
}
