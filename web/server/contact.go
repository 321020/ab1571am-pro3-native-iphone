package main

import (
	"bytes"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"
)

// The service can seal contacts using the public key. Only the local owner
// command reads the private key. The HTTP API has no read or messaging method.
const pubFile = "/etc/pro3diag/contact.pub.pem"
const privFile = "/etc/pro3diag/contact.key.pem"

func publicKey() (*rsa.PublicKey, error) {
	b, e := os.ReadFile(pubFile)
	if e != nil {
		return nil, e
	}
	block, _ := pem.Decode(b)
	if block == nil {
		return nil, bad
	}
	key, e := x509.ParsePKIXPublicKey(block.Bytes)
	if e != nil {
		return nil, e
	}
	pk, ok := key.(*rsa.PublicKey)
	if !ok || pk.N.BitLen() != 3072 {
		return nil, bad
	}
	return pk, nil
}
func privateKey() (*rsa.PrivateKey, error) {
	b, e := os.ReadFile(privFile)
	if e != nil {
		return nil, e
	}
	block, _ := pem.Decode(b)
	if block == nil {
		return nil, bad
	}
	key, e := x509.ParsePKCS8PrivateKey(block.Bytes)
	if e != nil {
		return nil, e
	}
	sk, ok := key.(*rsa.PrivateKey)
	if !ok {
		return nil, bad
	}
	return sk, nil
}
func openContact(id, encoded string) (string, error) {
	sk, e := privateKey()
	if e != nil {
		return "", e
	}
	return unseal(sk, id, encoded)
}
func unseal(sk *rsa.PrivateKey, id, encoded string) (string, error) {
	sealed, e := base64.StdEncoding.DecodeString(encoded)
	if e != nil {
		return "", e
	}
	b, e := rsa.DecryptOAEP(sha256.New(), rand.Reader, sk, sealed, []byte("pro3-contact/"+id))
	if e != nil {
		return "", e
	}
	v := string(b)
	if !validContact(v) {
		return "", bad
	}
	return v, nil
}

var (
	phone  = regexp.MustCompile(`^(1[3-9][0-9]{9}|\+[1-9][0-9]{6,14})$`)
	wechat = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_-]{5,19}$`)
	email  = regexp.MustCompile(`^[A-Za-z0-9_+%-]+(\.[A-Za-z0-9_+%-]+)*@[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*\.[A-Za-z]{2,24}$`)
)

func validContact(s string) bool {
	return len(s) > 0 && len(s) <= 120 && (phone.MatchString(s) || wechat.MatchString(s) || email.MatchString(s) && strings.IndexByte(s, '@') <= 64)
}
func caseLabel(r Saved) string {
	if r.Status == "done" {
		return "已跟进"
	}
	if r.Contact == "" {
		return "旧版无联系方式"
	}
	return "待联系"
}

type contactForm struct {
	V       int             `json:"v"`
	Ticket  string          `json:"ticket"`
	Contact string          `json:"contact"`
	Report  json.RawMessage `json:"report"`
}

func identity(via, ticket, contact string) (string, string) {
	key := sha256.Sum256([]byte("pro3-contact-v3/" + via + "/" + ticket))
	proof := sha256.Sum256([]byte("pro3-request-v3/" + via + "/" + ticket + "/" + contact))
	return alphabet.EncodeToString(key[:10]), hex.EncodeToString(proof[:])
}
func handleCase(s *storage, w http.ResponseWriter, via string, raw []byte) {
	var form contactForm
	if json.Unmarshal(raw, &form) != nil || form.V != 3 || len(form.Ticket) != 64 || !hash.MatchString(form.Ticket) || !validContact(form.Contact) {
		w.WriteHeader(400)
		return
	}
	canonical, err := json.Marshal(form)
	if err != nil || !bytes.Equal(canonical, raw) {
		w.WriteHeader(400)
		return
	}
	p, err := decode(form.Report)
	if err != nil || (via == "ios") != (p.Source == "ios") || !in(p.Web, 10, 14) || one(p.Issue, "D000 D101") {
		w.WriteHeader(400)
		return
	}
	id, proof := identity(via, form.Ticket, form.Contact)
	s.mu.Lock()
	defer s.mu.Unlock()
	if prev, e := load(s.dir, id); e == nil {
		old, _ := json.Marshal(prev.Payload)
		if prev.Origin != via || subtle.ConstantTimeCompare([]byte(proof), []byte(prev.TicketHash)) != 1 || !bytes.Equal(old, form.Report) {
			w.WriteHeader(409)
			return
		}
	} else {
		if s.key == nil || s.count >= maxRecords {
			w.WriteHeader(503)
			return
		}
		cipher, err := rsa.EncryptOAEP(sha256.New(), rand.Reader, s.key, []byte(form.Contact), []byte("pro3-contact/"+id))
		if err != nil {
			w.WriteHeader(503)
			return
		}
		row := Saved{Time: time.Now().Unix(), Origin: via, Payload: p, TicketHash: proof, Status: "received", Contact: base64.StdEncoding.EncodeToString(cipher)}
		if p.wantsProgram() {
			row.ProgramProof = ticketProof(via, form.Ticket)
		}
		if writeCase(s.dir, id, row, false) != nil {
			w.WriteHeader(503)
			return
		}
		s.count++
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(201)
	if p.wantsProgram() {
		w.Write([]byte(`{"received":true,"firmware":"ready"}`))
		return
	}
	w.Write([]byte(`{"received":true}`))
}
