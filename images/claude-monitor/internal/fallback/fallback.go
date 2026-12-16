// Package fallback is the k8s mode, for a cluster without an alerting stack: it checks the cluster through the
// Kubernetes API every interval and turns the problems it finds into alerts for the bridge, with the timing an alert
// rule and Alertmanager would give them. A problem fires once it has lasted for, is sent again every repeatInterval
// while it lasts, and is resolved once it has been gone for keepFiringFor. With an alerting stack, use its rules,
// e.g. the kubernetes-mixin's, instead.
package fallback

import (
	"context"
	"fmt"
	"log/slog"
	"sort"
	"sync"
	"time"

	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/bridge"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/config"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/problem"
	"github.com/pc-dae-gitops/mac-k8s/images/claude-monitor/internal/sources"
)

// A check that fails this many times running fires an alert of its own
const failuresToReport = 3

// Poller finds the cluster's problems, the sources package's K8s
type Poller interface {
	Poll(ctx context.Context) ([]problem.Problem, error)
	Status() map[string]any
}

// Entry is a problem the fallback follows
type Entry struct {
	Problem   problem.Problem `json:"problem"`
	Source    string          `json:"source"`
	FirstSeen time.Time       `json:"firstSeen"`
	// When it was first seen gone, zero while it is seen
	ClearedAt time.Time `json:"clearedAt,omitempty"`
	// Whether it has fired, and when it was last sent to the bridge
	Firing   bool      `json:"firing"`
	LastSent time.Time `json:"lastSent,omitempty"`
}

// Fallback is the k8s mode
type Fallback struct {
	cfg    config.K8s
	poller Poller
	handle sources.Handler
	log    *slog.Logger
	now    func() time.Time

	mu       sync.Mutex
	entries  map[string]*Entry
	failures int
	lastErr  string
	lastPoll time.Time
}

// New makes the k8s mode, handle is the bridge's
func New(cfg config.K8s, poller Poller, handle sources.Handler, log *slog.Logger) *Fallback {
	return &Fallback{cfg: cfg, poller: poller, handle: handle, log: log, now: time.Now, entries: map[string]*Entry{}}
}

// Restore follows the problems of the open issues the k8s mode raised before a restart, as firing, so they are
// resolved if they have gone
func (f *Fallback) Restore(issues []bridge.Restored) {
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.now()
	for _, i := range issues {
		if _, ok := f.entries[i.Key]; ok {
			continue
		}
		f.entries[i.Key] = &Entry{
			Problem: problem.Problem{Key: i.Key, Mode: i.Source, Severity: config.SeverityWarning, Title: i.Title},
			Source:  i.Source, FirstSeen: now, Firing: true, LastSent: i.UpdatedAt,
		}
	}
}

// observe records the problems a source sees now, its followed problems not among them are clearing
func (f *Fallback) observe(now time.Time, source string, problems []problem.Problem) {
	seen := map[string]bool{}
	for _, p := range problems {
		seen[p.Key] = true
		e, ok := f.entries[p.Key]
		if !ok {
			f.entries[p.Key] = &Entry{Problem: p, Source: source, FirstSeen: now}
			continue
		}
		e.Problem = p
		e.ClearedAt = time.Time{}
	}
	for key, e := range f.entries {
		if e.Source != source || seen[key] {
			continue
		}
		if !e.Firing {
			delete(f.entries, key)
		} else if e.ClearedAt.IsZero() {
			e.ClearedAt = now
		}
	}
}

