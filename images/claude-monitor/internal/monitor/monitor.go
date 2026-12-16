// Package monitor runs the Claude monitor: it polls the sources, tracks their problems, has Claude triage each due
// raise, update and resolve, and raises, comments on and closes the issues on the configuration repository.
package monitor

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/github"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/sources"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/tracker"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/triage"
)

// ModeMonitor is the mode of the monitor's own problems, e.g. a source it can't read
const ModeMonitor = "monitor"

// A source that fails this many polls running is a problem
const failuresToReport = 3

// Issues is the GitHub client's part the monitor uses
type Issues interface {
	Repository() string
	EnsureLabel(ctx context.Context, name, color, description string) error
	OpenIssues(ctx context.Context, label string) ([]github.Issue, error)
	GetIssue(ctx context.Context, number int) (github.Issue, error)
	Comments(ctx context.Context, number, n int) ([]string, error)
	CreateIssue(ctx context.Context, title, body string, labels []string) (github.Issue, error)
	Comment(ctx context.Context, number int, body string) error
	Close(ctx context.Context, number int) error
	RemoveLabel(ctx context.Context, number int, label string) error
}

// Monitor is the Claude monitor
type Monitor struct {
	cfg     *config.Config
	sources []sources.Source
	tracker *tracker.Tracker
	triager triage.Triager
	issues  Issues
	log     *slog.Logger
	now     func() time.Time

	mu        sync.Mutex
	failures  map[string]int
	errors    map[string]string
	lastTick  time.Time
	decisions []string
}

// New makes the monitor
func New(cfg *config.Config, srcs []sources.Source, triager triage.Triager, issues Issues, log *slog.Logger) *Monitor {
	m := &Monitor{
		cfg: cfg, sources: srcs, triager: triager, issues: issues, log: log, now: time.Now,
		failures: map[string]int{}, errors: map[string]string{},
	}
	m.tracker = tracker.New(func(mode string) config.Effective { return cfg.ResponseFor(mode) })
	return m
}

var markerRegexp = regexp.MustCompile(`<!-- claude-monitor cluster=(\S+) mode=(\S+) key=(\S+) -->`)

func (m *Monitor) marker(p problem.Problem) string {
	return fmt.Sprintf("<!-- claude-monitor cluster=%s mode=%s key=%s -->", problem.Key(m.cfg.ClusterName), p.Mode, p.Key)
}

// parseMarker is the cluster, mode and key in an issue's marker
func parseMarker(body string) (cluster, mode, key string, ok bool) {
	g := markerRegexp.FindStringSubmatch(body)
	if g == nil {
		return "", "", "", false
	}
	return g[1], g[2], g[3], true
}

// ownIssues are the open issues the monitor raised for this cluster, by problem key
func (m *Monitor) ownIssues(ctx context.Context) (map[string]github.Issue, error) {
	issues, err := m.issues.OpenIssues(ctx, m.cfg.MonitorLabel)
	if err != nil {
		return nil, err
	}
	own := map[string]github.Issue{}
	for _, i := range issues {
		if cluster, _, key, ok := parseMarker(i.Body); ok && cluster == problem.Key(m.cfg.ClusterName) {
			own[key] = i
		}
	}
	return own, nil
}

// Start makes sure the labels exist and tracks the problems of the cluster's open issues, so they are updated and
// resolved after a restart
func (m *Monitor) Start(ctx context.Context) error {
	for _, l := range []struct{ name, color, description string }{
		{m.cfg.IssueLabel, "FBCA04", "For the Claude agent"},
		{m.cfg.MonitorLabel, "D93F0B", "Raised by the Claude monitor"},
	} {
		if err := m.issues.EnsureLabel(ctx, l.name, l.color, l.description); err != nil {
			m.log.Warn("can't make sure the label exists", "label", l.name, "error", err)
		}
	}
	own, err := m.ownIssues(ctx)
	if err != nil {
		return fmt.Errorf("listing the open issues on %s: %w", m.issues.Repository(), err)
	}
	now := m.now()
	for key, i := range own {
		_, mode, _, _ := parseMarker(i.Body)
		p := problem.Problem{Key: key, Mode: mode, Severity: "warning", Title: i.Title}
		clearing := mode != ModeMonitor && !m.cfg.Active(mode)
		m.tracker.Restore(now, p, i.Number, i.UpdatedAt, clearing)
		m.log.Info("tracking an open issue", "issue", i.Number, "key", key, "mode", mode)
	}
	return nil
}

