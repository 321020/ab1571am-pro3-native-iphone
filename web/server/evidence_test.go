package main

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
)

func TestV11ReplayVectors(t *testing.T) {
	fixtures := caseNames("check-")
	if len(fixtures) < 22 {
		t.Fatal("run contrast, stage and backup simulations", len(fixtures))
	}
	key := testKey(t)
	expected := map[string]string{
		"check-all-main.json":             "另一耳 FB03 实际 00，预期 01",
		"check-localMissing-main.json":    "非当前记录 1 条",
		"check-versions-contrast.json":    "另一耳 V310.1.865.10",
		"check-hashes-contrast.json":      "双耳主控程序的 SHA-256 不同",
		"check-ackTimeout-contrast.json":  "已有接收确认但未等到最终回复",
		"check-bareTimeout-contrast.json": "指令 0403 · 另一耳 偏移 0x7F8300",
		"check-crc-contrast.json":         "另一耳 配置记录校验和错误 偏移 0x00000C",
		"check-header-contrast.json":      "连接耳 配置块标记或格式版本异常 偏移 0x001000",
		"check-http-contrast.json":        "HTTP 503",
		"check-size-contrast.json":        "声明长度不符",
		"check-fragile-main.json":         "实时识别记录为空值或擦除态",
		"check-mismatch-main.json":        "实时读取的两耳识别记录相同",
		"check-swapped-main.json":         "两耳识别记录顺序与本次备份相反",
		"check-badDigest-main.json":       "配置区读回与耳机摘要不同",
		"check-partial-stage.json":        "两轮写入请求页数 8 / 0，收到匹配确认 6 / 0",
		"check-lostCommit-stage.json":     "已尝试提交，未收到有效回执",
		"check-decline2-stage.json":       "页数 6608 / 0",
		"check-refused-stage.json":        "状态码 0x0F",
		"check-echo-stage.json":           "设备没有确认快速传输模式",
		"check-download503-stage.json":    "HTTP 503",
		"check-bad-stage.json":            "分区读回与耳机计算的摘要不同",
		"check-invalid-zip.json":          "ZIP 大小不符",
	}
	var largest int
	for _, file := range fixtures {
		raw := caseData(t, file)
		p, e := decode(raw)
		if e != nil || p.Web != 11 || p.Debug == nil {
			t.Fatalf("bad %s %v", file, e)
		}
		s := &storage{dir: t.TempDir(), key: &key.PublicKey}
		b := form(raw, exampleContact)
		if len(b) > largest {
			largest = len(b)
		}
		if w := req(s, "POST", endpoint, site, "application/json", b); w.Code != 201 {
			t.Fatal(file, w.Code)
		}
		id, _ := identity("main", secret, exampleContact)
		v, e := load(s.dir, id)
		if e != nil {
			t.Fatal(file, e)
		}
		x, _ := json.Marshal(v.Payload)
		if !bytes.Equal(x, raw) {
			t.Fatal("roundtrip", file)
		}
		name := filepath.Base(file)
		result := strings.Join(replay(v.Payload), "\n")
		if want, ok := expected[name]; ok {
			if !strings.Contains(result, want) {
				t.Fatalf("%s missing %s in %s", name, want, result)
			}
			delete(expected, name)
		}
		if name == "check-bareTimeout-contrast.json" && strings.Contains(result, "已有接收确认") {
			t.Fatal("invented relay ACK")
		}
		if strings.Contains(result, exampleContact) {
			t.Fatal("disclosure")
		}
	}
	if len(expected) > 0 {
		t.Fatal("uncovered", expected)
	}
	t.Logf("replayed %d observations, largest payload %d", len(fixtures), largest)
}
func TestStrictV11Schema(t *testing.T) {
	raw := caseData(t, "check-all-main.json")
	s := &storage{dir: t.TempDir(), key: &testKey(t).PublicKey}
	for _, change := range []func(*Report){
		func(p *Report) { p.Web = 10 },
		func(p *Report) { p.Debug = nil },
		func(p *Report) { p.Debug.Cause.Why = "phone" },
		func(p *Report) { p.Debug.Cause.At = 8388608 },
		func(p *Report) { p.Debug.Ears[1].Blocks = strings.Repeat("a", 36) },
		func(p *Report) { p.Debug.Ears[1].Version = "12:34:56:78:90:ab" },
		func(p *Report) { p.Debug.Events[0].Cmd = "beef" },
		func(p *Report) { p.Debug.Events[0].At = 735 },
		func(p *Report) { p.Debug.Events[0].Size = 8197 },
		func(p *Report) { p.Debug.Events[0].Out = "anything" },
		func(p *Report) { p.Debug.Events[1].Seq = p.Debug.Events[0].Seq },
		func(p *Report) { p.Debug.Ack[1] = 11 },
		func(p *Report) { p.Debug.Events = append(p.Debug.Events, p.Debug.Events[0]) },
		func(p *Report) {
			p.Debug.Events[0].Cmd = "0a00"
			p.Debug.Events[0].At = -1
			p.Debug.Events[0].Status = 99
		},
	} {
		p, e := decode(raw)
		if e != nil {
			t.Fatal(e)
		}
		change(&p)
		b, _ := json.Marshal(p)
		if req(s, "POST", endpoint, site, "application/json", form(b, exampleContact)).Code != 400 {
			t.Fatal("invalid accepted")
		}
	}
	for _, b := range [][]byte{
		bytes.Replace(raw, []byte(`"debug":{`), []byte(`"debug":{"raw":"bad",`), 1),
		bytes.Replace(raw, []byte(`"debug":{`), []byte(`"debug":{"major":141,`), 1),
	} {
		if req(s, "POST", endpoint, site, "application/json", form(b, exampleContact)).Code != 400 {
			t.Fatal("extra key")
		}
	}
	if req(s, "POST", endpoint, site, "application/json", bytes.Repeat([]byte("x"), maxRequest+1)).Code != 413 {
		t.Fatal("oversize")
	}
	if s.count != 0 {
		t.Fatal("saved invalid report")
	}
}
