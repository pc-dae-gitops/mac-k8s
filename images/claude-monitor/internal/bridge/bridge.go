// Package bridge turns alerts into GitHub issues for the Claude agent, and nothing else: no rules, no timing and no
// LLM. The alerting stack decides what fires and when, with its rules' for, Alertmanager's grouping, repeat_interval
// and send_resolved, inhibitions and silences. For each alert group the bridge:
//   - raises one issue when it first fires, in the repository its repo label names, labelled for the agent or not by
//     its severity's route, unless the cluster already has maxOpenIssues open there
//   - comments on that issue each time the group is sent again while it fires, Alertmanager's repeat_interval, or
//     changes
//   - comments when the group is resolved, and closes the issue, or leaves it open, onResolved
//
// It finds its issues on GitHub every time, by the marker in their body, so it keeps no state of its own and a
// restart loses nothing. It also watches the watcher: when the Watchdog alert stops arriving it raises an issue,
// alerting itself has stopped.
package bridge

import (
	"context"
	"fmt"
	"log/slog"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/github"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
)

// SourceMonitor is the source of the monitor's own alerts, e.g. the Watchdog missing or a source failing
const SourceMonitor = "monitor"

// Issues is the part of a repository's GitHub client the bridge uses
type Issues interface {
	Repository() string
	EnsureLabel(ctx context.Context, name, color, description string) error
	OpenIssues(ctx context.Context, label string) ([]github.Issue, error)
	CreateIssue(ctx context.Context, title, body string, labels, assignees []string) (github.Issue, error)
	Comment(ctx context.Context, number int, body string) error
	Close(ctx context.Context, number int) error
}

// Repos gives the client for a repository, owner/repo
type Repos func(repository string) (Issues, error)

// Bridge is the alert to issue bridge
type Bridge struct {
	cfg   *config.Config
	repos Repos
	log   *slog.Logger
	now   func() time.Time

	// Handle is serialised, so two notifications for a group can't raise two issues
	mu        sync.Mutex
	labelled  map[string]bool
	decisions []string
	// The Watchdog alert, when it was last received, and whether the bridge has raised that it is missing
	watchdogSeen    time.Time
	watchdogMissing bool
}

// New makes the bridge
func New(cfg *config.Config, repos Repos, log *slog.Logger) *Bridge {
	b := &Bridge{cfg: cfg, repos: repos, log: log, now: time.Now, labelled: map[string]bool{}}
	b.watchdogSeen = b.now()
	return b
}

var markerRegexp = regexp.MustCompile(`<!-- claude-monitor cluster=(\S+) source=(\S+) key=(\S+) -->`)

func (b *Bridge) marker(a problem.Alert) string {
	return fmt.Sprintf("<!-- claude-monitor cluster=%s source=%s key=%s -->", problem.Key(b.cfg.ClusterName), a.Source, a.Key)
}

// Restored is an open issue the bridge raised, for the k8s fallback to carry on after a restart
type Restored struct {
	Key       string
	Source    string
	Title     string
	UpdatedAt time.Time
}

// ownIssues are the cluster's open monitor issues in the repository, by alert key
func (b *Bridge) ownIssues(ctx context.Context, issues Issues) (map[string]github.Issue, error) {
	open, err := issues.OpenIssues(ctx, b.cfg.MonitorLabel)
	if err != nil {
		return nil, fmt.Errorf("listing the open issues on %s: %w", issues.Repository(), err)
	}
	own := map[string]github.Issue{}
	for _, i := range open {
		g := markerRegexp.FindStringSubmatch(i.Body)
		if g != nil && g[1] == problem.Key(b.cfg.ClusterName) {
			own[g[3]] = i
		}
	}
	return own, nil
}

// OpenIssues are the cluster's open issues from a source on the configuration repository, e.g. the k8s fallback's
func (b *Bridge) OpenIssues(ctx context.Context, source string) ([]Restored, error) {
	issues, err := b.repos(b.cfg.ConfigRepo)
	if err != nil {
		return nil, err
	}
	own, err := b.ownIssues(ctx, issues)
	if err != nil {
		return nil, err
	}
	var out []Restored
	for key, i := range own {
		if g := markerRegexp.FindStringSubmatch(i.Body); g != nil && g[2] == source {
			out = append(out, Restored{Key: key, Source: source, Title: i.Title, UpdatedAt: i.UpdatedAt})
		}
	}
	return out, nil
}

