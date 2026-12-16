package monitor

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/github"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/sources"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/tracker"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/triage"
)

// fakeIssues is an in-memory issue tracker
type fakeIssues struct {
	mu       sync.Mutex
	issues   map[int]*github.Issue
	comments map[int][]string
	next     int
	labels   []string
}

func newFakeIssues() *fakeIssues {
	return &fakeIssues{issues: map[int]*github.Issue{}, comments: map[int][]string{}, next: 1}
}

func (f *fakeIssues) Repository() string { return "o/config" }
func (f *fakeIssues) EnsureLabel(_ context.Context, name, _, _ string) error {
	f.labels = append(f.labels, name)
	return nil
}
func (f *fakeIssues) OpenIssues(_ context.Context, label string) ([]github.Issue, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []github.Issue
	for _, i := range f.issues {
		if i.State == "open" && i.HasLabel(label) {
			out = append(out, *i)
		}
	}
	return out, nil
}
func (f *fakeIssues) GetIssue(_ context.Context, n int) (github.Issue, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	i, ok := f.issues[n]
	if !ok {
		return github.Issue{}, fmt.Errorf("no issue %d", n)
	}
	return *i, nil
}
func (f *fakeIssues) Comments(_ context.Context, n, max int) ([]string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	c := f.comments[n]
	if len(c) > max {
		c = c[len(c)-max:]
	}
	return c, nil
}
func (f *fakeIssues) CreateIssue(_ context.Context, title, body string, labels []string) (github.Issue, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	i := &github.Issue{Number: f.next, Title: title, Body: body, State: "open", HTMLURL: fmt.Sprintf("https://github.com/o/config/issues/%d", f.next), UpdatedAt: time.Now()}
	for _, l := range labels {
		i.Labels = append(i.Labels, struct {
			Name string `json:"name"`
		}{l})
	}
	f.issues[f.next] = i
	f.next++
	return *i, nil
}
func (f *fakeIssues) Comment(_ context.Context, n int, body string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.comments[n] = append(f.comments[n], body)
	return nil
}
func (f *fakeIssues) Close(_ context.Context, n int) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.issues[n].State = "closed"
	return nil
}
func (f *fakeIssues) RemoveLabel(_ context.Context, n int, label string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	i := f.issues[n]
	i.Labels = slices.DeleteFunc(i.Labels, func(l struct {
		Name string `json:"name"`
	}) bool {
		return l.Name == label
	})
	return nil
}

// fakeSource returns the problems it is given
type fakeSource struct {
	mode     string
	problems []problem.Problem
	err      error
}

func (s *fakeSource) Mode() string                                    { return s.mode }
func (s *fakeSource) Poll(context.Context) ([]problem.Problem, error) { return s.problems, s.err }
func (s *fakeSource) Status() map[string]any                          { return map[string]any{} }

// fakeTriager answers with a function of the request, and records the requests
type fakeTriager struct {
	decide   func(triage.Request) (triage.Decision, error)
	requests []triage.Request
}

func (f *fakeTriager) Triage(_ context.Context, r triage.Request) (triage.Decision, error) {
	f.requests = append(f.requests, r)
	return f.decide(r)
}

type harness struct {
	m     *Monitor
	src   *fakeSource
	gh    *fakeIssues
	tri   *fakeTriager
	clock time.Time
	cfg   *config.Config
}

func newHarness(t *testing.T, decide func(triage.Request) (triage.Decision, error)) *harness {
	t.Helper()
	cfg := &config.Config{ClusterName: "test", ConfigRepo: "o/config", Modes: []string{"k8s"}}
	cfg.Defaults()
	if err := cfg.Validate(); err != nil {
		t.Fatal(err)
	}
	h := &harness{src: &fakeSource{mode: "k8s"}, gh: newFakeIssues(), tri: &fakeTriager{decide: decide}, cfg: cfg,
		clock: time.Date(2026, 12, 16, 12, 0, 0, 0, time.UTC)}
	h.m = New(cfg, []sources.Source{h.src}, h.tri, h.gh, slog.New(slog.NewTextHandler(io.Discard, nil)))
	h.m.now = func() time.Time { return h.clock }
	return h
}

func (h *harness) tick(d time.Duration, problems ...problem.Problem) {
	h.clock = h.clock.Add(d)
	h.src.problems = problems
	h.m.Tick(context.Background())
}

var crash = problem.Problem{Key: "k8s/CrashLoopBackOff/voters/Deployment/api", Severity: "warning", Title: "Deployment voters/api: CrashLoopBackOff", Details: "pod api-1"}

func report(r triage.Request) (triage.Decision, error) {
	switch r.Kind {
	case tracker.Raise:
		return triage.Decision{Action: triage.Report, Title: "The voters API is crash looping", Body: "### Cause\nBad config, token ghs_abcdefghijklmnopqrstuvwxyz0123", Reason: "r"}, nil
	case tracker.Update:
		return triage.Decision{Action: triage.Report, Body: "still crashing", Reason: "r"}, nil
	default:
		return triage.Decision{Action: triage.Report, Body: "### Resolved", Close: true, Reason: "r"}, nil
	}
}

