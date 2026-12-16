package bridge

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/github"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

var start = time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)

// fakeRepo is one repository's issues
type fakeRepo struct {
	name     string
	issues   map[int]*github.Issue
	assigned map[int][]string
	comments map[int][]string
	labels   []string
	err      error
}

func (f *fakeRepo) Repository() string { return f.name }
func (f *fakeRepo) EnsureLabel(_ context.Context, name, _, _ string) error {
	f.labels = append(f.labels, name)
	return nil
}
func (f *fakeRepo) OpenIssues(_ context.Context, label string) ([]github.Issue, error) {
	if f.err != nil {
		return nil, f.err
	}
	var out []github.Issue
	for _, i := range f.issues {
		if i.State == "open" && i.HasLabel(label) {
			out = append(out, *i)
		}
	}
	return out, nil
}
func (f *fakeRepo) CreateIssue(_ context.Context, title, body string, labels, assignees []string) (github.Issue, error) {
	n := len(f.issues) + 1
	i := &github.Issue{Number: n, Title: title, Body: body, State: "open"}
	for _, l := range labels {
		i.Labels = append(i.Labels, struct {
			Name string `json:"name"`
		}{l})
	}
	f.issues[n] = i
	f.assigned[n] = assignees
	return *i, nil
}
func (f *fakeRepo) Comment(_ context.Context, n int, body string) error {
	f.comments[n] = append(f.comments[n], body)
	return nil
}
func (f *fakeRepo) Close(_ context.Context, n int) error {
	f.issues[n].State = "closed"
	return nil
}

type harness struct {
	t     *testing.T
	cfg   *config.Config
	repos map[string]*fakeRepo
	b     *Bridge
	clock time.Time
}

func newHarness(t *testing.T, edit func(c *config.Config)) *harness {
	cfg := &config.Config{ClusterName: "kind-local", ConfigRepo: "o/config", Repositories: []string{"o/voters"}}
	if edit != nil {
		edit(cfg)
	}
	cfg.Defaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	h := &harness{t: t, cfg: cfg, repos: map[string]*fakeRepo{}, clock: start}
	repos := func(name string) (Issues, error) {
		r, ok := h.repos[name]
		if !ok {
			r = &fakeRepo{name: name, issues: map[int]*github.Issue{}, assigned: map[int][]string{}, comments: map[int][]string{}}
			h.repos[name] = r
		}
		return r, nil
	}
	h.b = New(cfg, repos, slog.New(slog.NewTextHandler(io.Discard, nil)))
	h.b.now = func() time.Time { return h.clock }
	h.b.watchdogSeen = start
	return h
}

func (h *harness) handle(a problem.Alert) {
	h.t.Helper()
	if err := h.b.Handle(context.Background(), a); err != nil {
		h.t.Fatal(err)
	}
}

func (h *harness) repo(name string) *fakeRepo {
	if r, ok := h.repos[name]; ok {
		return r
	}
	return &fakeRepo{issues: map[int]*github.Issue{}}
}

func alert(key, severity string, firing bool, labels map[string]string) problem.Alert {
	return problem.Alert{Key: key, Source: "alerts", Firing: firing, Severity: severity, Title: "Title " + key,
		Details: "Details of " + key, Labels: labels}
}

func labelNames(i *github.Issue) []string {
	var out []string
	for _, l := range i.Labels {
		out = append(out, l.Name)
	}
	return out
}

func TestRaiseCommentResolve(t *testing.T) {
	h := newHarness(t, nil)
	h.handle(alert("alerts/a", "warning", true, nil))
	cfgRepo := h.repo("o/config")
	if len(cfgRepo.issues) != 1 {
		t.Fatalf("expected one issue, got %d", len(cfgRepo.issues))
	}
	i := cfgRepo.issues[1]
	if i.Title != "[kind-local] Title alerts/a" || !strings.Contains(i.Body, "Details of alerts/a") ||
		!strings.Contains(i.Body, "<!-- claude-monitor cluster=kind-local source=alerts key=alerts/a -->") {
		t.Errorf("unexpected issue %+v", i)
	}
	if got := labelNames(i); !slices.Equal(got, []string{"claude-monitor", "claude"}) {
		t.Errorf("a warning goes to the agent only, got labels %v", got)
	}
	// Sent again while it fires: a comment on the same issue, not another issue
	h.handle(alert("alerts/a", "warning", true, nil))
	if len(cfgRepo.issues) != 1 || len(cfgRepo.comments[1]) != 1 || !strings.Contains(cfgRepo.comments[1][0], "Still firing") {
		t.Errorf("expected a comment on the issue, got %d issues and comments %v", len(cfgRepo.issues), cfgRepo.comments)
	}
	// Resolved: commented and closed
	h.handle(alert("alerts/a", "warning", false, nil))
	if i.State != "closed" || !strings.Contains(cfgRepo.comments[1][1], "Resolved") {
		t.Errorf("expected the issue resolved and closed, %s %v", i.State, cfgRepo.comments[1])
	}
	// Resolved again, or resolved with no issue: nothing
	h.handle(alert("alerts/a", "warning", false, nil))
	h.handle(alert("alerts/b", "warning", false, nil))
	if len(cfgRepo.comments[1]) != 2 || len(cfgRepo.issues) != 1 {
		t.Errorf("a resolve without an open issue should do nothing")
	}
	// Firing again once closed: a new issue
	h.handle(alert("alerts/a", "warning", true, nil))
	if len(cfgRepo.issues) != 2 {
		t.Errorf("expected a new issue once the old one was closed, got %d", len(cfgRepo.issues))
	}
}