// Run polls and acts every interval until the context ends
func (m *Monitor) Run(ctx context.Context) {
	ticker := time.NewTicker(m.cfg.Interval.Duration)
	defer ticker.Stop()
	for {
		m.Tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// Tick polls the sources and does the due actions
func (m *Monitor) Tick(ctx context.Context) {
	now := m.now()
	var own []problem.Problem
	for _, s := range m.sources {
		problems, err := s.Poll(ctx)
		m.mu.Lock()
		switch {
		case err == nil:
			m.tracker.Observe(now, s.Mode(), problems)
			m.failures[s.Mode()] = 0
			delete(m.errors, s.Mode())
		case errors.Is(err, sources.ErrInactive):
			m.errors[s.Mode()] = err.Error()
		default:
			m.failures[s.Mode()]++
			m.errors[s.Mode()] = err.Error()
			m.log.Warn("can't poll a source", "mode", s.Mode(), "error", err)
			if m.failures[s.Mode()] >= failuresToReport {
				own = append(own, problem.Problem{
					Key: problem.Key(ModeMonitor, "source-failing", s.Mode()), Severity: "warning",
					Title:   fmt.Sprintf("The Claude monitor can't read its %s source", s.Mode()),
					Details: fmt.Sprintf("%d polls running failed, the last with: %s", m.failures[s.Mode()], err),
					Labels:  map[string]string{"mode": s.Mode()},
				})
			}
		}
		m.mu.Unlock()
	}
	m.tracker.Observe(now, ModeMonitor, own)
	m.mu.Lock()
	m.lastTick = now
	m.mu.Unlock()
	for _, a := range m.tracker.Actions(now) {
		if ctx.Err() != nil {
			return
		}
		if err := m.act(ctx, a); err != nil {
			m.log.Error("can't act on a problem", "kind", a.Kind, "key", a.Entry.Problem.Key, "error", err)
			// Try again a little later rather than every tick
			m.tracker.Defer(a.Entry.Problem.Key, m.now().Add(max(m.cfg.Interval.Duration, time.Minute)))
		}
		m.mu.Lock()
		m.lastTick = m.now()
		m.mu.Unlock()
	}
}

func (m *Monitor) request(a tracker.Action) triage.Request {
	r := triage.Request{
		Kind: a.Kind, Early: a.Early, Cluster: m.cfg.ClusterName, Repository: m.issues.Repository(),
		Entry: a.Entry, Response: a.Response,
	}
	for _, e := range m.tracker.Snapshot() {
		if e.Problem.Key != a.Entry.Problem.Key && len(r.Related) < 20 {
			r.Related = append(r.Related, fmt.Sprintf("%s (%s, %s)", e.Problem.Title, e.Problem.Mode, e.State))
		}
	}
	return r
}

// decide has Claude triage the request, the default decision if it can't
func (m *Monitor) decide(ctx context.Context, r triage.Request) triage.Decision {
	d, err := m.triager.Triage(ctx, r)
	if err != nil {
		if !errors.Is(err, triage.Disabled) {
			m.log.Warn("Claude's triage failed, using the default decision", "key", r.Entry.Problem.Key, "error", err)
		}
		d = triage.Default(r)
		if r.Early {
			// Without Claude's judgement, a critical problem waits for its raise delay like the rest
			d = triage.Decision{Action: triage.Skip, Reason: "no triage for an early raise"}
		}
	}
	m.record(fmt.Sprintf("%s %s %s: %s, %s", m.now().UTC().Format(time.RFC3339), r.Kind, r.Entry.Problem.Key, d.Action, d.Reason))
	return d
}

func (m *Monitor) record(s string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.decisions = append(m.decisions, s)
	if len(m.decisions) > 50 {
		m.decisions = m.decisions[len(m.decisions)-50:]
	}
	m.log.Info("decision", "decision", s)
}

func (m *Monitor) deferUntil(a tracker.Action, d triage.Decision) time.Time {
	if d.DeferMinutes > 0 {
		return m.now().Add(time.Duration(d.DeferMinutes) * time.Minute)
	}
	if a.Early {
		return a.Entry.FirstSeen.Add(a.Response.RaiseDelay)
	}
	if a.Kind == tracker.Resolve {
		return m.now().Add(a.Response.ClearDelay)
	}
	return m.now().Add(a.Response.PersistDelay)
}

func (m *Monitor) act(ctx context.Context, a tracker.Action) error {
	switch a.Kind {
	case tracker.Raise:
		return m.raise(ctx, a)
	case tracker.Update:
		return m.update(ctx, a)
	default:
		return m.resolve(ctx, a)
	}
}

func (m *Monitor) footer(p problem.Problem) string {
	return fmt.Sprintf("\n\n---\n_Raised by the Claude monitor on the cluster %s, a %s %s problem, key `%s`._\n%s",
		m.cfg.ClusterName, p.Severity, p.Mode, p.Key, m.marker(p))
}

func (m *Monitor) raise(ctx context.Context, a tracker.Action) error {
	key := a.Entry.Problem.Key
	own, err := m.ownIssues(ctx)
	if err != nil {
		return err
	}
	// Still open from before, e.g. kept open when the problem last cleared: report on it
	if i, ok := own[key]; ok {
		m.tracker.Raised(key, i.Number, m.now())
		a.Entry.Issue = i.Number
		return m.update(ctx, tracker.Action{Kind: tracker.Update, Entry: a.Entry, Response: a.Response})
	}
	if m.cfg.MaxOpenIssues > 0 && len(own) >= m.cfg.MaxOpenIssues {
		m.log.Warn("too many open monitor issues, the problem waits", "open", len(own), "max", m.cfg.MaxOpenIssues, "key", key)
		m.tracker.Defer(key, m.now().Add(a.Response.PersistDelay))
		return nil
	}
	d := m.decide(ctx, m.request(a))
	switch d.Action {
	case triage.Defer:
		if a.Early {
			m.tracker.EarlyOffered(key)
		}
		m.tracker.Defer(key, m.deferUntil(a, d))
		return nil
	case triage.Skip:
		if a.Early {
			m.tracker.EarlyOffered(key)
		} else {
			m.tracker.Ignore(key)
		}
		return nil
	}
	title := strings.TrimSpace(d.Title)
	if title == "" {
		title = a.Entry.Problem.Title
	}
	title = triage.Redact(fmt.Sprintf("[%s] %s", m.cfg.ClusterName, title))
	if len(title) > 250 {
		title = title[:250]
	}
	body := strings.TrimSpace(d.Body)
	if body == "" {
		body = triage.Default(m.request(a)).Body
	}
	labels := []string{m.cfg.MonitorLabel}
	if !d.HumanOnly {
		labels = append(labels, m.cfg.IssueLabel)
	}
	issue, err := m.issues.CreateIssue(ctx, title, triage.Redact(body)+m.footer(a.Entry.Problem), labels)
	if err != nil {
		return err
	}
	m.log.Info("raised an issue", "issue", issue.Number, "url", issue.HTMLURL, "key", key, "humanOnly", d.HumanOnly)
	m.tracker.Raised(key, issue.Number, m.now())
	return nil
}

// openIssue is the problem's issue, nil if it was closed, the problem is then forgotten, and raised again as new if it
// persists
func (m *Monitor) openIssue(ctx context.Context, a tracker.Action) (*github.Issue, error) {
	i, err := m.issues.GetIssue(ctx, a.Entry.Issue)
	if err != nil {
		return nil, err
	}
	if i.State != "open" {
		m.log.Info("the problem's issue was closed, forgetting it", "issue", i.Number, "key", a.Entry.Problem.Key)
		m.tracker.Forget(a.Entry.Problem.Key)
		return nil, nil
	}
	return &i, nil
}

func (m *Monitor) issueRequest(ctx context.Context, a tracker.Action, i *github.Issue) triage.Request {
	r := m.request(a)
	r.IssueURL = i.HTMLURL
	r.HumanOnly = !i.HasLabel(m.cfg.IssueLabel)
	if history, err := m.issues.Comments(ctx, i.Number, 5); err == nil {
		r.History = history
	}
	return r
}

func (m *Monitor) update(ctx context.Context, a tracker.Action) error {
	key := a.Entry.Problem.Key
	i, err := m.openIssue(ctx, a)
	if err != nil || i == nil {
		return err
	}
	d := m.decide(ctx, m.issueRequest(ctx, a, i))
	switch d.Action {
	case triage.Defer:
		m.tracker.Defer(key, m.deferUntil(a, d))
		return nil
	case triage.Skip:
		m.tracker.Skipped(key, m.now())
		return nil
	}
	body := strings.TrimSpace(d.Body)
	if body == "" {
		body = triage.Default(m.request(a)).Body
	}
	if err := m.issues.Comment(ctx, i.Number, triage.Redact(body)); err != nil {
		return err
	}
	if d.HumanOnly && i.HasLabel(m.cfg.IssueLabel) {
		if err := m.issues.RemoveLabel(ctx, i.Number, m.cfg.IssueLabel); err != nil {
			m.log.Warn("can't remove the agent's label", "issue", i.Number, "error", err)
		}
	}
	m.tracker.Updated(key, m.now())
	return nil
}

func (m *Monitor) resolve(ctx context.Context, a tracker.Action) error {
	key := a.Entry.Problem.Key
	i, err := m.openIssue(ctx, a)
	if err != nil || i == nil {
		return err
	}
	d := m.decide(ctx, m.issueRequest(ctx, a, i))
	switch d.Action {
	case triage.Defer:
		m.tracker.Defer(key, m.deferUntil(a, d))
		return nil
	case triage.Skip:
		m.tracker.Forget(key)
		return nil
	}
	body := strings.TrimSpace(d.Body)
	if body == "" {
		body = triage.Default(m.request(a)).Body
	}
	if err := m.issues.Comment(ctx, i.Number, triage.Redact(body)); err != nil {
		return err
	}
	if d.HumanOnly && i.HasLabel(m.cfg.IssueLabel) {
		if err := m.issues.RemoveLabel(ctx, i.Number, m.cfg.IssueLabel); err != nil {
			m.log.Warn("can't remove the agent's label", "issue", i.Number, "error", err)
		}
	}
	if d.Close {
		if err := m.issues.Close(ctx, i.Number); err != nil {
			return err
		}
	}
	m.log.Info("resolved", "issue", i.Number, "key", key, "closed", d.Close)
	m.tracker.Forget(key)
	return nil
}

// Status is the monitor's state, for the status page
func (m *Monitor) Status() map[string]any {
	m.mu.Lock()
	defer m.mu.Unlock()
	srcs := map[string]any{}
	for _, s := range m.sources {
		st := s.Status()
		if e, ok := m.errors[s.Mode()]; ok {
			st["error"] = e
		}
		srcs[s.Mode()] = st
	}
	responses := map[string]config.Effective{}
	for _, mode := range m.cfg.Modes {
		responses[mode] = m.cfg.ResponseFor(mode)
	}
	return map[string]any{
		"cluster": m.cfg.ClusterName, "repository": m.issues.Repository(), "modes": m.cfg.Modes,
		"responses": responses, "sources": srcs, "lastTick": m.lastTick, "problems": m.tracker.Snapshot(),
		"decisions": append([]string(nil), m.decisions...),
	}
}

// Healthy is whether the monitor has polled recently
func (m *Monitor) Healthy() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	// lastTick is also set after each action, and an action's triage can take up to its timeout
	return m.lastTick.IsZero() || m.now().Sub(m.lastTick) < 3*m.cfg.Interval.Duration+2*m.cfg.Triage.Timeout.Duration
}