func TestRaiseUpdateResolve(t *testing.T) {
	h := newHarness(t, report)
	if err := h.m.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(h.gh.labels, []string{"claude", "claude-monitor"}) {
		t.Errorf("the labels should be made sure of: %v", h.gh.labels)
	}
	h.tick(0, crash)
	h.tick(30*time.Second, crash)
	if len(h.gh.issues) != 0 {
		t.Fatal("raised before the raise delay")
	}
	h.tick(30*time.Second, crash)
	if len(h.gh.issues) != 1 {
		t.Fatalf("expected an issue after a minute, got %d", len(h.gh.issues))
	}
	i := h.gh.issues[1]
	if i.Title != "[test] The voters API is crash looping" || !i.HasLabel("claude") || !i.HasLabel("claude-monitor") {
		t.Errorf("unexpected issue %+v", i)
	}
	if strings.Contains(i.Body, "ghs_abc") || !strings.Contains(i.Body, "<!-- claude-monitor cluster=test mode=k8s key="+crash.Key+" -->") {
		t.Errorf("the body should be redacted and marked:\n%s", i.Body)
	}
	h.tick(4*time.Minute, crash)
	if len(h.gh.comments[1]) != 0 {
		t.Fatal("updated before the persist delay")
	}
	h.tick(time.Minute, crash)
	if len(h.gh.comments[1]) != 1 || h.gh.comments[1][0] != "still crashing" {
		t.Fatalf("expected an update: %v", h.gh.comments[1])
	}
	h.tick(30 * time.Second)
	h.tick(59 * time.Second)
	if len(h.gh.comments[1]) != 1 {
		t.Fatal("resolved before the clear delay")
	}
	h.tick(time.Second)
	if len(h.gh.comments[1]) != 2 || h.gh.issues[1].State != "closed" {
		t.Fatalf("expected the issue resolved and closed: %v %s", h.gh.comments[1], h.gh.issues[1].State)
	}
	last := h.tri.requests[len(h.tri.requests)-1]
	if last.Kind != tracker.Resolve || len(last.History) != 1 || last.IssueURL == "" {
		t.Errorf("the resolve's triage should have the issue and its history: %+v", last)
	}
	// Comes back: a new issue
	h.tick(time.Minute, crash)
	h.tick(time.Minute, crash)
	if len(h.gh.issues) != 2 {
		t.Errorf("a problem that comes back after its issue closed should get a new issue, got %d", len(h.gh.issues))
	}
}

func TestHumanOnlyAndKeepOpen(t *testing.T) {
	h := newHarness(t, func(r triage.Request) (triage.Decision, error) {
		if r.Kind == tracker.Resolve {
			return triage.Decision{Action: triage.Report, Body: "gone, but the cause isn't fixed", Close: false, HumanOnly: true, Reason: "r"}, nil
		}
		return triage.Decision{Action: triage.Report, Title: "t", Body: "b", Reason: "r"}, nil
	})
	h.tick(0, crash)
	h.tick(time.Minute, crash)
	h.tick(time.Minute)
	h.tick(time.Minute)
	i := h.gh.issues[1]
	if i.State != "open" || i.HasLabel("claude") || !i.HasLabel("claude-monitor") {
		t.Errorf("the issue should stay open without the agent's label: %+v", i)
	}
	// Comes back while the issue is open: reported on the same issue
	h.tick(time.Minute, crash)
	h.tick(time.Minute, crash)
	if len(h.gh.issues) != 1 || len(h.gh.comments[1]) != 2 {
		t.Errorf("the open issue should be updated, not a new one raised: %d issues, comments %v", len(h.gh.issues), h.gh.comments[1])
	}
	if !h.tri.requests[len(h.tri.requests)-1].HumanOnly {
		t.Error("the triage should know a human has the issue")
	}
}

func TestDeferSkipAndDefault(t *testing.T) {
	calls := 0
	h := newHarness(t, func(r triage.Request) (triage.Decision, error) {
		calls++
		switch calls {
		case 1:
			return triage.Decision{Action: triage.Defer, DeferMinutes: 10, Reason: "rolling out"}, nil
		case 2:
			return triage.Decision{Action: triage.Skip, Reason: "noise"}, nil
		default:
			return triage.Decision{}, fmt.Errorf("claude is down")
		}
	})
	h.tick(0, crash)
	h.tick(time.Minute, crash)
	h.tick(9*time.Minute, crash)
	if calls != 1 || len(h.gh.issues) != 0 {
		t.Fatalf("should wait the deferral: %d calls", calls)
	}
	h.tick(time.Minute, crash)
	h.tick(time.Hour, crash)
	if calls != 2 || len(h.gh.issues) != 0 {
		t.Fatalf("a skipped problem shouldn't be offered again while it lasts: %d calls", calls)
	}
	// Clears and comes back, Claude fails: the default report
	h.tick(time.Minute)
	h.tick(time.Minute, crash)
	h.tick(time.Minute, crash)
	if len(h.gh.issues) != 1 || !strings.Contains(h.gh.issues[1].Body, "pod api-1") || h.gh.issues[1].Title != "[test] "+crash.Title {
		t.Fatalf("expected the default report: %+v", h.gh.issues)
	}
}

