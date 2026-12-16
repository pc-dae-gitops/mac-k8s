package github

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeGitHub struct {
	t        *testing.T
	key      *rsa.PublicKey
	mu       sync.Mutex
	requests []string
	tokens   int
	labels   map[string]bool
	created  map[string]any
}

func (f *fakeGitHub) checkJWT(auth string) {
	parts := strings.Split(strings.TrimPrefix(auth, "Bearer "), ".")
	if len(parts) != 3 {
		f.t.Fatalf("not a JWT: %s", auth)
	}
	sig, _ := base64.RawURLEncoding.DecodeString(parts[2])
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if err := rsa.VerifyPKCS1v15(f.key, crypto.SHA256, sum[:], sig); err != nil {
		f.t.Fatalf("the JWT's signature is wrong: %v", err)
	}
	claims, _ := base64.RawURLEncoding.DecodeString(parts[1])
	var c map[string]any
	_ = json.Unmarshal(claims, &c)
	if c["iss"] != "42" {
		f.t.Fatalf("the JWT's issuer is %v", c["iss"])
	}
}

func (f *fakeGitHub) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.RequestURI())
	auth := r.Header.Get("Authorization")
	path := r.URL.Path
	switch {
	case path == "/repos/o/r/installation":
		f.checkJWT(auth)
		fmt.Fprint(w, `{"id": 99}`)
		return
	case path == "/app/installations/99/access_tokens":
		f.checkJWT(auth)
		f.tokens++
		fmt.Fprintf(w, `{"token": "tok%d", "expires_at": %q}`, f.tokens, time.Now().Add(time.Hour).Format(time.RFC3339))
		return
	}
	if !strings.HasPrefix(auth, "token tok") {
		http.Error(w, `{"message":"Bad credentials"}`, http.StatusUnauthorized)
		return
	}
	switch {
	case r.Method == http.MethodGet && strings.HasPrefix(path, "/repos/o/r/labels/"):
		if !f.labels[strings.TrimPrefix(path, "/repos/o/r/labels/")] {
			http.Error(w, `{"message":"Not Found"}`, http.StatusNotFound)
		}
	case r.Method == http.MethodPost && path == "/repos/o/r/labels":
		var body map[string]string
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.labels[body["name"]] = true
		w.WriteHeader(http.StatusCreated)
	case r.Method == http.MethodGet && path == "/repos/o/r/issues":
		page := r.URL.Query().Get("page")
		var issues []string
		if page == "1" {
			for i := 1; i <= 100; i++ {
				issues = append(issues, fmt.Sprintf(`{"number": %d, "state": "open"}`, i))
			}
		} else {
			issues = append(issues, `{"number": 101, "state": "open"}`, `{"number": 102, "pull_request": {}}`)
		}
		fmt.Fprintf(w, "[%s]", strings.Join(issues, ","))
	case r.Method == http.MethodPost && path == "/repos/o/r/issues":
		b, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(b, &f.created)
		fmt.Fprint(w, `{"number": 7, "html_url": "https://github.com/o/r/issues/7", "state": "open"}`)
	case r.Method == http.MethodGet && path == "/repos/o/r/issues/7":
		fmt.Fprint(w, `{"number": 7, "state": "open", "comments": 150, "labels": [{"name": "claude"}]}`)
	case r.Method == http.MethodGet && path == "/repos/o/r/issues/7/comments":
		page := r.URL.Query().Get("page")
		n := 100
		if page == "2" {
			n = 50
		}
		var comments []string
		for i := 1; i <= n; i++ {
			comments = append(comments, fmt.Sprintf(`{"body": "p%s-%d", "user": {"login": "bot"}}`, page, i))
		}
		fmt.Fprintf(w, "[%s]", strings.Join(comments, ","))
	case r.Method == http.MethodDelete && path == "/repos/o/r/issues/7/labels/claude":
		http.Error(w, `{"message":"Label does not exist"}`, http.StatusNotFound)
	case path == "/repos/o/r/issues/7/comments", path == "/repos/o/r/issues/7":
		fmt.Fprint(w, `{}`)
	default:
		http.Error(w, `{"message":"Not Found"}`, http.StatusNotFound)
	}
}

func setup(t *testing.T) (*Client, *fakeGitHub) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	pemBytes := pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)})
	parsed, err := ParsePrivateKey(pemBytes)
	if err != nil {
		t.Fatal(err)
	}
	f := &fakeGitHub{t: t, key: &key.PublicKey, labels: map[string]bool{"claude": true}}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	c, err := New(srv.URL, "42", "", parsed, "o/r")
	if err != nil {
		t.Fatal(err)
	}
	return c, f
}

func TestParsePKCS8(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	der, _ := x509.MarshalPKCS8PrivateKey(key)
	if _, err := ParsePrivateKey(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})); err != nil {
		t.Fatal(err)
	}
	if _, err := ParsePrivateKey([]byte("not a key")); err == nil {
		t.Fatal("expected an error")
	}
}

func TestIssues(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	if err := c.EnsureLabel(ctx, "claude", "FBCA04", ""); err != nil {
		t.Fatal(err)
	}
	if err := c.EnsureLabel(ctx, "claude-monitor", "D93F0B", ""); err != nil {
		t.Fatal(err)
	}
	if !f.labels["claude-monitor"] {
		t.Error("the missing label wasn't created")
	}
	issues, err := c.OpenIssues(ctx, "claude-monitor")
	if err != nil {
		t.Fatal(err)
	}
	if len(issues) != 101 {
		t.Errorf("expected 101 issues over two pages, without the pull request, got %d", len(issues))
	}
	issue, err := c.CreateIssue(ctx, "title", "body", []string{"claude-monitor", "claude"})
	if err != nil || issue.Number != 7 {
		t.Fatalf("create: %v %+v", err, issue)
	}
	if f.created["title"] != "title" || len(f.created["labels"].([]any)) != 2 {
		t.Errorf("unexpected create request %v", f.created)
	}
	got, err := c.GetIssue(ctx, 7)
	if err != nil || !got.HasLabel("claude") || got.HasLabel("other") {
		t.Fatalf("get: %v %+v", err, got)
	}
	comments, err := c.Comments(ctx, 7, 5)
	if err != nil {
		t.Fatal(err)
	}
	if len(comments) != 5 || comments[4] != "bot: p2-50" || comments[0] != "bot: p2-46" {
		t.Errorf("expected the latest 5 comments, from the last page, got %v", comments)
	}
	if err := c.Comment(ctx, 7, "hello"); err != nil {
		t.Fatal(err)
	}
	if err := c.Close(ctx, 7); err != nil {
		t.Fatal(err)
	}
	if err := c.RemoveLabel(ctx, 7, "claude"); err != nil {
		t.Errorf("removing a label the issue doesn't have isn't an error: %v", err)
	}
	if _, err := c.GetIssue(ctx, 8); err == nil || !strings.Contains(err.Error(), "404") {
		t.Errorf("expected a 404, got %v", err)
	}
	if f.tokens != 1 {
		t.Errorf("the installation token should be cached, %d were made", f.tokens)
	}
}

func TestTokenRefresh(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	if _, err := c.GetIssue(ctx, 7); err != nil {
		t.Fatal(err)
	}
	// An hour later the token is near its expiry
	c.now = func() time.Time { return time.Now().Add(56 * time.Minute) }
	if _, err := c.GetIssue(ctx, 7); err != nil {
		t.Fatal(err)
	}
	if f.tokens != 2 {
		t.Errorf("the token should be refreshed near its expiry, %d were made", f.tokens)
	}
}
