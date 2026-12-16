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
	"slices"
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
	case path == "/repos/p/app/installation":
		f.checkJWT(auth)
		fmt.Fprint(w, `{"id": 100}`)
		return
	case path == "/repos/o/other/installation":
		f.t.Errorf("the installation of a repository with the same owner shouldn't be looked up")
		return
	case path == "/app/installations/99/access_tokens", path == "/app/installations/100/access_tokens":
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
	case r.Method == http.MethodPost && (path == "/repos/p/app/issues" || path == "/repos/o/other/issues"):
		fmt.Fprint(w, `{"number": 1, "state": "open"}`)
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
	issue, err := c.CreateIssue(ctx, "title", "body", []string{"claude-monitor", "claude"}, nil)
	if err != nil || issue.Number != 7 {
		t.Fatalf("create: %v %+v", err, issue)
	}
	if f.created["title"] != "title" || len(f.created["labels"].([]any)) != 2 || f.created["assignees"] != nil {
		t.Errorf("unexpected create request %v", f.created)
	}
	if _, err := c.CreateIssue(ctx, "title", "body", []string{"claude"}, []string{"oncall"}); err != nil {
		t.Fatal(err)
	}
	if a, _ := f.created["assignees"].([]any); len(a) != 1 || a[0] != "oncall" {
		t.Errorf("the issue should be assigned, got %v", f.created)
	}
	if err := c.Comment(ctx, 7, "hello"); err != nil {
		t.Fatal(err)
	}
	if err := c.Close(ctx, 7); err != nil {
		t.Fatal(err)
	}
	if err := c.Comment(ctx, 8, "hello"); err == nil || !strings.Contains(err.Error(), "404") {
		t.Errorf("expected a 404, got %v", err)
	}
	if f.tokens != 1 {
		t.Errorf("the installation token should be cached, %d were made", f.tokens)
	}
}

func TestForRepo(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	// The same owner: its installation, found once for o/r, isn't looked up again
	if _, err := c.OpenIssues(ctx, "claude-monitor"); err != nil {
		t.Fatal(err)
	}
	same, err := c.ForRepo("o/other")
	if err != nil {
		t.Fatal(err)
	}
	if same.Repository() != "o/other" {
		t.Errorf("unexpected repository %s", same.Repository())
	}
	if _, err := same.CreateIssue(ctx, "t", "b", nil, nil); err != nil {
		t.Fatal(err)
	}
	// Another owner: its own installation
	other, err := c.ForRepo("p/app")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := other.CreateIssue(ctx, "t", "b", nil, nil); err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(f.requests, "GET /repos/p/app/installation") || !slices.Contains(f.requests, "POST /app/installations/100/access_tokens") {
		t.Errorf("the other owner's installation should be looked up: %v", f.requests)
	}
	if _, err := c.ForRepo("not-a-repo"); err == nil {
		t.Error("expected an error for a repository that isn't owner/repo")
	}
}

func TestTokenRefresh(t *testing.T) {
	c, f := setup(t)
	ctx := context.Background()
	if err := c.Comment(ctx, 7, "a"); err != nil {
		t.Fatal(err)
	}
	// An hour later the token is near its expiry
	c.now = func() time.Time { return time.Now().Add(56 * time.Minute) }
	if err := c.Comment(ctx, 7, "b"); err != nil {
		t.Fatal(err)
	}
	if f.tokens != 2 {
		t.Errorf("the token should be refreshed near its expiry, %d were made", f.tokens)
	}
}