func TestEarlyCritical(t *testing.T) {
	h := newHarness(t, report)
	critical := crash
	critical.Severity = "critical"
	h.tick(0, critical)
	if len(h.gh.issues) != 1 || !h.tri.requests[0].Early {
		t.Fatalf("Claude should be able to raise a critical problem straight away: %d issues", len(h.gh.issues))
	}

	h = newHarness(t, func(r triage.Request) (triage.Decision, error) {
		if r.Early {
			return triage.Decision{Action: triage.Defer, Reason: "not urgent"}, nil
		}
		return report(r)
	})
	h.tick(0, critical)
	h.tick(30*time.Second, critical)
	if len(h.gh.issues) != 0 || len(h.tri.requests) != 1 {
		t.Fatalf("a deferred early raise waits for the raise delay: %d requests", len(h.tri.requests))
	}
	h.tick(30*time.Second, critical)
	if len(h.gh.issues) != 1 {
		t.Fatal("expected the raise after the raise delay")
	}

	// Without triage, no early raise
	h = newHarness(t, func(triage.Request) (triage.Decision, error) { return triage.Decision{}, triage.Disabled })
	h.tick(0, critical)
	h.tick(30*time.Second, critical)
	if len(h.gh.issues) != 0 {
		t.Fatal("without triage a critical problem waits for its raise delay")
	}
	h.tick(30*time.Second, critical)
	if len(h.gh.issues) != 1 {
		t.Fatal("expected the default raise")
	}
}

func TestRestoreAndClosedIssue(t *testing.T) {
	h := newHarness(t, report)
	other := problem.Problem{Key: "k8s/Pending/voters/Pod/x", Mode: "k8s", Severity: "warning", Title: "x"}
	h.gh.CreateIssue(context.Background(), "[test] old", "body\n"+h.m.marker(problem.Problem{Key: crash.Key, Mode: "k8s"}), []string{"claude-monitor", "claude"})
	h.gh.CreateIssue(context.Background(), "[other] old", "<!-- claude-monitor cluster=other mode=k8s key="+other.Key+" -->", []string{"claude-monitor"})
	// Last updated now, so the next update is a persist delay away
	h.gh.issues[1].UpdatedAt = h.clock
	if err := h.m.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if n := len(h.m.tracker.Snapshot()); n != 1 {
		t.Fatalf("only this cluster's issue should be tracked, got %d", n)
	}
	// Still happening after the restart: updated after the persist delay
	h.tick(0, crash)
	h.tick(5*time.Minute, crash)
	if len(h.gh.comments[1]) != 1 {
		t.Fatalf("the restored issue should be updated: %v", h.gh.comments)
	}
	// A human closes it while it persists: forgotten, then raised again
	h.gh.Close(context.Background(), 1)
	h.tick(5*time.Minute, crash)
	h.tick(time.Minute, crash)
	h.tick(time.Minute, crash)
	if len(h.gh.issues) != 3 || h.gh.issues[3].State != "open" {
		t.Fatalf("expected a new issue after the old one was closed: %d", len(h.gh.issues))
	}
}

func TestMaxOpenIssuesAndSourceFailure(t *testing.T) {
	h := newHarness(t, report)
	h.cfg.MaxOpenIssues = 1
	other := problem.Problem{Key: "k8s/Pending/voters/Pod/x", Severity: "warning", Title: "x"}
	h.tick(0, crash, other)
	h.tick(time.Minute, crash, other)
	if len(h.gh.issues) != 1 {
		t.Fatalf("at most one open issue, got %d", len(h.gh.issues))
	}
	// The source fails: its problems aren't resolved, and after 3 failures that is a problem itself
	h.src.err = fmt.Errorf("connection refused")
	for range 3 {
		h.tick(time.Minute)
	}
	if h.gh.issues[1].State != "open" || len(h.gh.comments[1]) != 0 {
		t.Error("a failing source shouldn't resolve its problems")
	}
	keys := []string{}
	for _, e := range h.m.tracker.Snapshot() {
		keys = append(keys, e.Problem.Key)
	}
	if !slices.Contains(keys, "monitor/source-failing/k8s") {
		t.Errorf("the failing source should be a problem: %v", keys)
	}
	st := h.m.Status()
	if !strings.Contains(fmt.Sprint(st["sources"]), "connection refused") {
		t.Errorf("the status should show the source's error: %v", st["sources"])
	}
	if !h.m.Healthy() {
		t.Error("the monitor should be healthy")
	}
}