func (b *Bridge) record(format string, args ...any) {
	s := b.now().UTC().Format(time.RFC3339) + " " + fmt.Sprintf(format, args...)
	b.decisions = append(b.decisions, s)
	if len(b.decisions) > 50 {
		b.decisions = b.decisions[len(b.decisions)-50:]
	}
	b.log.Info("alert", "action", s)
}

// Handle raises, comments on or closes the alert's issue
func (b *Bridge) Handle(ctx context.Context, a problem.Alert) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if a.Source == config.ModeAlerts && a.Labels["alertname"] == b.cfg.Watchdog.AlertName {
		if a.Firing {
			b.watchdogSeen = b.now()
		}
		return nil
	}

	repoLabel := a.Labels[b.cfg.RepoLabel]
	repo, allowed := b.cfg.Repository(repoLabel)
	note := ""
	if !allowed {
		note = fmt.Sprintf("\n\nThe alert's `%s` label, `%s`, isn't one of the monitor's repositories, so it was raised here.",
			b.cfg.RepoLabel, repoLabel)
		b.log.Warn("an alert's repository isn't allowed, using the configuration repository", "repo", repoLabel, "key", a.Key)
		repo = b.cfg.ConfigRepo
	}
	issues, err := b.repos(repo)
	if err != nil {
		return err
	}
	own, err := b.ownIssues(ctx, issues)
	if err != nil {
		return err
	}
	open, isOpen := own[a.Key]

	if !a.Firing {
		if !isOpen {
			return nil
		}
		if err := issues.Comment(ctx, open.Number, Redact(fmt.Sprintf("**Resolved**\n\n%s", a.Details))); err != nil {
			return err
		}
		if b.cfg.OnResolved == config.OnResolvedClose {
			if err := issues.Close(ctx, open.Number); err != nil {
				return err
			}
		}
		b.record("resolved %s %s#%d, %s", a.Key, repo, open.Number, b.cfg.OnResolved)
		return nil
	}

	if isOpen {
		if err := issues.Comment(ctx, open.Number, Redact(fmt.Sprintf("**Still firing**\n\n%s", a.Details))); err != nil {
			return err
		}
		b.record("still firing %s %s#%d", a.Key, repo, open.Number)
		return nil
	}

	route := b.cfg.RouteFor(a.Severity)
	if !*route.Raise {
		b.record("not raising %s, a %s alert", a.Key, a.Severity)
		return nil
	}
	if b.cfg.MaxOpenIssues > 0 && len(own) >= b.cfg.MaxOpenIssues {
		// Raised when it is sent again, if there is room then
		b.record("not raising %s, %s has %d open monitor issues, the most", a.Key, repo, len(own))
		return nil
	}
	labels := []string{b.cfg.MonitorLabel}
	if *route.Agent {
		labels = append(labels, b.cfg.IssueLabel)
	}
	for _, l := range route.Labels {
		if !slices.Contains(labels, l) {
			labels = append(labels, l)
		}
	}
	b.ensureLabels(ctx, issues, labels)
	title := Redact(fmt.Sprintf("[%s] %s", b.cfg.ClusterName, a.Title))
	if len(title) > 250 {
		title = title[:250]
	}
	body := Redact(a.Details+note) + fmt.Sprintf(
		"\n\n---\n_Raised by the Claude monitor on the cluster %s, a %s %s alert, key `%s`. It comments here while the "+
			"alert fires, and when it is resolved._\n%s", b.cfg.ClusterName, a.Severity, a.Source, a.Key, b.marker(a))
	issue, err := issues.CreateIssue(ctx, title, body, labels, route.Assignees)
	if err != nil {
		return err
	}
	b.record("raised %s %s#%d, labels %s", a.Key, repo, issue.Number, strings.Join(labels, ","))
	return nil
}