func TestSeverityRoutes(t *testing.T) {
	h := newHarness(t, func(c *config.Config) {
		c.Routes = map[string]config.Route{config.SeverityCritical: {Assignees: []string{"oncall"}}}
	})
	h.handle(alert("alerts/crit", "critical", true, nil))
	h.handle(alert("alerts/info", "info", true, nil))
	r := h.repo("o/config")
	if len(r.issues) != 1 {
		t.Fatalf("info alerts aren't raised, expected 1 issue, got %d", len(r.issues))
	}
	if got := labelNames(r.issues[1]); !slices.Equal(got, []string{"claude-monitor", "claude", "needs-human"}) {
		t.Errorf("a critical alert goes to the agent and a human, got labels %v", got)
	}
	if !slices.Equal(r.assigned[1], []string{"oncall"}) {
		t.Errorf("expected the critical issue assigned to oncall, got %v", r.assigned[1])
	}
	if !slices.Contains(r.labels, "needs-human") {
		t.Errorf("the needs-human label should be made sure of, got %v", r.labels)
	}

	h = newHarness(t, func(c *config.Config) {
		c.Routes = map[string]config.Route{config.SeverityWarning: {Agent: new(bool)}}
	})
	h.handle(alert("alerts/w", "warning", true, nil))
	if got := labelNames(h.repo("o/config").issues[1]); !slices.Equal(got, []string{"claude-monitor"}) {
		t.Errorf("a warning without the agent should only have the monitor's label, got %v", got)
	}
}

func TestRepositoryRouting(t *testing.T) {
	h := newHarness(t, nil)
	h.handle(alert("alerts/app", "warning", true, map[string]string{"repo": "voters"}))
	h.handle(alert("alerts/full", "warning", true, map[string]string{"repo": "o/voters"}))
	h.handle(alert("alerts/bad", "warning", true, map[string]string{"repo": "evil/repo"}))
	if n := len(h.repo("o/voters").issues); n != 2 {
		t.Errorf("expected 2 issues on the app's repository, got %d", n)
	}
	cfgRepo := h.repo("o/config")
	if len(cfgRepo.issues) != 1 || !strings.Contains(cfgRepo.issues[1].Body, "isn't one of the monitor's repositories") {
		t.Errorf("an alert for a repository that isn't allowed goes to the configuration repository, with a note")
	}
	if _, ok := h.repos["evil/repo"]; ok {
		t.Error("the bridge mustn't touch a repository that isn't allowed")
	}
	// The resolve finds the issue in the same repository
	h.handle(alert("alerts/app", "warning", false, map[string]string{"repo": "voters"}))
	if h.repo("o/voters").issues[1].State != "closed" {
		t.Error("the app's issue should be closed")
	}
}

func TestMaxOpenIssuesOtherClustersAndCommentOnResolve(t *testing.T) {
	h := newHarness(t, func(c *config.Config) {
		c.MaxOpenIssues = 2
		c.OnResolved = config.OnResolvedComment
	})
	r := &fakeRepo{name: "o/config", issues: map[int]*github.Issue{}, assigned: map[int][]string{}, comments: map[int][]string{}}
	h.repos["o/config"] = r
	// Another cluster's open issue doesn't count, nor is it touched
	r.issues[1] = &github.Issue{Number: 1, State: "open", Body: "<!-- claude-monitor cluster=other source=alerts key=alerts/a -->",
		Labels: []struct {
			Name string `json:"name"`
		}{{"claude-monitor"}}}
	for _, k := range []string{"alerts/a", "alerts/b", "alerts/c"} {
		h.handle(alert(k, "warning", true, nil))
	}
	if len(r.issues) != 3 || len(r.comments[1]) != 0 {
		t.Fatalf("expected 2 new issues, the third waiting, and the other cluster's untouched, got %d issues", len(r.issues))
	}
	// Resolved, with onResolved comment: the issue stays open, so the third still waits
	h.handle(alert("alerts/a", "warning", false, nil))
	if r.issues[2].State != "open" || len(r.comments[2]) != 1 {
		t.Errorf("onResolved comment should leave the issue open with a comment")
	}
	h.handle(alert("alerts/c", "warning", true, nil))
	if len(r.issues) != 3 {
		t.Error("the third alert should still wait")
	}
	r.issues[2].State = "closed"
	h.handle(alert("alerts/c", "warning", true, nil))
	if len(r.issues) != 4 {
		t.Error("the third alert should be raised once there is room")
	}
}

