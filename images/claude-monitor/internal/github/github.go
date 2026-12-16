// Package github raises, updates and closes the monitor's issues on the configuration repository, as a GitHub App.
// It signs the App's JWT itself, with the standard library, and caches the installation token until shortly before it
// expires.
package github

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Issue is the part of a GitHub issue the monitor uses
type Issue struct {
	Number    int       `json:"number"`
	Title     string    `json:"title"`
	Body      string    `json:"body"`
	State     string    `json:"state"`
	HTMLURL   string    `json:"html_url"`
	UpdatedAt time.Time `json:"updated_at"`
	Comments  int       `json:"comments"`
	Labels    []struct {
		Name string `json:"name"`
	} `json:"labels"`
	PullRequest *struct{} `json:"pull_request,omitempty"`
}

// HasLabel is whether the issue has the label
func (i Issue) HasLabel(name string) bool {
	for _, l := range i.Labels {
		if l.Name == name {
			return true
		}
	}
	return false
}

// Client is a GitHub App's client for one repository
type Client struct {
	apiURL         string
	appID          string
	installationID string
	key            *rsa.PrivateKey
	owner, repo    string
	http           *http.Client
	now            func() time.Time

	mu      sync.Mutex
	token   string
	expires time.Time
}

// ParsePrivateKey reads an RSA private key, PKCS#1 or PKCS#8 PEM, as GitHub gives Apps
func ParsePrivateKey(pemBytes []byte) (*rsa.PrivateKey, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("the GitHub App private key isn't PEM")
	}
	if k, err := x509.ParsePKCS1PrivateKey(block.Bytes); err == nil {
		return k, nil
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, fmt.Errorf("the GitHub App private key can't be read: %w", err)
	}
	rsaKey, ok := k.(*rsa.PrivateKey)
	if !ok {
		return nil, errors.New("the GitHub App private key isn't an RSA key")
	}
	return rsaKey, nil
}

// New makes a client for owner/repo, installationID may be empty, it is then looked up
func New(apiURL, appID, installationID string, key *rsa.PrivateKey, repository string) (*Client, error) {
	owner, repo, ok := strings.Cut(repository, "/")
	if !ok || appID == "" || key == nil {
		return nil, errors.New("the GitHub client needs owner/repo, the App's ID and its private key")
	}
	return &Client{
		apiURL: strings.TrimSuffix(apiURL, "/"), appID: appID, installationID: installationID, key: key,
		owner: owner, repo: repo, http: &http.Client{Timeout: 30 * time.Second}, now: time.Now,
	}, nil
}

// Repository is owner/repo
func (c *Client) Repository() string { return c.owner + "/" + c.repo }

// jwt is the App's JSON Web Token, RS256, valid for 9 minutes, backdated a minute for clock drift
func (c *Client) jwt() (string, error) {
	now := c.now()
	enc := base64.RawURLEncoding
	header := enc.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	claims, err := json.Marshal(map[string]any{
		"iat": now.Add(-time.Minute).Unix(),
		"exp": now.Add(9 * time.Minute).Unix(),
		"iss": c.appID,
	})
	if err != nil {
		return "", err
	}
	signing := header + "." + enc.EncodeToString(claims)
	sum := sha256.Sum256([]byte(signing))
	sig, err := rsa.SignPKCS1v15(rand.Reader, c.key, crypto.SHA256, sum[:])
	if err != nil {
		return "", err
	}
	return signing + "." + enc.EncodeToString(sig), nil
}

// Error is a GitHub API error response
type Error struct {
	Status int
	Method string
	Path   string
	Body   string
}

func (e *Error) Error() string {
	return fmt.Sprintf("GitHub API %s %s: %d %s", e.Method, e.Path, e.Status, e.Body)
}