// Tick checks the cluster and sends the alerts that are due
func (f *Fallback) Tick(ctx context.Context) {
	problems, err := f.poller.Poll(ctx)
	now := f.now()
	f.mu.Lock()
	var own []problem.Problem
	if err != nil {
		f.failures++
		f.lastErr = err.Error()
		f.log.Warn("can't check the cluster", "error", err)
		if f.failures >= failuresToReport {
			own = append(own, problem.Problem{
				Key: problem.Key(bridge.SourceMonitor, "k8s-failing"), Severity: config.SeverityWarning,
				Title:   "The Claude monitor can't check the cluster",
				Details: fmt.Sprintf("%d checks running failed, the last with: %s", f.failures, err),
			})
		}
	} else {
		f.failures = 0
		f.lastErr = ""
		// Only when the check worked, so a failing check doesn't resolve the problems
		f.observe(now, config.ModeK8s, problems)
	}
	f.observe(now, bridge.SourceMonitor, own)
	f.lastPoll = now
	due := f.due(now)
	f.mu.Unlock()

	for _, d := range due {
		if ctx.Err() != nil {
			return
		}
		a := problem.Alert{
			Key: d.Problem.Key, Source: d.Source, Firing: d.ClearedAt.IsZero(), Severity: d.Problem.Severity,
			Title: d.Problem.Title, Details: d.Problem.Details, Labels: d.Problem.Labels,
		}
		if !a.Firing {
			a.Details = fmt.Sprintf("Not seen since %s.", d.ClearedAt.UTC().Format(time.RFC3339))
		}
		if err := f.handle(ctx, a); err != nil {
			// Tried again next tick
			f.log.Error("can't send an alert to the bridge", "key", a.Key, "error", err)
			continue
		}
		f.mu.Lock()
		if e, ok := f.entries[a.Key]; ok {
			if a.Firing {
				e.Firing, e.LastSent = true, f.now()
			} else {
				delete(f.entries, a.Key)
			}
		}
		f.mu.Unlock()
	}
}

var severityRank = map[string]int{config.SeverityCritical: 0, config.SeverityWarning: 1, config.SeverityInfo: 2}

// due are the entries to send now: resolves first, then the most severe and oldest
func (f *Fallback) due(now time.Time) []Entry {
	var out []Entry
	for _, e := range f.entries {
		switch {
		case !e.Firing && now.Sub(e.FirstSeen) >= f.cfg.For.Duration:
		case e.Firing && e.ClearedAt.IsZero() && now.Sub(e.LastSent) >= f.cfg.RepeatInterval.Duration:
		case e.Firing && !e.ClearedAt.IsZero() && now.Sub(e.ClearedAt) >= f.cfg.KeepFiringFor.Duration:
		default:
			continue
		}
		out = append(out, *e)
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := out[i], out[j]
		if a.ClearedAt.IsZero() != b.ClearedAt.IsZero() {
			return !a.ClearedAt.IsZero()
		}
		if severityRank[a.Problem.Severity] != severityRank[b.Problem.Severity] {
			return severityRank[a.Problem.Severity] < severityRank[b.Problem.Severity]
		}
		if !a.FirstSeen.Equal(b.FirstSeen) {
			return a.FirstSeen.Before(b.FirstSeen)
		}
		return a.Problem.Key < b.Problem.Key
	})
	return out
}

// Run checks the cluster every interval until the context ends
func (f *Fallback) Run(ctx context.Context) {
	ticker := time.NewTicker(f.cfg.Interval.Duration)
	defer ticker.Stop()
	for {
		f.Tick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// Status is the k8s mode's state, for the status page
func (f *Fallback) Status() map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	entries := make([]Entry, 0, len(f.entries))
	for _, e := range f.entries {
		entries = append(entries, *e)
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Problem.Key < entries[j].Problem.Key })
	st := map[string]any{"checks": f.poller.Status(), "lastPoll": f.lastPoll, "problems": entries}
	if f.lastErr != "" {
		st["error"] = f.lastErr
	}
	return st
}

// Healthy is whether the cluster was checked recently
func (f *Fallback) Healthy() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	// A tick's alerts each wait for GitHub, allow for a slow one
	return f.lastPoll.IsZero() || f.now().Sub(f.lastPoll) < 3*f.cfg.Interval.Duration+5*time.Minute
}