var labelColours = map[string]string{"claude": "FBCA04", "claude-monitor": "D93F0B", "needs-human": "B60205"}

// ensureLabels creates the labels the repository doesn't have, once per repository
func (b *Bridge) ensureLabels(ctx context.Context, issues Issues, labels []string) {
	for _, l := range labels {
		k := issues.Repository() + " " + l
		if b.labelled[k] {
			continue
		}
		colour := labelColours[l]
		if colour == "" {
			colour = "C5DEF5"
		}
		if err := issues.EnsureLabel(ctx, l, colour, "Raised by the Claude monitor"); err != nil {
			b.log.Warn("can't make sure the label exists", "repository", issues.Repository(), "label", l, "error", err)
			continue
		}
		b.labelled[k] = true
	}
}

// CheckWatchdog raises an issue when the Watchdog alert hasn't arrived for the watchdog's timeout, alerting has
// stopped, and resolves it when the alert arrives again. Call it every minute or so
func (b *Bridge) CheckWatchdog(ctx context.Context) error {
	timeout := b.cfg.Watchdog.Timeout.Duration
	if timeout <= 0 {
		return nil
	}
	b.mu.Lock()
	seen, missing := b.watchdogSeen, b.watchdogMissing
	b.mu.Unlock()
	late := b.now().Sub(seen) > timeout
	if late == missing {
		return nil
	}
	a := problem.Alert{
		Key: problem.Key(SourceMonitor, "watchdog-missing"), Source: SourceMonitor, Firing: late,
		Severity: config.SeverityCritical, Labels: map[string]string{"alertname": "ClaudeMonitorWatchdogMissing"},
		Title: fmt.Sprintf("Alerting has stopped, no %s alert for %s", b.cfg.Watchdog.AlertName, timeout),
		Details: fmt.Sprintf("The Claude monitor hasn't received the always firing `%s` alert since %s. The alert "+
			"rules, vmalert or Prometheus, Alertmanager, or Alertmanager's route to the monitor's webhook has "+
			"stopped working, so no other alert reaches the monitor either.",
			b.cfg.Watchdog.AlertName, seen.UTC().Format(time.RFC3339)),
	}
	if !late {
		a.Details = fmt.Sprintf("The `%s` alert arrived again at %s.", b.cfg.Watchdog.AlertName, seen.UTC().Format(time.RFC3339))
	}
	if err := b.Handle(ctx, a); err != nil {
		return err
	}
	b.mu.Lock()
	b.watchdogMissing = late
	b.mu.Unlock()
	return nil
}

// Status is the bridge's state, for the status page
func (b *Bridge) Status() map[string]any {
	b.mu.Lock()
	defer b.mu.Unlock()
	st := map[string]any{"decisions": append([]string(nil), b.decisions...)}
	if b.cfg.Watchdog.Timeout.Duration > 0 {
		st["watchdog"] = map[string]any{"alertName": b.cfg.Watchdog.AlertName, "lastSeen": b.watchdogSeen, "missing": b.watchdogMissing}
	}
	return st
}

var secretPatterns = []*regexp.Regexp{
	regexp.MustCompile(`(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)`),
	regexp.MustCompile(`\b(ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{20,}`),
	regexp.MustCompile(`\bsk-ant-[A-Za-z0-9_-]{20,}`),
	regexp.MustCompile(`\bAKIA[0-9A-Z]{16}\b`),
	regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}`),
	// key=value and key: value pairs whose key names a credential, the value replaced
	regexp.MustCompile(`(?i)\b(password|passwd|secret|token|api[_-]?key)(\s*[:=]\s*)("[^"]+"|'[^']+'|\S+)`),
}

// Redact replaces anything that looks like a credential, before an alert's text goes to GitHub
func Redact(s string) string {
	for i, re := range secretPatterns {
		if i == len(secretPatterns)-1 {
			s = re.ReplaceAllString(s, "${1}${2}[REDACTED]")
			continue
		}
		s = re.ReplaceAllString(s, "[REDACTED]")
	}
	return s
}