func (c *Client) do(ctx context.Context, method, path, auth string, in, out any) error {
	var body io.Reader
	if in != nil {
		b, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.apiURL+path, body)
	if err != nil {
		return err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	req.Header.Set("User-Agent", "claude-monitor")
	req.Header.Set("Authorization", auth)
	if in != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 10<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode >= 300 {
		// The path, not the full URL, and the body GitHub returned, which has no credentials
		msg := strings.TrimSpace(string(b))
		if len(msg) > 500 {
			msg = msg[:500]
		}
		return &Error{Status: resp.StatusCode, Method: method, Path: strings.SplitN(path, "?", 2)[0], Body: msg}
	}
	if out != nil && len(b) > 0 {
		return json.Unmarshal(b, out)
	}
	return nil
}

// installationToken is the installation's access token, from the cache if it has more than 5 minutes left
func (c *Client) installationToken(ctx context.Context) (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != "" && c.now().Add(5*time.Minute).Before(c.expires) {
		return c.token, nil
	}
	jwt, err := c.jwt()
	if err != nil {
		return "", err
	}
	auth := "Bearer " + jwt
	if c.installationID == "" {
		var inst struct {
			ID int64 `json:"id"`
		}
		if err := c.do(ctx, http.MethodGet, fmt.Sprintf("/repos/%s/%s/installation", c.owner, c.repo), auth, nil, &inst); err != nil {
			return "", fmt.Errorf("the GitHub App isn't installed on %s/%s: %w", c.owner, c.repo, err)
		}
		c.installationID = strconv.FormatInt(inst.ID, 10)
	}
	var tok struct {
		Token     string    `json:"token"`
		ExpiresAt time.Time `json:"expires_at"`
	}
	if err := c.do(ctx, http.MethodPost, fmt.Sprintf("/app/installations/%s/access_tokens", c.installationID), auth, nil, &tok); err != nil {
		return "", err
	}
	c.token, c.expires = tok.Token, tok.ExpiresAt
	return c.token, nil
}

func (c *Client) api(ctx context.Context, method, path string, in, out any) error {
	token, err := c.installationToken(ctx)
	if err != nil {
		return err
	}
	return c.do(ctx, method, fmt.Sprintf("/repos/%s/%s%s", c.owner, c.repo, path), "token "+token, in, out)
}

// EnsureLabel creates the label if the repository doesn't have it
func (c *Client) EnsureLabel(ctx context.Context, name, color, description string) error {
	err := c.api(ctx, http.MethodGet, "/labels/"+url.PathEscape(name), nil, nil)
	var ghErr *Error
	if err == nil || !errors.As(err, &ghErr) || ghErr.Status != http.StatusNotFound {
		return err
	}
	err = c.api(ctx, http.MethodPost, "/labels", map[string]string{"name": name, "color": color, "description": description}, nil)
	if errors.As(err, &ghErr) && ghErr.Status == http.StatusUnprocessableEntity {
		return nil // created meanwhile
	}
	return err
}

// OpenIssues are the repository's open issues with the label, not pull requests
func (c *Client) OpenIssues(ctx context.Context, label string) ([]Issue, error) {
	var all []Issue
	for page := 1; page <= 20; page++ {
		var issues []Issue
		path := fmt.Sprintf("/issues?state=open&labels=%s&per_page=100&page=%d", url.QueryEscape(label), page)
		if err := c.api(ctx, http.MethodGet, path, nil, &issues); err != nil {
			return nil, err
		}
		for _, i := range issues {
			if i.PullRequest == nil {
				all = append(all, i)
			}
		}
		if len(issues) < 100 {
			break
		}
	}
	return all, nil
}

// GetIssue gets an issue
func (c *Client) GetIssue(ctx context.Context, number int) (Issue, error) {
	var i Issue
	err := c.api(ctx, http.MethodGet, fmt.Sprintf("/issues/%d", number), nil, &i)
	return i, err
}

// CreateIssue opens an issue with the labels
func (c *Client) CreateIssue(ctx context.Context, title, body string, labels []string) (Issue, error) {
	var i Issue
	err := c.api(ctx, http.MethodPost, "/issues", map[string]any{"title": title, "body": body, "labels": labels}, &i)
	return i, err
}

// Comment adds a comment to an issue
func (c *Client) Comment(ctx context.Context, number int, body string) error {
	return c.api(ctx, http.MethodPost, fmt.Sprintf("/issues/%d/comments", number), map[string]string{"body": body}, nil)
}

// Close closes an issue as completed
func (c *Client) Close(ctx context.Context, number int) error {
	return c.api(ctx, http.MethodPatch, fmt.Sprintf("/issues/%d", number),
		map[string]string{"state": "closed", "state_reason": "completed"}, nil)
}

// RemoveLabel removes a label from an issue, it isn't an error if the issue doesn't have it
func (c *Client) RemoveLabel(ctx context.Context, number int, label string) error {
	err := c.api(ctx, http.MethodDelete, fmt.Sprintf("/issues/%d/labels/%s", number, url.PathEscape(label)), nil, nil)
	var ghErr *Error
	if errors.As(err, &ghErr) && ghErr.Status == http.StatusNotFound {
		return nil
	}
	return err
}

// Comments are the bodies of an issue's latest comments, at most n, oldest first
func (c *Client) Comments(ctx context.Context, number, n int) ([]string, error) {
	var issue Issue
	if err := c.api(ctx, http.MethodGet, fmt.Sprintf("/issues/%d", number), nil, &issue); err != nil {
		return nil, err
	}
	var comments []struct {
		Body string `json:"body"`
		User struct {
			Login string `json:"login"`
		} `json:"user"`
	}
	// The last page of 100, and the one before it when the last has fewer than n
	last := max(1, (issue.Comments+99)/100)
	for page := last; page >= 1 && page >= last-1; page-- {
		var batch []struct {
			Body string `json:"body"`
			User struct {
				Login string `json:"login"`
			} `json:"user"`
		}
		if err := c.api(ctx, http.MethodGet, fmt.Sprintf("/issues/%d/comments?per_page=100&page=%d", number, page), nil, &batch); err != nil {
			return nil, err
		}
		comments = append(batch, comments...)
		if len(comments) >= n {
			break
		}
	}
	if len(comments) > n {
		comments = comments[len(comments)-n:]
	}
	out := make([]string, 0, len(comments))
	for _, cm := range comments {
		out = append(out, fmt.Sprintf("%s: %s", cm.User.Login, cm.Body))
	}
	return out, nil
}