func TestGitHubErrorsAreReturned(t *testing.T) {
	h := newHarness(t, nil)
	h.repos["o/config"] = &fakeRepo{name: "o/config", err: errors.New("GitHub is down")}
	if err := h.b.Handle(context.Background(), alert("alerts/a", "warning", true, nil)); err == nil {
		t.Error("expected the error, so the sender tries again")
	}
}

func TestWatchdog(t *testing.T) {
	h := newHarness(t, func(c *config.Config) { c.Watchdog.Timeout = &config.Duration{Duration: 15 * time.Minute} })
	ctx := context.Background()
	watchdog := alert("alerts/wd", "none", true, map[string]string{"alertname": "Watchdog"})
	h.handle(watchdog)
	if _, ok := h.repos["o/config"]; ok {
		t.Fatal("the Watchdog alert itself is never raised")
	}
	h.clock = start.Add(10 * time.Minute)
	h.handle(watchdog)
	h.clock = start.Add(20 * time.Minute)
	if err := h.b.CheckWatchdog(ctx); err != nil {
		t.Fatal(err)
	}
	if _, ok := h.repos["o/config"]; ok {
		t.Fatal("the Watchdog arrived 10 minutes ago, within its timeout")
	}
	h.clock = start.Add(26 * time.Minute)
	for range 2 {
		if err := h.b.CheckWatchdog(ctx); err != nil {
			t.Fatal(err)
		}
	}
	r := h.repo("o/config")
	if len(r.issues) != 1 || !strings.Contains(r.issues[1].Title, "Alerting has stopped") || len(r.comments[1]) != 0 {
		t.Fatalf("expected one issue that alerting has stopped, got %+v %v", r.issues, r.comments)
	}
	h.handle(watchdog)
	if err := h.b.CheckWatchdog(ctx); err != nil {
		t.Fatal(err)
	}
	if r.issues[1].State != "closed" {
		t.Error("the watchdog's issue should be resolved when the alert arrives again")
	}
	if st := h.b.Status(); st["watchdog"] == nil {
		t.Errorf("the status should show the watchdog: %v", st)
	}
}

func TestOpenIssues(t *testing.T) {
	h := newHarness(t, nil)
	h.handle(problem.Alert{Key: "k8s/CrashLoopBackOff/x", Source: "k8s", Firing: true, Severity: "critical", Title: "x"})
	h.handle(alert("alerts/a", "warning", true, nil))
	got, err := h.b.OpenIssues(context.Background(), "k8s")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Key != "k8s/CrashLoopBackOff/x" || got[0].Source != "k8s" {
		t.Errorf("expected the k8s issue only, got %+v", got)
	}
}

func TestRedact(t *testing.T) {
	in := "key:\n-----BEGIN RSA PRIVATE KEY-----\nMIIabc\n-----END RSA PRIVATE KEY-----\n" +
		"token ghs_abcdefghijklmnopqrstuvwxyz0123 and sk-ant-oat01-abcdefghijklmnopqrstuvwxyz\n" +
		"password=hunter2 api_key: 'abc def' fine text"
	out := Redact(in)
	for _, leak := range []string{"MIIabc", "ghs_abc", "sk-ant-oat01", "hunter2", "abc def"} {
		if strings.Contains(out, leak) {
			t.Errorf("%q wasn't redacted:\n%s", leak, out)
		}
	}
	if !strings.Contains(out, "fine text") || !strings.Contains(out, "password=[REDACTED]") {
		t.Errorf("too much was redacted:\n%s", out)
	}
	h := newHarness(t, nil)
	h.handle(problem.Alert{Key: "alerts/s", Source: "alerts", Firing: true, Severity: "warning", Title: "leak",
		Details: fmt.Sprintf("the pod's env has password=%s", "hunter2")})
	if strings.Contains(h.repo("o/config").issues[1].Body, "hunter2") {
		t.Error("the issue's body wasn't redacted")
	}
}
